#!/usr/bin/env sh
# =============================================================================
# check_xpla.sh
# Cosmos SDK / CometBFT 기반 XPLA 체인 노드(xplad daemon)의 상태를 점검한다.
#   - 로컬 RPC(/status) 응답 여부
#   - catching_up 플래그 (true 면 동기화 중 → 알림)
#   - public RPC 와의 블록 높이 차이 (HEIGHT_DIFF_THRESHOLD 초과 시 알림)
#   - (선택) systemd 서비스 active 여부
# 이상 감지 시 Slack 으로 알림 전송.
#
# 참고: XPLAD_* 환경변수 / xplad-* 쿨다운 키 / "xplad 서비스" 라는 표현은
#       xplad 데몬 바이너리를 가리키는 것이고, 파일/CLI 식별자는 체인 이름인
#       xpla 를 사용한다 (cf. osmo / hermes).
#
# 사용법:
#   ./check_xpla.sh
#   ./check_xpla.sh --verbose
# =============================================================================

unset LD_PRELOAD
set -u

# 출력 로케일을 영문/표준 포맷으로 고정 (systemctl/jq 메시지 등 안정화)
LC_ALL=C
LANG=C
export LC_ALL LANG

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="$SCRIPT_DIR/config.env"

if [ ! -r "$ENV_FILE" ]; then
    printf '[ERROR] env 파일을 찾을 수 없습니다: %s\n' "$ENV_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENV_FILE"

VERBOSE=0
[ "${1:-}" = "--verbose" ] && VERBOSE=1

log() {
    [ "$VERBOSE" -eq 1 ] && printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# verbose 와 무관하게 항상 출력 (cron 로그 기록 용도)
info() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# 필수 바이너리 확인
for bin in curl jq; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf '[ERROR] 필수 명령이 없습니다: %s\n' "$bin" >&2
        exit 1
    }
done

# 변수 prefix 정착 (XPLAD_*) — 옛 변수명(LOCAL_RPC 등) 호환성 유지
XPLAD_LOCAL_RPC="${XPLAD_LOCAL_RPC:-${LOCAL_RPC:-http://localhost:26657}}"
XPLAD_PUBLIC_RPC="${XPLAD_PUBLIC_RPC:-${PUBLIC_RPC:-https://dimension-rpc.xpla.dev}}"
XPLAD_HEIGHT_DIFF_THRESHOLD="${XPLAD_HEIGHT_DIFF_THRESHOLD:-${HEIGHT_DIFF_THRESHOLD:-20}}"

# -----------------------------------------------------------------------------
# Slack 전송 헬퍼 (check_gcp.sh 와 동일 포맷)
# -----------------------------------------------------------------------------
send_slack() {
    text="$1"
    [ -z "${SLACK_WEBHOOK_URL:-}" ] && {
        printf '[WARN] SLACK_WEBHOOK_URL 미설정\n' >&2
        return 0
    }

    # 호출 측에서 "\n" 같은 백슬래시 escape 를 썼다면 실제 제어문자로 변환
    text=$(printf '%b' "$text")

    payload=$(printf '%s' "$text" | jq -Rs '{text: .}')

    curl -sS -X POST -H 'Content-Type: application/json' \
        --max-time "${CURL_TIMEOUT:-5}" \
        --data "$payload" "$SLACK_WEBHOOK_URL" >/dev/null || \
        printf '[WARN] Slack 전송 실패\n' >&2
}

# -----------------------------------------------------------------------------
# 중복 억제 래퍼
#   notify <cooldown_key> <body>
#   key 별 마지막 발송 시각을 STATE_DIR 에 기록하여 ALERT_COOLDOWN 초 이내
#   동일 key 알림은 발송을 생략한다. key 분리:
#     xplad-service : systemd 서비스 비활성
#     xplad-rpc     : 로컬 RPC 응답 불가
#     xplad-status  : catching_up / 블록 높이 차이
# -----------------------------------------------------------------------------
notify() {
    key="$1"
    body="$2"
    cooldown="${ALERT_COOLDOWN:-1800}"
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
# 1) systemd 서비스 상태 점검 (옵션)
# -----------------------------------------------------------------------------
if [ -n "${XPLAD_SERVICE:-}" ] && command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet "$XPLAD_SERVICE"; then
        info "xplad systemd 서비스 비활성: ${XPLAD_SERVICE}"
        notify "xplad-service" \
            ":fire: *[${INSTANCE_NAME}] xplad 서비스 비정상*\n• systemd: ${XPLAD_SERVICE} is not active"
        exit 1
    fi
fi

# -----------------------------------------------------------------------------
# 2) 로컬 RPC /status 조회
# -----------------------------------------------------------------------------
local_status=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "${XPLAD_LOCAL_RPC}/status" 2>/dev/null) || local_status=""

if [ -z "$local_status" ] || ! printf '%s' "$local_status" | jq -e '.result.sync_info' >/dev/null 2>&1; then
    info "xplad 로컬 RPC 응답 없음/파싱 실패: ${XPLAD_LOCAL_RPC}/status"
    notify "xplad-rpc" \
        ":rotating_light: *[${INSTANCE_NAME}] xplad RPC 응답 없음*\n• endpoint: ${XPLAD_LOCAL_RPC}/status"
    exit 1
fi

local_height=$(printf '%s' "$local_status" | jq -r '.result.sync_info.latest_block_height')
local_time=$(printf '%s' "$local_status"   | jq -r '.result.sync_info.latest_block_time')
catching_up=$(printf '%s' "$local_status"  | jq -r '.result.sync_info.catching_up')

log "local: height=${local_height} catching_up=${catching_up}"

# -----------------------------------------------------------------------------
# 3) Public RPC /status 조회 후 높이 비교
# -----------------------------------------------------------------------------
public_status=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "${XPLAD_PUBLIC_RPC}/status" 2>/dev/null) || public_status=""

public_height=""
if printf '%s' "$public_status" | jq -e '.result.sync_info' >/dev/null 2>&1; then
    public_height=$(printf '%s' "$public_status" | jq -r '.result.sync_info.latest_block_height')
fi

log "public: height=${public_height:-N/A}"

# -----------------------------------------------------------------------------
# 4) 이상 판정
# -----------------------------------------------------------------------------
alerts=""

if [ "$catching_up" = "true" ]; then
    info "xplad catching_up = true (블록 동기화 중, local_height=${local_height})"
    alerts="${alerts}• catching_up = true (블록 동기화 중)\n"
fi

# 숫자 검증 후 차이 계산
case "$local_height" in
    ''|*[!0-9]*)
        info "xplad local_height 파싱 실패: '${local_height}'"
        alerts="${alerts}• 로컬 블록 높이 파싱 실패 (\`${local_height}\`)\n"
        ;;
esac

if [ -n "$public_height" ]; then
    case "$public_height" in
        ''|*[!0-9]*) ;;
        *)
            diff=$((public_height - local_height))
            [ "$diff" -lt 0 ] && diff=$((-diff))
            if [ "$diff" -gt "$XPLAD_HEIGHT_DIFF_THRESHOLD" ]; then
                info "xplad 블록 높이 차이 임계 초과: diff=${diff} > ${XPLAD_HEIGHT_DIFF_THRESHOLD} (local=${local_height}, public=${public_height})"
                alerts="${alerts}• 블록 높이 차이 ${diff} > 임계 ${XPLAD_HEIGHT_DIFF_THRESHOLD} (local=${local_height}, public=${public_height})\n"
            fi
            ;;
    esac
else
    info "xplad public RPC 응답 없음 — 높이 비교 생략 (endpoint=${XPLAD_PUBLIC_RPC}/status)"
    notify "xplad-public-rpc" \
        ":satellite_antenna: *[${INSTANCE_NAME}] xplad public RPC 응답 없음*\n• endpoint: ${XPLAD_PUBLIC_RPC}/status\n• 로컬-퍼블릭 블록 높이 비교를 수행할 수 없음\n• 로컬 노드 RPC 는 정상 응답 (local_height=${local_height}, catching_up=${catching_up})"
fi

# -----------------------------------------------------------------------------
# 5) 알림
# -----------------------------------------------------------------------------
if [ -n "$alerts" ]; then
    header=":warning: *[${INSTANCE_NAME}] xplad 노드 상태 이상*"
    body=$(printf '%s\n• local_height: %s\n• public_height: %s\n• latest_block_time: %s\n\n%s' \
        "$header" "$local_height" "${public_height:-N/A}" "$local_time" "$alerts")
    notify "xplad-status" "$body"
    exit 1
fi

info "OK"
exit 0
