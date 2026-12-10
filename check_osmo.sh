#!/usr/bin/env sh
# =============================================================================
# check_osmo.sh
# Cosmos SDK / CometBFT 기반 osmosis 노드의 상태를 점검한다.
#   - 로컬 RPC(/status) 응답 여부
#   - catching_up 플래그 (true 면 동기화 중 → 알림)
#   - public RPC 와의 블록 높이 차이 (OSMO_HEIGHT_DIFF_THRESHOLD 초과 시 알림)
#   - (선택) systemd 서비스 active 여부
# 이상 감지 시 Slack 으로 알림 전송.
#
# 사용법:
#   ./check_osmo.sh
#   ./check_osmo.sh --verbose
# =============================================================================

unset LD_PRELOAD
set -u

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

for bin in curl jq; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf '[ERROR] 필수 명령이 없습니다: %s\n' "$bin" >&2
        exit 1
    }
done

# 변수 기본값 (config.env 누락 대비)
OSMO_LOCAL_RPC="${OSMO_LOCAL_RPC:-http://localhost:26657}"
OSMO_PUBLIC_RPC="${OSMO_PUBLIC_RPC:-https://rpc.osmosis.zone}"
OSMO_HEIGHT_DIFF_THRESHOLD="${OSMO_HEIGHT_DIFF_THRESHOLD:-20}"

# -----------------------------------------------------------------------------
# Slack 전송 헬퍼
# -----------------------------------------------------------------------------
send_slack() {
    text="$1"
    [ -z "${SLACK_WEBHOOK_URL:-}" ] && {
        printf '[WARN] SLACK_WEBHOOK_URL 미설정\n' >&2
        return 0
    }

    text=$(printf '%b' "$text")
    payload=$(printf '%s' "$text" | jq -Rs '{text: .}')

    curl -sS -X POST -H 'Content-Type: application/json' \
        --max-time "${CURL_TIMEOUT:-5}" \
        --data "$payload" "$SLACK_WEBHOOK_URL" >/dev/null || \
        printf '[WARN] Slack 전송 실패\n' >&2
}

# -----------------------------------------------------------------------------
# 중복 억제 래퍼
#   key 분리:
#     osmo-service    : systemd 서비스 비활성
#     osmo-rpc        : 로컬 RPC 응답 불가
#     osmo-status     : catching_up / 블록 높이 차이
#     osmo-public-rpc : public RPC 응답 불가 (외부 의존성)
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
if [ -n "${OSMO_SERVICE:-}" ] && command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet "$OSMO_SERVICE"; then
        info "osmosis systemd 서비스 비활성: ${OSMO_SERVICE}"
        notify "osmo-service" \
            ":fire: *[${INSTANCE_NAME}] osmosis 서비스 비정상*\n• systemd: ${OSMO_SERVICE} is not active"
        exit 1
    fi
fi

# -----------------------------------------------------------------------------
# 2) 로컬 RPC /status 조회
# -----------------------------------------------------------------------------
local_status=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "${OSMO_LOCAL_RPC}/status" 2>/dev/null) || local_status=""

if [ -z "$local_status" ] || ! printf '%s' "$local_status" | jq -e '.result.sync_info' >/dev/null 2>&1; then
    info "osmosis 로컬 RPC 응답 없음/파싱 실패: ${OSMO_LOCAL_RPC}/status"
    notify "osmo-rpc" \
        ":rotating_light: *[${INSTANCE_NAME}] osmosis RPC 응답 없음*\n• endpoint: ${OSMO_LOCAL_RPC}/status"
    exit 1
fi

local_height=$(printf '%s' "$local_status" | jq -r '.result.sync_info.latest_block_height')
local_time=$(printf '%s' "$local_status"   | jq -r '.result.sync_info.latest_block_time')
catching_up=$(printf '%s' "$local_status"  | jq -r '.result.sync_info.catching_up')

log "local: height=${local_height} catching_up=${catching_up}"

# -----------------------------------------------------------------------------
# 3) Public RPC /status 조회 후 높이 비교
# -----------------------------------------------------------------------------
public_status=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "${OSMO_PUBLIC_RPC}/status" 2>/dev/null) || public_status=""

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
    info "osmosis catching_up = true (블록 동기화 중, local_height=${local_height})"
    alerts="${alerts}• catching_up = true (블록 동기화 중)\n"
fi

case "$local_height" in
    ''|*[!0-9]*)
        info "osmosis local_height 파싱 실패: '${local_height}'"
        alerts="${alerts}• 로컬 블록 높이 파싱 실패 (\`${local_height}\`)\n"
        ;;
esac

if [ -n "$public_height" ]; then
    case "$public_height" in
        ''|*[!0-9]*) ;;
        *)
            diff=$((public_height - local_height))
            [ "$diff" -lt 0 ] && diff=$((-diff))
            if [ "$diff" -gt "$OSMO_HEIGHT_DIFF_THRESHOLD" ]; then
                info "osmosis 블록 높이 차이 임계 초과: diff=${diff} > ${OSMO_HEIGHT_DIFF_THRESHOLD} (local=${local_height}, public=${public_height})"
                alerts="${alerts}• 블록 높이 차이 ${diff} > 임계 ${OSMO_HEIGHT_DIFF_THRESHOLD} (local=${local_height}, public=${public_height})\n"
            fi
            ;;
    esac
else
    info "osmosis public RPC 응답 없음 — 높이 비교 생략 (endpoint=${OSMO_PUBLIC_RPC}/status)"
    notify "osmo-public-rpc" \
        ":satellite_antenna: *[${INSTANCE_NAME}] osmosis public RPC 응답 없음*\n• endpoint: ${OSMO_PUBLIC_RPC}/status\n• 로컬-퍼블릭 블록 높이 비교를 수행할 수 없음\n• 로컬 노드 RPC 는 정상 응답 (local_height=${local_height}, catching_up=${catching_up})"
fi

# -----------------------------------------------------------------------------
# 5) 알림
# -----------------------------------------------------------------------------
if [ -n "$alerts" ]; then
    header=":warning: *[${INSTANCE_NAME}] osmosis 노드 상태 이상*"
    body=$(printf '%s\n• local_height: %s\n• public_height: %s\n• latest_block_time: %s\n\n%s' \
        "$header" "$local_height" "${public_height:-N/A}" "$local_time" "$alerts")
    notify "osmo-status" "$body"
    exit 1
fi

info "OK"
exit 0
