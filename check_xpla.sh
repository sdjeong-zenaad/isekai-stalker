#!/usr/bin/env sh
# =============================================================================
# check_xpla.sh
# Cosmos SDK / CometBFT 기반 XPLA 체인 노드(xplad daemon)의 상태를 점검한다.
#   - 로컬 RPC(/status) 응답 여부
#   - catching_up 플래그 (true 면 동기화 중 → 알림)
#   - public RPC 와의 블록 높이 차이 (HEIGHT_DIFF_THRESHOLD 초과 시 알림)
#   - (선택) systemd 서비스 active 여부
#   - FCD/LCD XPLA total supply 값이 직전 점검과 다르면 알림 (로컬 노드와 무관)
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
# Slack 전송 헬퍼 (check_sys.sh 와 동일 포맷)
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
#     xplad-supply  : FCD/LCD total supply 변경 (쿨다운 없음, 스냅샷 기준)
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
# XPLA total supply 감시 (로컬 노드와 독립)
#   FCD: 사람이 읽는 XPLA 단위 문자열
#   LCD: axpla 최소단위 amount
#   첫 관측은 기준선만 저장. 이후 값이 달라지면 경고.
#   ALERT_COOLDOWN 없음. Slack 시도 후에만 스냅샷을 갱신한다.
# -----------------------------------------------------------------------------
supply_trim() {
    printf '%s' "$1" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

supply_http_get() {
    curl -sS --max-time "${CURL_TIMEOUT:-5}" "$1" 2>/dev/null || true
}

supply_write_snap() {
    snap="$1"
    fcd="$2"
    lcd="$3"
    tmp="${snap}.tmp.$$"
    printf 'fcd=%s\nlcd=%s\n' "$fcd" "$lcd" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$snap"
}

# 변경이 있어 알림했으면 1, 아니면 0 (조회 실패만이면 0)
# 이전·현재 값을 원본 단위로 빼고 XPLA 단위로 표시한다.
supply_delta() {
    if [ -z "$1" ] || [ -z "$2" ]; then
        printf '차액 N/A'
    elif [ "$1" = "$2" ]; then
        printf '차액 0 XPLA'
    else
        python3 - "$1" "$2" "$3" <<'PYTHON' || printf '차액 N/A'
from decimal import Decimal, InvalidOperation, getcontext
import sys

previous, current, scale = sys.argv[1:]
getcontext().prec = len(previous) + len(current) + 1
try:
    delta = (Decimal(current) - Decimal(previous)).scaleb(-int(scale))
except InvalidOperation:
    sys.exit(1)
amount = format(delta, "f")
if "." in amount:
    amount = amount.rstrip("0").rstrip(".")
print(f"차액 {amount} XPLA")
PYTHON
    fi
}

check_xpla_supply() {
    [ "${XPLAD_SUPPLY_WATCH:-0}" = "1" ] || return 0

    fcd_url="${XPLAD_SUPPLY_FCD_URL:-https://dimension-fcd.xpla.dev/v1/bank/xplasupply/total}"
    lcd_url="${XPLAD_SUPPLY_LCD_URL:-https://dimension-lcd.xpla.dev/cosmos/bank/v1beta1/supply/by_denom?denom=axpla}"
    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
    snap="${state_dir}/last_xpla_supply"

    if ! mkdir -p "$state_dir" 2>/dev/null || [ ! -w "$state_dir" ]; then
        info "[ERROR] STATE_DIR 쓰기 불가: $state_dir"
        return 1
    fi

    fcd_now=""
    lcd_now=""
    fcd_raw=$(supply_http_get "$fcd_url")
    fcd_raw=$(supply_trim "$fcd_raw")
    case "$fcd_raw" in
        ''|*[!0-9.]*)
            info "xpla supply FCD 조회 실패 또는 파싱 불가: ${fcd_url}"
            ;;
        *)
            fcd_now="$fcd_raw"
            ;;
    esac

    lcd_raw=$(supply_http_get "$lcd_url")
    lcd_amt=$(printf '%s' "$lcd_raw" | jq -r '.amount.amount // empty' 2>/dev/null || true)
    lcd_amt=$(supply_trim "$lcd_amt")
    case "$lcd_amt" in
        ''|*[!0-9]*)
            info "xpla supply LCD 조회 실패 또는 파싱 불가: ${lcd_url}"
            ;;
        *)
            lcd_now="$lcd_amt"
            ;;
    esac

    prev_fcd=""
    prev_lcd=""
    if [ -r "$snap" ]; then
        prev_fcd=$(awk -F= '/^fcd=/{print substr($0,5); exit}' "$snap")
        prev_lcd=$(awk -F= '/^lcd=/{print substr($0,5); exit}' "$snap")
    fi

    fcd_delta=$(supply_delta "$prev_fcd" "$fcd_now" 0)
    lcd_delta=$(supply_delta "$prev_lcd" "$lcd_now" 18)
    info "xpla supply FCD=${fcd_now:-N/A} ($fcd_delta) LCD_axpla=${lcd_now:-N/A} ($lcd_delta)"

    if [ -z "$fcd_now" ] && [ -z "$lcd_now" ]; then
        return 0
    fi

    # 이번 조회 실패한 쪽은 이전 값을 유지해 다음 비교 기준이 비지 않게 한다
    save_fcd="$fcd_now"
    save_lcd="$lcd_now"
    [ -n "$save_fcd" ] || save_fcd="$prev_fcd"
    [ -n "$save_lcd" ] || save_lcd="$prev_lcd"

    if [ ! -r "$snap" ]; then
        if supply_write_snap "$snap" "$save_fcd" "$save_lcd"; then
            info "xpla supply 기준선 저장 (FCD=${save_fcd:-N/A}, LCD=${save_lcd:-N/A}, 알림 없음)"
        else
            info "[ERROR] xpla supply 기준선 기록 실패: $snap"
        fi
        return 0
    fi

    changed=0
    body=""
    fill=0
    if [ -n "$fcd_now" ] && [ -z "$prev_fcd" ]; then
        fill=1
        info "xpla supply FCD 기준선 보완: ${fcd_now}"
    elif [ -n "$fcd_now" ] && [ -n "$prev_fcd" ] && [ "$fcd_now" != "$prev_fcd" ]; then
        changed=1
        info "xpla supply FCD 변경: ${prev_fcd} → ${fcd_now} ($fcd_delta)"
        body="${body}\n• FCD \`${fcd_url}\`\n  \`${prev_fcd}\` → \`${fcd_now}\` ($fcd_delta)"
    fi
    if [ -n "$lcd_now" ] && [ -z "$prev_lcd" ]; then
        fill=1
        info "xpla supply LCD 기준선 보완: ${lcd_now}"
    elif [ -n "$lcd_now" ] && [ -n "$prev_lcd" ] && [ "$lcd_now" != "$prev_lcd" ]; then
        changed=1
        info "xpla supply LCD 변경: ${prev_lcd} → ${lcd_now} ($lcd_delta)"
        body="${body}\n• LCD \`${lcd_url}\`\n  \`${prev_lcd}\` → \`${lcd_now}\` axpla ($lcd_delta)"
    fi

    if [ "$changed" -eq 0 ]; then
        if [ "$fill" -eq 1 ]; then
            supply_write_snap "$snap" "$save_fcd" "$save_lcd" || \
                info "[ERROR] xpla supply 기준선 보완 기록 실패: $snap"
        fi
        return 0
    fi

    header=":warning: *[${INSTANCE_NAME}] XPLA total supply 변경*"
    msg=$(printf '%s%s' "$header" "$body")
    send_slack "$msg"
    info "alert sent (key=xplad-supply)"
    if ! supply_write_snap "$snap" "$save_fcd" "$save_lcd"; then
        info "[ERROR] xpla supply 스냅샷 기록 실패: $snap"
    fi
    return 1
}

supply_rc=0
check_xpla_supply || supply_rc=1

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

if [ "$supply_rc" -ne 0 ]; then
    exit 1
fi

info "OK"
exit 0
