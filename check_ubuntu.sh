#!/usr/bin/env sh
# =============================================================================
# check_ubuntu.sh
# Ubuntu(또는 apt 기반 Debian 계열) 시스템의 패키지 업데이트 현황을 점검한다.
#   - /usr/lib/update-notifier/apt-check 로 `total;security` 카운트 추출 (캐시 기반, fast, no sudo)
#   - 보안 업데이트가 있으면 정보성(:information_source:) Slack 알림
#   - (옵션) 보안 외 업데이트도 알릴지는 UBUNTU_ALERT_ON_TOTAL 로 토글
#   - /var/run/reboot-required 마커가 있으면 재부팅 필요 별도 알림
#
# 알림 키:
#   ubuntu-security  보안 업데이트 가용
#   ubuntu-updates   보안 0건이지만 일반 업데이트 존재 (UBUNTU_ALERT_ON_TOTAL=1)
#   ubuntu-reboot    /var/run/reboot-required 존재
#
# 모든 알림은 "정보성" 이며 종료 코드는 항상 0 (경고/장애가 아님).
# apt cache 자체는 systemd 의 `apt-daily.timer` 가 통상 매일 갱신하므로
# 이 스크립트는 sudo 없이도 충분한 최신성을 가진다.
#
# 사용법:
#   ./check_ubuntu.sh
#   ./check_ubuntu.sh --verbose
# =============================================================================

unset LD_PRELOAD
set -u

# 출력 로케일을 영문/표준 포맷으로 고정 — apt list 등 한국어 메시지 변동 방지
LC_ALL=C
LANG=C
export LC_ALL LANG

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config-path.sh" || exit 1
ENV_FILE=$(config_path config.env)

if [ ! -r "$ENV_FILE" ]; then
    printf '[ERROR] env 파일을 찾을 수 없습니다: %s\n' "$ENV_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENV_FILE"
printf '설정 로드: config.env=%s\n' "$ENV_FILE"

VERBOSE=0
[ "${1:-}" = "--verbose" ] && VERBOSE=1

log() {
    [ "$VERBOSE" -eq 1 ] && printf '%s %s\n' "$(date '+%F %T')" "$*"
}

info() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# verbose 시 raw 블록 출력 (label header + ` | ` prefix 인덴트, 빈 입력은 "(empty)").
# 알림 본문이 아니라 사람이 디버깅할 때 보는 용도 — 잘라내거나 가공하지 않는다.
dump_raw() {
    label="$1"
    body="$2"
    [ "$VERBOSE" -eq 1 ] || return 0
    printf '%s --- %s (raw) ---\n' "$(date '+%F %T')" "$label"
    if [ -z "$body" ]; then
        printf '  (empty)\n'
    else
        printf '%s\n' "$body" | sed 's/^/  | /'
    fi
}

# 변수 prefix: UBUNTU_*
UBUNTU_APT_CHECK_BIN="${UBUNTU_APT_CHECK_BIN:-/usr/lib/update-notifier/apt-check}"
UBUNTU_REBOOT_REQUIRED_FILE="${UBUNTU_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
UBUNTU_REBOOT_PKGS_FILE="${UBUNTU_REBOOT_PKGS_FILE:-/var/run/reboot-required.pkgs}"
# 보안 외 업데이트도 알림에 포함할지 (1 = 보안+총합 알림, 0 = 보안 있을 때만)
UBUNTU_ALERT_ON_TOTAL="${UBUNTU_ALERT_ON_TOTAL:-0}"
# Ubuntu 점검은 변동이 느리므로 cooldown 을 길게 (기본 24h)
UBUNTU_ALERT_COOLDOWN="${UBUNTU_ALERT_COOLDOWN:-86400}"

# -----------------------------------------------------------------------------
# Slack 전송 헬퍼 (다른 스크립트와 동일 패턴)
# -----------------------------------------------------------------------------
send_slack() {
    text="$1"
    [ -z "${SLACK_WEBHOOK_URL:-}" ] && {
        printf '[WARN] SLACK_WEBHOOK_URL 미설정\n' >&2
        return 0
    }

    text=$(printf '%b' "$text")

    if command -v jq >/dev/null 2>&1; then
        payload=$(printf '%s' "$text" | jq -Rs '{text: .}')
    else
        escaped=$(printf '%s' "$text" \
            | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
            | awk 'BEGIN{ORS="\\n"} {print}')
        payload=$(printf '{"text":"%s"}' "$escaped")
    fi

    curl -sS -X POST -H 'Content-Type: application/json' \
        --max-time "${CURL_TIMEOUT:-5}" \
        --data "$payload" "$SLACK_WEBHOOK_URL" >/dev/null || \
        printf '[WARN] Slack 전송 실패\n' >&2
}

# -----------------------------------------------------------------------------
# 중복 억제 래퍼
#   cooldown 우선순위: UBUNTU_ALERT_COOLDOWN > ALERT_COOLDOWN > 1800
# -----------------------------------------------------------------------------
notify() {
    key="$1"
    body="$2"
    cooldown="${UBUNTU_ALERT_COOLDOWN:-${ALERT_COOLDOWN:-1800}}"
    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"

    mkdir -p "$state_dir" 2>/dev/null || true
    stamp="$state_dir/last_alert.$key"
    now=$(date +%s)
    prev=$(date -r "$stamp" +%s 2>/dev/null || echo 0)
    diff=$((now - prev))

    if [ "$cooldown" -le 0 ] || [ "$diff" -ge "$cooldown" ]; then
        send_slack "$body"
        : > "$stamp" 2>/dev/null || true
        info "alert sent (key=$key)"
    else
        info "alert suppressed (key=$key, ${diff}s since last < cooldown ${cooldown}s)"
    fi
}

# -----------------------------------------------------------------------------
# 1) apt-check 로 업데이트 카운트 추출
#    apt-check 는 결과를 stderr 로 "total;security" 형식 한 줄 출력한다.
#    `2>&1` 로 stderr+stdout 을 합쳐 캡처해두면 verbose 시 raw 덤프 가능,
#    counts 는 마지막 줄만 골라 파싱한다 (이상 환경에서 traceback 등이 섞여도 안전).
# -----------------------------------------------------------------------------
if [ ! -x "$UBUNTU_APT_CHECK_BIN" ]; then
    # update-notifier-common 패키지 미설치 환경. 점검을 수행할 수 없으므로 안내만 출력.
    info "apt-check 미존재: $UBUNTU_APT_CHECK_BIN (해결: sudo apt-get install -y update-notifier-common)"
    info "OK (apt-check 없음 — 점검 skip)"
    exit 0
fi

apt_check_raw=$("$UBUNTU_APT_CHECK_BIN" 2>&1) || apt_check_raw=""
counts=$(printf '%s\n' "$apt_check_raw" | tail -n 1)
total=$(printf '%s' "$counts" | cut -d';' -f1)
security=$(printf '%s' "$counts" | cut -d';' -f2)

case "$total"    in ''|*[!0-9]*) total=0    ;; esac
case "$security" in ''|*[!0-9]*) security=0 ;; esac

#dump_raw "$UBUNTU_APT_CHECK_BIN (stderr+stdout)" "$apt_check_raw"
log "apt-check: total=$total security=$security"

# -----------------------------------------------------------------------------
# 2) apt list --upgradable 캡처
#    - verbose 시 raw 전체를 dump_raw 로 출력
#    - security > 0 이면 `-security` origin 패키지명만 추출하여 알림 본문에 첨부
#    apt cache 가 최근이어야 정확 (apt-daily.timer 가 보통 매일 갱신, 캐시 read-only).
# -----------------------------------------------------------------------------
apt_list_raw=""
if command -v apt >/dev/null 2>&1; then
    # 정보 메시지("Listing... Done") 도 함께 받기 위해 2>&1 (verbose 덤프용)
    apt_list_raw=$(apt list --upgradable 2>&1 || true)
fi

sec_pkgs=""
if [ "$security" -gt 0 ] && [ -n "$apt_list_raw" ]; then
    # 출력 예: `pkg/jammy-security 1.2-3ubuntu1 amd64 [upgradable from: 1.2-2]`
    sec_pkgs=$(printf '%s\n' "$apt_list_raw" \
        | awk -F/ '/-security/ { print $1 }' \
        | head -n 30)
fi

dump_raw "apt list --upgradable" "$apt_list_raw"

# -----------------------------------------------------------------------------
# 3) /var/run/reboot-required 마커
#    보안 업데이트가 적용된 뒤 일부 패키지(libc/kernel 등)는 재부팅이 필요하다.
#    이 파일은 .deb postinst 가 root 권한으로 생성하며, mode 644 라 누구나 읽을 수 있다.
# -----------------------------------------------------------------------------
reboot_required=0
reboot_marker_raw=""
reboot_pkgs_raw=""
reboot_pkgs=""
if [ -f "$UBUNTU_REBOOT_REQUIRED_FILE" ]; then
    reboot_required=1
    # marker 파일은 보통 비어 있거나 "*** System restart required ***" 한 줄.
    # 비어 있어도 존재 자체가 신호이므로 본문 캡처는 정보용.
    reboot_marker_raw=$(cat "$UBUNTU_REBOOT_REQUIRED_FILE" 2>/dev/null || true)
    if [ -r "$UBUNTU_REBOOT_PKGS_FILE" ]; then
        # 전체를 raw 로 보관 (verbose 덤프 용도), 알림 본문에는 head 30 만 사용
        reboot_pkgs_raw=$(cat "$UBUNTU_REBOOT_PKGS_FILE" 2>/dev/null || true)
        reboot_pkgs=$(printf '%s\n' "$reboot_pkgs_raw" | head -n 30)
    fi
fi

if [ "$reboot_required" -eq 1 ]; then
    dump_raw "$UBUNTU_REBOOT_REQUIRED_FILE"   "$reboot_marker_raw"
    dump_raw "$UBUNTU_REBOOT_PKGS_FILE"       "$reboot_pkgs_raw"
fi
log "reboot-required=$reboot_required (marker=$UBUNTU_REBOOT_REQUIRED_FILE)"

# -----------------------------------------------------------------------------
# 4) 알림 (정보성 — :information_source:)
#    모든 분기는 종료 코드 0. 경고/장애가 아니라 운영자 인지 목적의 정보 알림이다.
# -----------------------------------------------------------------------------
if [ "$security" -gt 0 ]; then
    info "Ubuntu 보안 업데이트 ${security}건 가용 (전체 ${total}건)"

    body=":information_source: *[${INSTANCE_NAME}] Ubuntu 보안 업데이트 가용*"
    body="${body}\n• 보안 업데이트: ${security}건"
    body="${body}\n• 전체 업데이트: ${total}건"
    # if [ -n "$sec_pkgs" ]; then
    #     pkgs_block=$(printf '%s' "$sec_pkgs" | sed 's/^/• /')
    #     body="${body}\n\`\`\`\n${pkgs_block}\n\`\`\`"
    # fi
    # body="${body}\n• 적용: \`sudo apt update && sudo apt upgrade\` (또는 unattended-upgrades 자동 처리)"
    notify "ubuntu-security" "$body"
elif [ "$UBUNTU_ALERT_ON_TOTAL" = "1" ] && [ "$total" -gt 0 ]; then
    info "Ubuntu 일반 업데이트 ${total}건 가용 (보안 0건)"

    body=":information_source: *[${INSTANCE_NAME}] Ubuntu 업데이트 가용*"
    body="${body}\n• 전체 업데이트: ${total}건 (보안 0건)"
    notify "ubuntu-updates" "$body"
fi

if [ "$reboot_required" -eq 1 ]; then
    info "Ubuntu 재부팅 필요 마커 존재: $UBUNTU_REBOOT_REQUIRED_FILE"

    body=":arrows_counterclockwise: *[${INSTANCE_NAME}] Ubuntu 재부팅 필요*"
    body="${body}\n• marker: \`${UBUNTU_REBOOT_REQUIRED_FILE}\`"
    if [ -n "$reboot_pkgs" ]; then
        pkgs_block=$(printf '%s' "$reboot_pkgs" | sed 's/^/• /')
        body="${body}\n• 영향 패키지:\n\`\`\`\n${pkgs_block}\n\`\`\`"
    fi
    notify "ubuntu-reboot" "$body"
fi

if [ "$security" -eq 0 ] && [ "$reboot_required" -eq 0 ]; then
    info "OK (apt: total=$total security=$security, no reboot required)"
else
    info "OK (info-only alert sent/suppressed)"
fi
exit 0
