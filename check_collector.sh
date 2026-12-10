#!/usr/bin/env sh
# =============================================================================
# check_collector.sh
# pm2 로 동작하는 collector 프로세스(주로 xpla-mainnet-collector 인스턴스)가
# XPLA 체인을 잘 따라가고 있는지 점검한다.
#   1) pm2 jlist 로 프로세스 상태 (online 여부 / pid / 재시작 횟수)
#   2) 직전 점검 대비 재시작 빈도 증가 감지
#   3) pm2 out 로그의 마지막 `flow.loop.block| block height X / Y` 라인 추출
#      → 처리 블록 높이를 XPLA public RPC 의 헤드와 비교
#
# 알림 키:
#   collector-pm2         : pm2 daemon 또는 collector 프로세스 이상 (status != online)
#   collector-log         : out log 접근 / 패턴 파싱 실패
#   collector-public-rpc  : XPLA public RPC 응답 없음 (외부 의존성, exit 0 으로 OK 처리)
#   collector-lag         : 처리 블록 vs 체인 헤드 차이가 임계 초과
#   collector-restart     : 직전 점검 이후 재시작 N회 이상
#
# 사용법:
#   ./check_collector.sh
#   ./check_collector.sh --verbose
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

for bin in jq curl awk sed; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf '[ERROR] 필수 명령이 없습니다: %s\n' "$bin" >&2
        exit 1
    }
done

PM2_BIN="${PM2_BIN:-pm2}"
COLLECTOR_PM2_NAME="${COLLECTOR_PM2_NAME:-collector}"
COLLECTOR_HEIGHT_DIFF_THRESHOLD="${COLLECTOR_HEIGHT_DIFF_THRESHOLD:-30}"
COLLECTOR_LOG_TAIL_LINES="${COLLECTOR_LOG_TAIL_LINES:-1000}"
COLLECTOR_RESTART_THRESHOLD="${COLLECTOR_RESTART_THRESHOLD:-3}"
COLLECTOR_PM2_TIMEOUT="${COLLECTOR_PM2_TIMEOUT:-10}"

# -----------------------------------------------------------------------------
# pm2 바이너리 위치 자동 해석.
# install.sh 가 systemd 서비스 PATH 를 보강하기 전 / 또는 PM2_BIN 미설정 상태에서도
# 단독 실행이 가능하도록, 다음 순서로 절대경로를 찾는다:
#   1) PM2_BIN 가 절대/상대경로로 명시되어 실행 가능
#   2) 현재 PATH 검색 (`command -v`)
#   3) ~/.nvm/alias/default 또는 ~/.nvm/versions/node/<latest>/bin/pm2 (NVM 설치)
#   4) ~/.npm-global/bin, ~/.local/bin, /usr/local/bin, /usr/bin 등 표준 위치
# -----------------------------------------------------------------------------
resolve_pm2() {
    h="${HOME:-$(getent passwd "$(id -un 2>/dev/null)" 2>/dev/null | cut -d: -f6 || true)}"

    if [ -n "${PM2_BIN:-}" ] && [ "${PM2_BIN:-}" != "pm2" ] && [ -x "$PM2_BIN" ]; then
        printf '%s\n' "$PM2_BIN"
        return 0
    fi

    cand=$(command -v "${PM2_BIN:-pm2}" 2>/dev/null || true)
    if [ -n "$cand" ] && [ -x "$cand" ]; then
        printf '%s\n' "$cand"
        return 0
    fi

    if [ -n "$h" ] && [ -d "$h/.nvm/versions/node" ]; then
        if [ -r "$h/.nvm/alias/default" ]; then
            ver=$(head -n1 "$h/.nvm/alias/default" 2>/dev/null || true)
            if [ -n "$ver" ]; then
                c="$h/.nvm/versions/node/$ver/bin/pm2"
                [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
            fi
        fi
        latest=$(ls -1 "$h/.nvm/versions/node" 2>/dev/null | sort -V | tail -n1 || true)
        if [ -n "$latest" ]; then
            c="$h/.nvm/versions/node/$latest/bin/pm2"
            [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
        fi
    fi

    if [ -n "$h" ]; then
        for c in "$h/.npm-global/bin/pm2" "$h/.local/bin/pm2"; do
            [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
        done
    fi
    for c in /usr/local/bin/pm2 /usr/bin/pm2; do
        [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    return 1
}

resolved_pm2=$(resolve_pm2 || true)
if [ -n "$resolved_pm2" ]; then
    PM2_BIN="$resolved_pm2"
    # pm2 는 `#!/usr/bin/env node` 셔뱅 스크립트이므로 실행 시점에 node 도 PATH 에서
    # 찾아야 한다. nvm 설치 시 node 와 pm2 는 동일 디렉터리에 있으므로 그 디렉터리를
    # PATH 앞에 추가해 `env node` 가 정확한 node 를 찾도록 보장한다.
    pm2_dir=$(dirname "$PM2_BIN")
    case ":$PATH:" in
        *":$pm2_dir:"*) log "pm2 resolved: $PM2_BIN (PATH 에 $pm2_dir 이미 포함)" ;;
        *) PATH="$pm2_dir:$PATH"; export PATH
           log "pm2 resolved: $PM2_BIN (PATH 앞에 $pm2_dir 추가)" ;;
    esac
fi

# -----------------------------------------------------------------------------
# Slack / Cooldown 헬퍼 (다른 점검 스크립트와 동일 패턴)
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

notify() {
    key="$1"
    body="$2"
    cooldown="${ALERT_COOLDOWN:-1800}"
    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"

    mkdir -p "$state_dir" 2>/dev/null || true
    if [ ! -d "$state_dir" ] || [ ! -w "$state_dir" ]; then
        send_slack "$body"
        info "alert sent (key=$key, state_dir unavailable: $state_dir)"
        return
    fi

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
# 1) pm2 daemon 통신 → collector entry 추출
# -----------------------------------------------------------------------------
if [ ! -x "$PM2_BIN" ] && ! command -v "$PM2_BIN" >/dev/null 2>&1; then
    info "pm2 바이너리 미발견 (PM2_BIN=$PM2_BIN). PATH / NVM / 표준 위치 모두 실패."
    notify "collector-pm2" \
        ":boom: *[${INSTANCE_NAME}] pm2 바이너리 미발견*\n• PM2_BIN=${PM2_BIN}\n• PATH=${PATH}\n• ~/.nvm/versions/node 및 표준 위치 스캔도 실패"
    exit 1
fi

# pm2 jlist 가 hang 하는 케이스 (pm2 daemon 죽음 등) 방어용 timeout.
# stderr 은 파일로 캡처해 실패 시 진단에 활용한다.
PM2_STDERR=$(mktemp 2>/dev/null || printf '/tmp/check_collector.%s.err' "$$")
trap 'rm -f "$PM2_STDERR" 2>/dev/null' EXIT INT TERM

if command -v timeout >/dev/null 2>&1; then
    jlist=$(timeout "$COLLECTOR_PM2_TIMEOUT" "$PM2_BIN" jlist 2>"$PM2_STDERR") || jlist=""
else
    jlist=$("$PM2_BIN" jlist 2>"$PM2_STDERR") || jlist=""
fi

# NOTE: pm2 출력에는 PS1 같은 escape 가 잔뜩 들어있어 `echo "$jlist"` 로 흘리면
# dash 의 echo 가 backslash 를 해석해 JSON 이 깨진다 (\\u → \u → 잘못된 unicode escape).
# JSON 을 jq 로 흘릴 때는 반드시 `printf '%s'` 를 사용한다.
if [ -z "$jlist" ] || ! printf '%s' "$jlist" | jq -e 'type == "array"' >/dev/null 2>&1; then
    err_msg=$(awk 'NF { last=$0 } END { print last }' "$PM2_STDERR" 2>/dev/null || true)
    [ -z "$err_msg" ] && err_msg="(stderr 비어있음)"
    info "pm2 jlist 실패 (PM2_BIN=$PM2_BIN). stderr: $err_msg"
    notify "collector-pm2" \
        ":fire: *[${INSTANCE_NAME}] pm2 jlist 실패*\n• pm2 daemon 미동작 가능성\n• PM2_BIN=\`$PM2_BIN\`\n• stderr: \`$err_msg\`\n• 확인: \`$PM2_BIN ls\`"
    exit 1
fi

entry=$(printf '%s' "$jlist" | jq --arg name "$COLLECTOR_PM2_NAME" '.[] | select(.name == $name)' 2>/dev/null)

if [ -z "$entry" ]; then
    registered=$(printf '%s' "$jlist" | jq -r '[.[].name] | join(", ")')
    info "collector(name=$COLLECTOR_PM2_NAME) 가 pm2 jlist 에 없음 (등록된: ${registered:-(none)})"
    notify "collector-pm2" \
        ":fire: *[${INSTANCE_NAME}] collector 프로세스 미등록*\n• pm2 name=\`${COLLECTOR_PM2_NAME}\` 가 jlist 에 없음\n• 등록된 프로세스: ${registered}"
    exit 1
fi

status=$(printf '%s' "$entry"        | jq -r '.pm2_env.status // "unknown"')
restart_time=$(printf '%s' "$entry"  | jq -r '.pm2_env.restart_time // 0')
pid=$(printf '%s' "$entry"           | jq -r '.pid // 0')
out_log=$(printf '%s' "$entry"       | jq -r '.pm2_env.pm_out_log_path // empty')
uptime_ms=$(printf '%s' "$entry"     | jq -r '.pm2_env.pm_uptime // 0')

# 숫자 정규화
case "$restart_time" in ''|*[!0-9]*) restart_time=0 ;; esac

if [ "$status" != "online" ]; then
    info "collector pm2 status=$status (pid=$pid, restarts=$restart_time)"
    notify "collector-pm2" \
        ":fire: *[${INSTANCE_NAME}] collector pm2 상태 이상*\n• status: ${status}\n• pid: ${pid}\n• restarts: ${restart_time}"
    exit 1
fi

# -----------------------------------------------------------------------------
# 2) 재시작 횟수 추적 (직전 점검 대비 증가량)
# -----------------------------------------------------------------------------
# state_dir 가 사용 가능해야만 의미 있는 추적이 가능하다.
# 사용 불가 (install.sh 실행 전 단독 실행 / 권한 부족 등) 시에는 추적 자체를 skip
# 하여 첫 실행에서 누적 재시작 횟수가 통째로 "새 재시작"으로 잘못 보고되는 일을 막는다.
state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
restart_state="$state_dir/collector_restart.txt"
restart_tracking=0    # 1 = 추적 가능, 0 = state_dir 사용 불가로 skip
new_restarts=0
prev_restart=0

if [ -d "$state_dir" ] && [ -w "$state_dir" ]; then
    restart_tracking=1
    if [ -r "$restart_state" ]; then
        prev_restart=$(cat "$restart_state" 2>/dev/null || echo 0)
        case "$prev_restart" in ''|*[!0-9]*) prev_restart=0 ;; esac
        new_restarts=$((restart_time - prev_restart))
        # pm2 reset 등으로 카운터가 줄어든 경우는 0 으로 정규화
        [ "$new_restarts" -lt 0 ] && new_restarts=0
    fi
    # state 파일 갱신 (실패해도 본 점검은 계속)
    printf '%s\n' "$restart_time" > "$restart_state" 2>/dev/null || true
else
    log "state_dir($state_dir) 사용 불가 → restart 추적 skip (new_restarts 평가 안 함)"
fi

if [ "$restart_tracking" -eq 1 ]; then
    log "pm2: status=$status pid=$pid restarts=$restart_time (new=$new_restarts) out_log=$out_log"
else
    log "pm2: status=$status pid=$pid restarts=$restart_time (new=N/A — state_dir 불가) out_log=$out_log"
fi

# -----------------------------------------------------------------------------
# 3) out 로그에서 마지막 처리 블록 추출
# -----------------------------------------------------------------------------
if [ -z "$out_log" ] || [ ! -r "$out_log" ]; then
    info "collector out log 접근 불가: path=${out_log:-(empty)} readable=$([ -r "$out_log" ] && echo y || echo n)"
    notify "collector-log" \
        ":mag: *[${INSTANCE_NAME}] collector out log 접근 불가*\n• path: \`${out_log:-(empty)}\`"
    exit 1
fi

# collector 가 색상이 들어간 logger (예: pino/winston) 를 쓰는 경우 로그 라인 중간에
# ANSI escape 시퀀스 (\033[...m 등) 가 박혀서 grep/sed 정규식이 깨진다.
# CSI 시퀀스 (ESC [ ... letter) 를 일괄 제거하는 helper. POSIX 호환을 위해
# `printf '\033'` 로 ESC 바이트를 만들어 sed 패턴에 박는다.
ANSI_ESC=$(printf '\033')
strip_ansi() {
    sed "s/${ANSI_ESC}\\[[0-9;]*[a-zA-Z]//g"
}

processed_height=""
seen_height=""

# 우선 "block height X / Y" 라인 — 가장 명확한 "X 블록 처리 완료" 시그널
last_block_line=$(tail -n "$COLLECTOR_LOG_TAIL_LINES" "$out_log" 2>/dev/null \
    | strip_ansi \
    | grep -E 'block height [0-9]+ / [0-9]+' | tail -1)

if [ -n "${last_block_line:-}" ]; then
    processed_height=$(printf '%s' "$last_block_line" \
        | sed -nE 's/.*block height ([0-9]+) \/ ([0-9]+).*/\1/p')
    seen_height=$(printf '%s' "$last_block_line" \
        | sed -nE 's/.*block height ([0-9]+) \/ ([0-9]+).*/\2/p')
fi

# fallback: "wait for height X <= Y" → X-1 이 마지막 처리, Y 가 체인 최신
if [ -z "$processed_height" ]; then
    last_wait_line=$(tail -n "$COLLECTOR_LOG_TAIL_LINES" "$out_log" 2>/dev/null \
        | strip_ansi \
        | grep -E 'wait for height [0-9]+ <= [0-9]+' | tail -1)
    if [ -n "${last_wait_line:-}" ]; then
        next=$(printf '%s' "$last_wait_line" \
            | sed -nE 's/.*wait for height ([0-9]+) <= ([0-9]+).*/\1/p')
        seen_height=$(printf '%s' "$last_wait_line" \
            | sed -nE 's/.*wait for height ([0-9]+) <= ([0-9]+).*/\2/p')
        case "$next" in
            ''|*[!0-9]*) : ;;
            *) processed_height=$((next - 1)) ;;
        esac
    fi
fi

if [ -z "$processed_height" ]; then
    log_size=$(wc -c < "$out_log" 2>/dev/null || echo "?")
    log_lines=$(wc -l < "$out_log" 2>/dev/null || echo "?")
    info "collector 로그 패턴 매칭 실패: path=$out_log size=${log_size}B lines=${log_lines}"
    info "로그 마지막 5줄 (ANSI 제거 후, 진단용, Slack 미전송):"
    tail -n 5 "$out_log" 2>/dev/null | strip_ansi | sed 's/^/    | /' || true
    notify "collector-log" \
        ":mag: *[${INSTANCE_NAME}] collector 로그에서 처리 블록 패턴을 못 찾음*\n• tail ${COLLECTOR_LOG_TAIL_LINES} lines 검색 (ANSI 제거 후)\n• 기대 패턴: \`block height X / Y\` 또는 \`wait for height X <= Y\`\n• path: \`${out_log}\`\n• 로그 크기: ${log_size}B / ${log_lines} lines"
    exit 1
fi

log "log parse: processed=$processed_height seen=${seen_height:-N/A}"

# -----------------------------------------------------------------------------
# 4) XPLA public RPC 높이와 비교
# -----------------------------------------------------------------------------
PUBLIC_RPC="${XPLAD_PUBLIC_RPC:-https://dimension-rpc.xpla.dev}"
public_status=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "${PUBLIC_RPC}/status" 2>/dev/null) || public_status=""

public_height=""
if printf '%s' "$public_status" | jq -e '.result.sync_info' >/dev/null 2>&1; then
    public_height=$(printf '%s' "$public_status" | jq -r '.result.sync_info.latest_block_height')
fi

if [ -z "$public_height" ] || ! printf '%s' "$public_height" | grep -qE '^[0-9]+$'; then
    info "XPLA public RPC 응답 없음/높이 파싱 실패: ${PUBLIC_RPC}/status (collector_processed=${processed_height})"
    notify "collector-public-rpc" \
        ":satellite_antenna: *[${INSTANCE_NAME}] XPLA public RPC 응답 없음*\n• endpoint: ${PUBLIC_RPC}/status\n• collector_processed=${processed_height}, seen=${seen_height:-N/A}\n• 외부 의존성 — collector 자체는 정상으로 간주"
    # public RPC 미응답은 외부 사정이므로 OK 종료. collector 본체는 위에서 online 확인됨.
    info "OK (public RPC unavailable)"
    exit 0
fi

diff=$((public_height - processed_height))
[ "$diff" -lt 0 ] && diff=$((-diff))

log "compare: processed=$processed_height vs public=$public_height → diff=$diff (threshold=$COLLECTOR_HEIGHT_DIFF_THRESHOLD)"

# -----------------------------------------------------------------------------
# 5) 알림 판정
# -----------------------------------------------------------------------------
exit_code=0

if [ "$diff" -gt "$COLLECTOR_HEIGHT_DIFF_THRESHOLD" ]; then
    info "collector 블록 진행 지연: diff=${diff} > 임계 ${COLLECTOR_HEIGHT_DIFF_THRESHOLD} (processed=${processed_height}, public=${public_height})"
    body=":turtle: *[${INSTANCE_NAME}] collector 블록 진행 지연*"
    body="${body}\n• 처리 높이: ${processed_height}"
    body="${body}\n• 체인 헤드: ${public_height}"
    body="${body}\n• 차이: ${diff} (임계 ${COLLECTOR_HEIGHT_DIFF_THRESHOLD})"
    body="${body}\n• pm2 상태: ${status} (pid=${pid}, restarts=${restart_time})"
    if [ "$restart_tracking" -eq 1 ] && [ "$new_restarts" -gt 0 ]; then
        body="${body}\n• ※ 직전 점검 이후 재시작 ${new_restarts}회"
    fi
    notify "collector-lag" "$body"
    exit_code=1
fi

# 재시작 빈도 알림은 state_dir 가 추적 가능할 때만 의미가 있다.
# state_dir 가 없으면 prev_restart=0 으로 첫 실행에서 누적 횟수가 통째로 잡혀
# 잘못된 알림이 나갈 수 있으므로 추적 불가 시 평가 자체를 skip.
if [ "$restart_tracking" -eq 1 ] && [ "$new_restarts" -ge "$COLLECTOR_RESTART_THRESHOLD" ]; then
    info "collector 재시작 빈번: 직전 점검 이후 ${new_restarts}회 (임계 ${COLLECTOR_RESTART_THRESHOLD}, 누적 ${restart_time})"
    notify "collector-restart" \
        ":arrows_counterclockwise: *[${INSTANCE_NAME}] collector 재시작 빈번*\n• 직전 점검 이후 ${new_restarts}회 재시작 (누적 ${restart_time}회)\n• 현재 status=${status}, pid=${pid}"
    # 재시작 빈도 알림은 정보성 — exit_code 변경하지 않음
fi

if [ "$exit_code" -eq 0 ]; then
    info "OK"
fi
exit "$exit_code"
