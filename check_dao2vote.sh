#!/usr/bin/env sh
# =============================================================================
# check_dao2vote.sh
# XPLA 거버넌스 프로포절의 투표 마감을 감시하여, 지정 주소가 아직 투표하지
# 않았을 때 Slack 경고를 보낸다.
#
# 동작:
#   1) LCD `/cosmos/gov/v1beta1/proposals?proposal_status=2` 로
#      VOTING_PERIOD 프로포절을 최신순으로 조회 (페이지네이션)
#   2) voting_end_time 이 남은 프로포절만 대상
#   3) 남은 시간이 임계(기본: 24h / 6h / 2h / 1h) 이하이고
#      DAO2VOTE_VOTER_ADDRESS 가 아직 투표하지 않았으면 Slack 경고
#   4) 알림 key 는 프로포절×임계 단위 (`dao2vote-<id>-<Nh>`) 로 분리되어
#      같은 창에 대해 중복 발송을 억제한다 (쿨다운 ≈ 투표 기간 이상)
#
# 사용법:
#   ./check_dao2vote.sh
#   ./check_dao2vote.sh --verbose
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

# ---------- 설정 ----------
# LCD (거버넌스 REST). RPC 로는 gov 쿼리가 불편하므로 LCD 를 사용한다.
DAO2VOTE_LCD="${DAO2VOTE_LCD:-https://dimension-lcd.xpla.dev}"
# 투표 여부를 확인할 주소 (필수). 공백으로 여러 주소 지정 가능.
DAO2VOTE_VOTER_ADDRESS="${DAO2VOTE_VOTER_ADDRESS:-}"
# 경고 임계 (초). 공백 구분. 기본: 1일 / 6시간 / 2시간 / 1시간
DAO2VOTE_THRESHOLDS_SEC="${DAO2VOTE_THRESHOLDS_SEC:-86400 21600 7200 3600}"
# 한 번에 가져올 프로포절 수 / 최대 페이지 수
DAO2VOTE_PAGE_LIMIT="${DAO2VOTE_PAGE_LIMIT:-20}"
DAO2VOTE_MAX_PAGES="${DAO2VOTE_MAX_PAGES:-5}"
# 프로포절×임계 알림 쿨다운 (초). 투표 기간(~7일) 보다 길면 창당 1회만 발송.
DAO2VOTE_ALERT_COOLDOWN="${DAO2VOTE_ALERT_COOLDOWN:-604800}"
# 탐색기 URL 템플릿 (%s = proposal_id). 빈 문자열이면 링크 생략.
DAO2VOTE_EXPLORER_URL="${DAO2VOTE_EXPLORER_URL:-https://explorer.xpla.io/mainnet/gov/%s}"

if [ -z "$DAO2VOTE_VOTER_ADDRESS" ]; then
    info "[ERROR] DAO2VOTE_VOTER_ADDRESS 미설정 — config.env 에 투표 확인할 주소를 넣어 주세요"
    exit 1
fi

# LCD base URL 끝의 slash 제거
DAO2VOTE_LCD=$(printf '%s' "$DAO2VOTE_LCD" | sed 's|/*$||')

# -----------------------------------------------------------------------------
# Slack / notify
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
    cooldown="${DAO2VOTE_ALERT_COOLDOWN:-${ALERT_COOLDOWN:-1800}}"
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

# ISO8601 → unix epoch (GNU date / BusyBox date 대응)
iso_to_epoch() {
    iso="$1"
    # 나노초 잘라서 초 단위로 (일부 date 가 나노초를 거부)
    iso_trim=$(printf '%s' "$iso" | sed -E 's/\.[0-9]+Z$/Z/')
    date -d "$iso_trim" +%s 2>/dev/null || date -D '%Y-%m-%dT%H:%M:%SZ' -d "$iso_trim" +%s 2>/dev/null || echo ""
}

# 초 → 사람이 읽기 쉬운 문자열
fmt_remaining() {
    sec="$1"
    if [ "$sec" -lt 0 ]; then
        printf '만료됨'
        return
    fi
    d=$((sec / 86400))
    h=$(((sec % 86400) / 3600))
    m=$(((sec % 3600) / 60))
    if [ "$d" -gt 0 ]; then
        printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then
        printf '%dh %dm' "$h" "$m"
    else
        printf '%dm' "$m"
    fi
}

# 임계 초 → 짧은 라벨 (알림 key / 본문용)
threshold_label() {
    sec="$1"
    case "$sec" in
        86400) printf '24h' ;;
        21600) printf '6h'  ;;
        7200)  printf '2h'  ;;
        3600)  printf '1h'  ;;
        *)
            if [ $((sec % 86400)) -eq 0 ] && [ "$sec" -ge 86400 ]; then
                printf '%dd' $((sec / 86400))
            elif [ $((sec % 3600)) -eq 0 ]; then
                printf '%dh' $((sec / 3600))
            else
                printf '%ds' "$sec"
            fi
            ;;
    esac
}

# 프로포절 제목 추출 (TextProposal.title 우선, 없으면 @type 마지막 토큰)
proposal_title() {
    prop_json="$1"
    title=$(printf '%s' "$prop_json" | jq -r '
        .content.title
        // .title
        // (.content["@type"] // .messages[0]["@type"] // "untitled")
        | tostring
        | if startswith("/") then (split(".") | last) else . end
    ' 2>/dev/null)
    # Slack 한 줄용으로 길이/개행 정리
    printf '%s' "$title" | tr '\n\r' '  ' | tr -s ' ' | cut -c1-120
}

# 주소가 해당 프로포절에 투표했는지 (0=투표함, 1=미투표/조회실패)
# stdout: vote option 문자열 (투표한 경우) 또는 "none"
has_voted() {
    pid="$1"
    voter="$2"
    url="${DAO2VOTE_LCD}/cosmos/gov/v1beta1/proposals/${pid}/votes/${voter}"
    resp=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "$url" 2>/dev/null) || resp=""

    if printf '%s' "$resp" | jq -e '.vote.option // .vote.options' >/dev/null 2>&1; then
        opt=$(printf '%s' "$resp" | jq -r '
            .vote.option
            // ([.vote.options[]? | .option] | join(","))
            // "VOTED"
        ' 2>/dev/null)
        printf '%s\n' "$opt"
        return 0
    fi

    # 미투표: LCD 가 code/message 또는 빈 vote 반환
    printf 'none\n'
    return 1
}

# -----------------------------------------------------------------------------
# 1) VOTING_PERIOD 프로포절 수집 (최신 → 과거, 페이지네이션)
# -----------------------------------------------------------------------------
PROPOSALS_FILE=$(mktemp 2>/dev/null || printf '/tmp/dao2vote.%s.props' "$$")
trap 'rm -f "$PROPOSALS_FILE" 2>/dev/null' EXIT INT TERM
: > "$PROPOSALS_FILE"

page=0
next_key=""
fetched=0

while [ "$page" -lt "$DAO2VOTE_MAX_PAGES" ]; do
    page=$((page + 1))
    if [ -n "$next_key" ]; then
        # next_key 는 base64 — URL encode 필요 (/, + 등)
        encoded_key=$(printf '%s' "$next_key" | jq -sRr @uri)
        url="${DAO2VOTE_LCD}/cosmos/gov/v1beta1/proposals?proposal_status=2&pagination.limit=${DAO2VOTE_PAGE_LIMIT}&pagination.reverse=true&pagination.key=${encoded_key}"
    else
        url="${DAO2VOTE_LCD}/cosmos/gov/v1beta1/proposals?proposal_status=2&pagination.limit=${DAO2VOTE_PAGE_LIMIT}&pagination.reverse=true"
    fi

    log "fetch page=$page url=$url"
    resp=$(curl -sS --max-time "${CURL_TIMEOUT:-5}" "$url" 2>/dev/null) || resp=""

    if [ -z "$resp" ] || ! printf '%s' "$resp" | jq -e '.proposals' >/dev/null 2>&1; then
        info "LCD 프로포절 조회 실패 (page=$page, lcd=$DAO2VOTE_LCD)"
        notify "dao2vote-lcd" \
            ":satellite_antenna: *[${INSTANCE_NAME}] dao2vote LCD 조회 실패*\n• endpoint: \`${DAO2VOTE_LCD}/cosmos/gov/v1beta1/proposals\`\n• page: ${page}"
        exit 1
    fi

    count=$(printf '%s' "$resp" | jq '.proposals | length')
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    log "page=$page proposals=$count"

    if [ "$count" -eq 0 ]; then
        break
    fi

    # 각 프로포절을 NDJSON 한 줄로 저장 (후속 루프에서 안전하게 처리)
    printf '%s' "$resp" | jq -c '.proposals[]' >> "$PROPOSALS_FILE"
    fetched=$((fetched + count))

    next_key=$(printf '%s' "$resp" | jq -r '.pagination.next_key // empty')
    [ -z "$next_key" ] || [ "$next_key" = "null" ] && break
done

log "fetched total=$fetched voting proposals"

if [ ! -s "$PROPOSALS_FILE" ]; then
    info "OK (투표 중인 프로포절 없음)"
    exit 0
fi

# -----------------------------------------------------------------------------
# 2) 프로포절별: 남은 시간 → 임계 도달 + 미투표 → 알림
# -----------------------------------------------------------------------------
now=$(date +%s)
exit_code=0
alerted=0
checked=0

while IFS= read -r prop || [ -n "$prop" ]; do
    [ -z "$prop" ] && continue

    pid=$(printf '%s' "$prop" | jq -r '.proposal_id // empty')
    end_iso=$(printf '%s' "$prop" | jq -r '.voting_end_time // empty')
    status=$(printf '%s' "$prop" | jq -r '.status // empty')

    [ -z "$pid" ] || [ -z "$end_iso" ] && continue
    [ "$status" = "PROPOSAL_STATUS_VOTING_PERIOD" ] || continue

    end_epoch=$(iso_to_epoch "$end_iso")
    if [ -z "$end_epoch" ]; then
        info "voting_end_time 파싱 실패: pid=$pid iso=$end_iso"
        continue
    fi

    remaining=$((end_epoch - now))
    title=$(proposal_title "$prop")
    checked=$((checked + 1))
    log "proposal #$pid remaining=$(fmt_remaining "$remaining") ($remaining s) title='$title'"

    # 이미 종료된 프로포절은 skip (상태 동기화 지연 대비)
    if [ "$remaining" -le 0 ]; then
        log "proposal #$pid already ended — skip"
        continue
    fi

    # 임계에 아직 하나도 안 걸리면 투표 조회 자체를 skip (LCD 부담 감소)
    hit_any=0
    for th in $DAO2VOTE_THRESHOLDS_SEC; do
        case "$th" in ''|*[!0-9]*) continue ;; esac
        if [ "$remaining" -le "$th" ]; then
            hit_any=1
            break
        fi
    done
    if [ "$hit_any" -eq 0 ]; then
        log "proposal #$pid 아직 임계 이전 — vote 조회 skip"
        continue
    fi

    # 주소별 투표 여부 (여러 주소면 하나라도 미투표면 경고)
    missing_voters=""
    for voter in $DAO2VOTE_VOTER_ADDRESS; do
        vote_opt=$(has_voted "$pid" "$voter") && voted=1 || voted=0
        if [ "$voted" -eq 1 ]; then
            log "proposal #$pid voter=$voter → voted ($vote_opt)"
        else
            log "proposal #$pid voter=$voter → NOT voted"
            missing_voters="${missing_voters:+$missing_voters }$voter"
        fi
    done

    if [ -z "$missing_voters" ]; then
        log "proposal #$pid 모든 주소 투표 완료"
        continue
    fi

    # 남은 시간 ≤ 임계인 창마다 알림 (이미 보낸 창은 cooldown 으로 억제)
    for th in $DAO2VOTE_THRESHOLDS_SEC; do
        case "$th" in ''|*[!0-9]*) continue ;; esac
        [ "$remaining" -le "$th" ] || continue

        label=$(threshold_label "$th")
        key="dao2vote-${pid}-${label}"

        info "미투표 경고: proposal #$pid 마감 ${label} 이내 (남은 $(fmt_remaining "$remaining")), voters=[$missing_voters]"

        body=":warning: *[${INSTANCE_NAME}] DAO 투표 마감 임박 — 미투표*"
        body="${body}\n• proposal: \`#${pid}\` — ${title}"
        body="${body}\n• voting_end: \`${end_iso}\`"
        body="${body}\n• 남은 시간: $(fmt_remaining "$remaining") (임계 ${label})"
        body="${body}\n• 미투표 주소:"
        for v in $missing_voters; do
            body="${body}\n  • \`${v}\`"
        done
        if [ -n "$DAO2VOTE_EXPLORER_URL" ]; then
            # shellcheck disable=SC2059
            explorer=$(printf "$DAO2VOTE_EXPLORER_URL" "$pid")
            body="${body}\n• explorer: ${explorer}"
        fi

        notify "$key" "$body"
        alerted=$((alerted + 1))
        exit_code=1
    done
done < "$PROPOSALS_FILE"

if [ "$alerted" -eq 0 ]; then
    info "OK (checked=$checked voting proposals, no pending-vote alerts)"
else
    info "done (checked=$checked, alerts triggered/suppressed=$alerted)"
fi
exit "$exit_code"
