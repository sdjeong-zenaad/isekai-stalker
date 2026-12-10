#!/usr/bin/env sh
# =============================================================================
# check_api.sh
# pm2 cluster 로 동작하는 api 프로세스 (주로 xpla-mainnet-api 인스턴스) 점검.
#   1) pm2 jlist 로 api instance 상태 — cluster 모드면 동일 name 으로 N개 entry
#      → instance 수, 모두 online 여부, 재시작 합계
#   2) 직전 점검 대비 재시작 빈도 증가 감지 (모든 instance 재시작 합계 기준)
#   3) HTTP probe: API_HEALTH_URL → 응답 코드 200 + 본문이 API_HEALTH_EXPECTED 와 일치
#
# 알림 키:
#   api-pm2     : pm2 daemon 또는 api 프로세스 이상
#                 (jlist 실패 / 미등록 / 일부 instance ≠ online)
#   api-health  : HTTP 응답 코드 ≠ 200 또는 본문이 API_HEALTH_EXPECTED 와 불일치
#   api-restart : 직전 점검 이후 재시작 N회 이상 (모든 instance 합계, 정보성)
#
# 사용법:
#   ./check_api.sh
#   ./check_api.sh --verbose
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
API_PM2_NAME="${API_PM2_NAME:-api}"
API_HEALTH_URL="${API_HEALTH_URL:-http://localhost:3070/hello}"
API_HEALTH_EXPECTED="${API_HEALTH_EXPECTED:-OK}"
API_RESTART_THRESHOLD="${API_RESTART_THRESHOLD:-3}"
API_PM2_TIMEOUT="${API_PM2_TIMEOUT:-10}"
API_CURL_TIMEOUT="${API_CURL_TIMEOUT:-${CURL_TIMEOUT:-5}}"

# -----------------------------------------------------------------------------
# pm2 바이너리 위치 자동 해석 (check_collector.sh 와 동일 로직).
# install.sh 가 systemd 서비스 PATH 를 보강하기 전 / PM2_BIN 미설정 상태에서도
# 단독 실행 가능하도록 다음 순서로 절대경로를 찾는다:
#   1) PM2_BIN 가 절대/상대경로로 명시되어 실행 가능
#   2) 현재 PATH 검색 (`command -v`)
#   3) ~/.nvm/alias/default 또는 ~/.nvm/versions/node/<latest>/bin/pm2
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
# 1) pm2 daemon 통신 → api entry 추출 (cluster: 동일 name 으로 N개)
# -----------------------------------------------------------------------------
if [ ! -x "$PM2_BIN" ] && ! command -v "$PM2_BIN" >/dev/null 2>&1; then
    info "pm2 바이너리 미발견 (PM2_BIN=$PM2_BIN). PATH / NVM / 표준 위치 모두 실패."
    notify "api-pm2" \
        ":boom: *[${INSTANCE_NAME}] pm2 바이너리 미발견*\n• PM2_BIN=${PM2_BIN}\n• PATH=${PATH}\n• ~/.nvm/versions/node 및 표준 위치 스캔도 실패"
    exit 1
fi

PM2_STDERR=$(mktemp 2>/dev/null || printf '/tmp/check_api.%s.err' "$$")
HEALTH_BODY=$(mktemp 2>/dev/null || printf '/tmp/check_api.%s.body' "$$")
trap 'rm -f "$PM2_STDERR" "$HEALTH_BODY" 2>/dev/null' EXIT INT TERM

if command -v timeout >/dev/null 2>&1; then
    jlist=$(timeout "$API_PM2_TIMEOUT" "$PM2_BIN" jlist 2>"$PM2_STDERR") || jlist=""
else
    jlist=$("$PM2_BIN" jlist 2>"$PM2_STDERR") || jlist=""
fi

# pm2 출력에는 PS1 등의 escape 가 잔뜩 들어있어 `echo "$jlist"` 로 흘리면 dash 의 echo 가
# backslash 를 해석해 JSON 이 깨진다. 반드시 `printf '%s'` 로 흘린다.
if [ -z "$jlist" ] || ! printf '%s' "$jlist" | jq -e 'type == "array"' >/dev/null 2>&1; then
    err_msg=$(awk 'NF { last=$0 } END { print last }' "$PM2_STDERR" 2>/dev/null || true)
    [ -z "$err_msg" ] && err_msg="(stderr 비어있음)"
    info "pm2 jlist 실패 (PM2_BIN=$PM2_BIN). stderr: $err_msg"
    notify "api-pm2" \
        ":fire: *[${INSTANCE_NAME}] pm2 jlist 실패*\n• pm2 daemon 미동작 가능성\n• PM2_BIN=\`$PM2_BIN\`\n• stderr: \`$err_msg\`\n• 확인: \`$PM2_BIN ls\`"
    exit 1
fi

entries=$(printf '%s' "$jlist" | jq --arg name "$API_PM2_NAME" '[.[] | select(.name == $name)]')
count=$(printf '%s' "$entries" | jq 'length')
case "$count" in ''|*[!0-9]*) count=0 ;; esac

if [ "$count" -eq 0 ]; then
    registered=$(printf '%s' "$jlist" | jq -r '[.[].name] | join(", ")')
    info "api(name=$API_PM2_NAME) 가 pm2 jlist 에 없음 (등록된: ${registered:-(none)})"
    notify "api-pm2" \
        ":fire: *[${INSTANCE_NAME}] api 프로세스 미등록*\n• pm2 name=\`${API_PM2_NAME}\` 가 jlist 에 없음\n• 등록된 프로세스: ${registered}"
    exit 1
fi

online_count=$(printf '%s' "$entries" \
    | jq '[.[] | select(.pm2_env.status == "online")] | length')
total_restarts=$(printf '%s' "$entries" \
    | jq '[.[].pm2_env.restart_time // 0] | add // 0')
case "$online_count"   in ''|*[!0-9]*) online_count=0 ;; esac
case "$total_restarts" in ''|*[!0-9]*) total_restarts=0 ;; esac

# instance 별 요약 (디버그/알림 본문용) — jq join 으로 한 줄 합성
instance_summary=$(printf '%s' "$entries" \
    | jq -r '[.[] | "id=\(.pm_id) status=\(.pm2_env.status) pid=\(.pid // 0) restarts=\(.pm2_env.restart_time // 0)"] | join(" / ")')

if [ "$online_count" -ne "$count" ]; then
    info "api pm2 일부 instance 상태 이상: online=$online_count/$count [$instance_summary]"
    notify "api-pm2" \
        ":fire: *[${INSTANCE_NAME}] api pm2 instance 상태 이상*\n• online: ${online_count} / ${count}\n• 상세: ${instance_summary}\n• 총 누적 재시작: ${total_restarts}"
    exit 1
fi

log "pm2: instances=$count all online, total_restarts=$total_restarts [$instance_summary]"

# -----------------------------------------------------------------------------
# 2) 재시작 추적 (모든 instance 재시작 합계 기준, 직전 점검 대비 증가량)
# -----------------------------------------------------------------------------
# state_dir 사용 불가 시 추적을 skip 하여 첫 실행에서 누적 재시작이 통째로 새 재시작
# 으로 잘못 보고되는 일을 막는다. (check_collector.sh 와 동일 정책)
state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
restart_state="$state_dir/api_restart.txt"
restart_tracking=0
new_restarts=0
prev_restart=0

if [ -d "$state_dir" ] && [ -w "$state_dir" ]; then
    restart_tracking=1
    if [ -r "$restart_state" ]; then
        prev_restart=$(cat "$restart_state" 2>/dev/null || echo 0)
        case "$prev_restart" in ''|*[!0-9]*) prev_restart=0 ;; esac
        new_restarts=$((total_restarts - prev_restart))
        # pm2 reset 등으로 카운터가 줄어든 경우는 0 으로 정규화
        [ "$new_restarts" -lt 0 ] && new_restarts=0
    fi
    printf '%s\n' "$total_restarts" > "$restart_state" 2>/dev/null || true
else
    log "state_dir($state_dir) 사용 불가 → restart 추적 skip (new_restarts 평가 안 함)"
fi

# -----------------------------------------------------------------------------
# 3) HTTP probe
# -----------------------------------------------------------------------------
http_code=$(curl -sS -o "$HEALTH_BODY" -w '%{http_code}' \
    --max-time "$API_CURL_TIMEOUT" \
    "$API_HEALTH_URL" 2>/dev/null || echo "000")

# 본문에서 trailing newline/CR 제거 — `curl -o` 는 응답을 그대로 저장하므로
# 서버가 `OK\n` 으로 응답하면 strict 비교에서 mismatch 가 된다.
http_body=$(tr -d '\n\r' < "$HEALTH_BODY" 2>/dev/null || echo "")
log "http: code=$http_code body='$http_body' (expected '$API_HEALTH_EXPECTED')"

# -----------------------------------------------------------------------------
# 4) 알림 판정
# -----------------------------------------------------------------------------
exit_code=0

if [ "$http_code" != "200" ]; then
    info "api HTTP probe 실패: code=$http_code endpoint=$API_HEALTH_URL"
    body=":rotating_light: *[${INSTANCE_NAME}] api HTTP probe 실패*"
    body="${body}\n• endpoint: \`${API_HEALTH_URL}\`"
    body="${body}\n• HTTP status: \`${http_code}\`"
    body="${body}\n• pm2 instance: ${online_count}/${count} online (누적 restart ${total_restarts})"
    [ -n "$http_body" ] && \
        body="${body}\n• body (첫 200자): \`$(printf '%s' "$http_body" | cut -c1-200)\`"
    notify "api-health" "$body"
    exit_code=1
elif [ "$http_body" != "$API_HEALTH_EXPECTED" ]; then
    info "api HTTP 본문 불일치: got='$(printf '%s' "$http_body" | cut -c1-80)' expected='$API_HEALTH_EXPECTED'"
    body=":warning: *[${INSTANCE_NAME}] api HTTP 본문 불일치*"
    body="${body}\n• endpoint: \`${API_HEALTH_URL}\`"
    body="${body}\n• HTTP status: 200 (정상)"
    body="${body}\n• 받은 본문 (첫 200자): \`$(printf '%s' "$http_body" | cut -c1-200)\`"
    body="${body}\n• 기대 본문: \`${API_HEALTH_EXPECTED}\`"
    notify "api-health" "$body"
    exit_code=1
fi

# 재시작 빈도 알림은 state_dir 가 추적 가능할 때만 의미가 있다.
# state_dir 가 없으면 prev_restart=0 으로 첫 실행에서 누적 횟수가 통째로 잡혀
# 잘못된 알림이 나갈 수 있으므로 추적 불가 시 평가 자체를 skip.
if [ "$restart_tracking" -eq 1 ] && [ "$new_restarts" -ge "$API_RESTART_THRESHOLD" ]; then
    info "api 재시작 빈번: 직전 점검 이후 ${new_restarts}회 (임계 ${API_RESTART_THRESHOLD}, instance ${count}개 합계 누적 ${total_restarts})"
    notify "api-restart" \
        ":arrows_counterclockwise: *[${INSTANCE_NAME}] api 재시작 빈번*\n• 직전 점검 이후 ${new_restarts}회 재시작 (instance ${count}개 합계, 누적 ${total_restarts}회)\n• 현재 ${online_count}/${count} online"
    # 재시작 빈도 알림은 정보성 — exit_code 변경하지 않음
fi

if [ "$exit_code" -eq 0 ]; then
    info "OK"
fi
exit "$exit_code"
