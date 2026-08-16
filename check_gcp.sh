#!/usr/bin/env sh
# =============================================================================
# check_gcp.sh
# GCP 인스턴스의 CPU / RAM / Swap / Disk 사용량을 점검하여
# config.env 에 정의된 임계값을 초과할 경우 Slack 으로 알림을 전송한다.
# `--boot` 는 재부팅 후 ssh.service + 네트워크 준비 시점에 SSH 접속 가능 정보를 보낸다.
#
# 사용법:
#   ./check_gcp.sh                # 임계값 초과 시에만 알림
#   ./check_gcp.sh --verbose      # 항상 현재 사용량을 stdout 에 출력
#   ./check_gcp.sh --boot         # 재부팅 후 SSH 가능 정보 알림 (boot_id 당 1회)
#   ./check_gcp.sh --boot --verbose
# =============================================================================

unset LD_PRELOAD
set -u

# free / df / date 등의 출력을 로케일과 무관하게 영문/표준 포맷으로 고정
# (한국어 로케일에서는 "Mem:" / "Swap:" 가 "메모리:" / "스왑:" 으로 나와 파싱 실패)
LC_ALL=C
LANG=C
export LC_ALL LANG

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="$SCRIPT_DIR/config.env"

# config.env source 가 덮어쓰기 전에 호출 측 환경변수를 보존한다.
# (예: STATE_DIR=/tmp/x SLACK_WEBHOOK_URL= GCP_BOOT_NOTIFY=0 ./check_gcp.sh --boot)
_pre_gcp_boot_set=0
[ "${GCP_BOOT_NOTIFY+set}" = set ] && { _pre_gcp_boot="$GCP_BOOT_NOTIFY"; _pre_gcp_boot_set=1; }
_pre_state_set=0
[ "${STATE_DIR+set}" = set ] && { _pre_state="$STATE_DIR"; _pre_state_set=1; }
_pre_slack_set=0
[ "${SLACK_WEBHOOK_URL+set}" = set ] && { _pre_slack="$SLACK_WEBHOOK_URL"; _pre_slack_set=1; }

if [ ! -r "$ENV_FILE" ]; then
    printf '[ERROR] env 파일을 찾을 수 없습니다: %s\n' "$ENV_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENV_FILE"

[ "$_pre_gcp_boot_set" -eq 1 ] && GCP_BOOT_NOTIFY="$_pre_gcp_boot"
[ "$_pre_state_set" -eq 1 ] && STATE_DIR="$_pre_state"
[ "$_pre_slack_set" -eq 1 ] && SLACK_WEBHOOK_URL="$_pre_slack"

VERBOSE=0
BOOT_NOTIFY=0
for arg in "$@"; do
    case "$arg" in
        --verbose) VERBOSE=1 ;;
        --boot)    BOOT_NOTIFY=1 ;;
        *)
            printf '[ERROR] 알 수 없는 인자: %s (지원: --verbose, --boot)\n' "$arg" >&2
            exit 1
            ;;
    esac
done

GCP_BOOT_NOTIFY="${GCP_BOOT_NOTIFY:-1}"

log() {
    [ "$VERBOSE" -eq 1 ] && printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# verbose 와 무관하게 항상 출력 (cron 로그 기록 용도)
info() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# -----------------------------------------------------------------------------
# Slack 전송 헬퍼
# -----------------------------------------------------------------------------
send_slack() {
    text="$1"
    [ -z "${SLACK_WEBHOOK_URL:-}" ] && {
        printf '[WARN] SLACK_WEBHOOK_URL 미설정\n' >&2
        return 0
    }

    # 호출 측에서 "\n" 같은 백슬래시 escape 를 썼다면 실제 제어문자로 변환
    text=$(printf '%b' "$text")

    if command -v jq >/dev/null 2>&1; then
        payload=$(printf '%s' "$text" | jq -Rs '{text: .}')
    else
        escaped=$(printf '%s' "$text" \
            | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
            | awk 'BEGIN{ORS="\\n"} {print}')
        payload=$(printf '{"text":"%s"}' "$escaped")
    fi

    if curl -sS -X POST -H 'Content-Type: application/json' \
        --max-time "${CURL_TIMEOUT:-5}" \
        --data "$payload" "$SLACK_WEBHOOK_URL" >/dev/null; then
        return 0
    fi
    printf '[WARN] Slack 전송 실패\n' >&2
    return 1
}

# -----------------------------------------------------------------------------
# 중복 억제 래퍼
#   notify <cooldown_key> <body>
#   key 별 마지막 발송 시각을 STATE_DIR 에 기록하여 ALERT_COOLDOWN 초 이내
#   동일 key 알림은 발송을 생략한다.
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
        send_slack "$body" || true
        : > "$stamp" 2>/dev/null || true
        info "alert sent (key=$key)"
    else
        info "alert suppressed (key=$key, ${diff}s since last < cooldown ${cooldown}s)"
    fi
}

# -----------------------------------------------------------------------------
# --boot : 재부팅 후 SSH 가능 정보 알림 (CPU 샘플링 없음)
#   /proc/sys/kernel/random/boot_id 가 $STATE_DIR/last_boot_id 와 다를 때만 발송.
#   ALERT_COOLDOWN 을 쓰지 않는다. Slack 성공 후에만 boot_id 를 기록하여
#   전송 실패 시 systemd Restart=on-failure 가 같은 부팅에서 재시도할 수 있게 한다.
# -----------------------------------------------------------------------------
notify_boot() {
    if [ "$GCP_BOOT_NOTIFY" != "1" ]; then
        info "OK (GCP_BOOT_NOTIFY=$GCP_BOOT_NOTIFY — boot notify disabled)"
        return 0
    fi

    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
    if ! mkdir -p "$state_dir" 2>/dev/null || [ ! -w "$state_dir" ]; then
        info "[ERROR] STATE_DIR 쓰기 불가: $state_dir"
        return 1
    fi
    stamp="$state_dir/last_boot_id"
    boot_id=$(tr -d ' \t\n' < /proc/sys/kernel/random/boot_id 2>/dev/null || true)
    if [ -z "$boot_id" ]; then
        info "[ERROR] /proc/sys/kernel/random/boot_id 를 읽을 수 없습니다"
        return 1
    fi

    prev=""
    [ -r "$stamp" ] && prev=$(tr -d ' \t\n' < "$stamp" 2>/dev/null || true)
    if [ -n "$prev" ] && [ "$prev" = "$boot_id" ]; then
        info "boot notify skipped (same boot_id=$boot_id)"
        return 0
    fi

    boot_time=$(uptime -s 2>/dev/null || echo "N/A")
    up_sec=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo "N/A")
    kernel=$(uname -r 2>/dev/null || echo "N/A")
    log "boot_id=$boot_id prev=${prev:-none} uptime=${up_sec}s kernel=$kernel"

    info "GCP 인스턴스 부팅 완료 — SSH 접속 가능 (uptime=${up_sec}s, kernel=$kernel)"
    body=":white_check_mark: *[${INSTANCE_NAME}] GCP 인스턴스 부팅 완료 — SSH 접속 가능*"
    body="${body}\n• hostname: \`${INSTANCE_NAME}\`"
    body="${body}\n• boot time: \`${boot_time}\`"
    body="${body}\n• uptime: ${up_sec}s"
    body="${body}\n• kernel: \`${kernel}\`"

    if send_slack "$body"; then
        if ! printf '%s\n' "$boot_id" > "$stamp"; then
            info "[ERROR] last_boot_id 기록 실패: $stamp"
            return 1
        fi
        info "alert sent (key=gcp-booted)"
        return 0
    fi
    info "boot notify failed (slack) — will retry"
    return 1
}

if [ "$BOOT_NOTIFY" -eq 1 ]; then
    notify_boot
    exit $?
fi

# -----------------------------------------------------------------------------
# 메트릭 수집
# -----------------------------------------------------------------------------

# /proc/stat 1초 샘플링으로 CPU 사용률 계산 (idle 제외 비율)
get_cpu_usage() {
    read1=$(awk '/^cpu /{
        idle=$5+$6; total=0;
        for(i=2;i<=NF;i++) total+=$i;
        print idle" "total
    }' /proc/stat)
    sleep 1
    read2=$(awk '/^cpu /{
        idle=$5+$6; total=0;
        for(i=2;i<=NF;i++) total+=$i;
        print idle" "total
    }' /proc/stat)

    prev_idle=$(echo "$read1"  | awk '{print $1}')
    prev_total=$(echo "$read1" | awk '{print $2}')
    curr_idle=$(echo "$read2"  | awk '{print $1}')
    curr_total=$(echo "$read2" | awk '{print $2}')

    awk -v pi="$prev_idle" -v pt="$prev_total" \
        -v ci="$curr_idle" -v ct="$curr_total" \
        'BEGIN{
            dt=ct-pt; di=ci-pi;
            if (dt<=0) { print "0.0"; exit }
            printf "%.1f", (dt-di)*100/dt
        }'
}

get_ram_usage() {
    free | awk '/^Mem:/ { if ($2>0) printf "%.1f", $3*100/$2; else print "0.0" }'
}

get_swap_usage() {
    free | awk '/^Swap:/ { if ($2>0) printf "%.1f", $3*100/$2; else print "0.0" }'
}

# 인자로 받은 마운트 포인트의 사용률(%) 반환 (마운트 없으면 빈 문자열)
get_disk_usage() {
    mp="$1"
    [ -d "$mp" ] || { printf ''; return; }
    df -P "$mp" 2>/dev/null | awk 'NR==2 { sub("%","",$5); print $5 }'
}

# 부동소수 비교 (a > b ?)
gt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 > b+0)}'; }

# -----------------------------------------------------------------------------
# 점검 실행
# -----------------------------------------------------------------------------
cpu=$(get_cpu_usage)
ram=$(get_ram_usage)
swap=$(get_swap_usage)

log "CPU=${cpu}% RAM=${ram}% SWAP=${swap}%"

alerts=""

if gt "$cpu" "${CPU_THRESHOLD:-85}"; then
    info "CPU 임계 초과: ${cpu}% > ${CPU_THRESHOLD}%"
    alerts="${alerts}• CPU: ${cpu}% (임계 ${CPU_THRESHOLD}%)\n"
fi

if gt "$ram" "${RAM_THRESHOLD:-85}"; then
    info "RAM 임계 초과: ${ram}% > ${RAM_THRESHOLD}%"
    alerts="${alerts}• RAM: ${ram}% (임계 ${RAM_THRESHOLD}%)\n"
fi

if gt "$swap" "${SWAP_THRESHOLD:-50}"; then
    info "Swap 임계 초과: ${swap}% > ${SWAP_THRESHOLD}%"
    alerts="${alerts}• Swap: ${swap}% (임계 ${SWAP_THRESHOLD}%)\n"
fi

# Disk: 설정된 모든 마운트 포인트 순회
MOUNTS="${DISK_MOUNTPOINTS:-/}"
for mp in $MOUNTS; do
    usage=$(get_disk_usage "$mp")
    [ -z "$usage" ] && continue
    log "DISK ${mp}=${usage}%"
    if gt "$usage" "${DISK_THRESHOLD:-85}"; then
        info "Disk ${mp} 임계 초과: ${usage}% > ${DISK_THRESHOLD}%"
        alerts="${alerts}• Disk ${mp}: ${usage}% (임계 ${DISK_THRESHOLD}%)\n"
    fi
done

# -----------------------------------------------------------------------------
# 알림
# -----------------------------------------------------------------------------
if [ -n "$alerts" ]; then
    header=":rotating_light: *[${INSTANCE_NAME}] GCP 리소스 임계치 초과*"
    body=$(printf '%s\n현재 사용량: CPU=%s%%  RAM=%s%%  Swap=%s%%\n\n%s' \
        "$header" "$cpu" "$ram" "$swap" "$alerts")
    notify "gcp" "$body"
    exit 1
fi

info "OK"
exit 0
