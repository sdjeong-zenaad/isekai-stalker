#!/usr/bin/env sh
# =============================================================================
# check_hermes.sh
# hermes IBC relayer 가 운영 중인 채널들의 pending packet 을 쿼리하여
# 미처리 패킷이 남아 있으면 Slack 으로 알린다.
#   - (선택) hermes systemd 서비스 active 여부
#   - 채널별 `query packet pending` + `pending-sends` / `pending-acks` (양끝, 선택 peer) 결과 누적
#   - 동일 pending seq 가 연속 2회(직전 주기와 교집합) 확인될 때만 clear / Slack 후처리
#   - 1차 관측은 로그만 남기고 STATE_DIR 에 seq 저장
#   - 실패 시 journal 에 stderr/stdout(또는 systemctl status) 전체 기록
#   - clear/query 실패 Slack 에는 ERROR/WARN 관련 줄만 (길이 상한)
#   - clear 성공(exit 0) 시 재조회 없이 Slack pending 알림 생략 (공개 RPC 호출 절감)
#   - 쿼리 자체 실패와 packet pending 을 구분하여 알림 키를 분리
#
# 사용법:
#   ./check_hermes.sh
#   ./check_hermes.sh --verbose
# =============================================================================

unset LD_PRELOAD
set -u

LC_ALL=C
LANG=C
export LC_ALL LANG

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config-path.sh" || exit 1
ENV_FILE=$(config_path config.env)
IBC_ENV_FILE="${IBC_ENV_FILE:-$(config_path ibc.env)}"

if [ ! -r "$ENV_FILE" ]; then
    printf '[ERROR] env 파일을 찾을 수 없습니다: %s\n' "$ENV_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENV_FILE"
printf '설정 로드: config.env=%s\n' "$ENV_FILE"

if [ ! -r "$IBC_ENV_FILE" ]; then
    printf '[ERROR] hermes 전용 env 파일을 찾을 수 없습니다: %s\n' "$IBC_ENV_FILE" >&2
    printf '         hermes 인스턴스에는 ibc.env 가 필수입니다 (install.sh hermes 가 자동 배치).\n' >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$IBC_ENV_FILE"
printf '설정 로드: ibc.env=%s\n' "$IBC_ENV_FILE"

VERBOSE=0
[ "${1:-}" = "--verbose" ] && VERBOSE=1

log() {
    [ "$VERBOSE" -eq 1 ] && printf '%s %s\n' "$(date '+%F %T')" "$*"
}

info() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

warn() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >&2
}

# seq 파일 병합 (동일 경로면 skip — POSIX sh 에서 하위 함수가 out_file 을 덮어쓸 수 있음)
append_seq_file() {
    _src=$1
    _dst=$2
    [ "$_src" = "$_dst" ] && return 0
    [ -s "$_src" ] && cat "$_src" >> "$_dst"
}

# mktemp — 실패 시에도 고유한 XXXXXX 템플릿 사용
hermes_mktemp() {
    _prefix=$1
    mktemp "${TMPDIR:-/tmp}/${_prefix}.XXXXXX" 2>/dev/null \
        || mktemp -t "${_prefix}_XXXXXX" 2>/dev/null \
        || mktemp "/tmp/${_prefix}.XXXXXX"
}

# sort -u 를 동일 파일 in-place 로 적용 (sort -o FILE FILE 는 일부 환경에서 실패)
sort_seq_file_inplace() {
    _target=$1
    _sorted=$(hermes_mktemp hermes_sort)
    if sort -u "$_target" > "$_sorted" 2>/dev/null; then
        mv "$_sorted" "$_target"
    else
        rm -f "$_sorted"
    fi
}

for bin in jq awk; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf '[ERROR] 필수 명령이 없습니다: %s\n' "$bin" >&2
        exit 1
    }
done

HERMES="${HERMES_BINARY:-hermes}"
HERMES_CONFIG_DEFAULT="${HERMES_CONFIG_DEFAULT:-$HOME/.hermes/config.toml}"
HERMES_CONFIG_OTHERS="${HERMES_CONFIG_OTHERS:-$HOME/.hermes/config.others.toml}"
HERMES_PENDING_THRESHOLD="${HERMES_PENDING_THRESHOLD:-0}"
HERMES_CHANNELS="${HERMES_CHANNELS:-}"
HERMES_STATE_DIR="${STATE_DIR:-/var/lib/isekai-stalker}"
HERMES_CLEAR_TIMEOUT="${HERMES_CLEAR_TIMEOUT:-300}"

# -----------------------------------------------------------------------------
# pending seq 상태 파일 (채널 name 기준, 1차/2차 연속 관측 비교용)
# -----------------------------------------------------------------------------
hermes_pending_state_file() {
    safe=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')
    printf '%s/hermes_pending.%s.seq' "$HERMES_STATE_DIR" "$safe"
}

# -----------------------------------------------------------------------------
# Hermes JSON stdout 에서 마지막 success 라인 추출
# -----------------------------------------------------------------------------
hermes_json_success_line() {
    printf '%s\n' "$1" | awk '
        /"status":[[:space:]]*"success"/ { last=$0 }
        END { if (last != "") print last }
    '
}

# -----------------------------------------------------------------------------
# jq: 숫자 또는 {start,end} collated 항목을 pkt:/ack: canonical 라인으로 출력
# -----------------------------------------------------------------------------
hermes_jq_seq_expand='
def expand_one:
    if type == "number" then .
    elif type == "object" and (.start? != null) and (.end? != null) then range(.start; .end + 1)
    else empty end;
def pending_dir_seqs(d):
    (if (d | type) == "object" then d else {} end) as $d
    | [
        ($d.unreceived_packets? // [] | if type == "array" then . else [] end | .[] | expand_one | "pkt:\(.)"),
        ($d.unreceived_acks? // [] | if type == "array" then . else [] end | .[] | expand_one | "ack:\(.)")
      ];
'

# -----------------------------------------------------------------------------
# 텍스트 pending summary 파싱 (Hermes v1.13+ src/dst 및 구버전 forward/reverse)
# -----------------------------------------------------------------------------
parse_pending_summary_text() {
    awk '
        function emit_range(s, kind,    parts, i, from, to) {
            if (s ~ /^[0-9]+\.\.=[0-9]+$/) {
                split(s, parts, "..=")
                from = parts[1] + 0
                to = parts[2] + 0
                for (i = from; i <= to; i++) {
                    print kind ":" i
                }
            } else if (s ~ /^[0-9]+$/) {
                print kind ":" s
            }
        }
        BEGIN { section = 0; kind = ""; capture = 0 }
        /Packets pending on source chain/ { section = 1; next }
        /Packets pending on destination chain/ { section = 1; next }
        /forward:/ || /^[[:space:]]*src:/ { section = 1; next }
        /reverse:/ || /^[[:space:]]*dst:/ { section = 1; next }
        section && /unreceived_packets:/ {
            kind = "pkt"
            if (/unreceived_packets:[[:space:]]*\[\]/) { next }
            if (/unreceived_packets:[[:space:]]*\[/) { capture = 1; next }
            next
        }
        section && /unreceived_acks:/ {
            kind = "ack"
            if (/unreceived_acks:[[:space:]]*\[\]/) { next }
            if (/unreceived_acks:[[:space:]]*\[/) { capture = 1; next }
            next
        }
        capture && /^[[:space:]]*\]/ { capture = 0; kind = ""; next }
        capture && kind != "" {
            for (i = 1; i <= NF; i++) {
                gsub(/,/, "", $i)
                emit_range($i, kind)
            }
            next
        }
        section && kind != "" && /^[[:space:]]+[0-9]/ {
            line = $0
            gsub(/^[[:space:]]+/, "", line)
            gsub(/,/, "", line)
            emit_range(line, kind)
        }
    '
}

# -----------------------------------------------------------------------------
# query packet pending-sends | pending-acks — 실패 시 1, 성공 시 out_file 에 append
#   kind: pending-sends → pkt, pending-acks → ack
# -----------------------------------------------------------------------------
query_packet_seq_list() {
    _plist_cfg=$1
    _plist_subcmd=$2
    _plist_kind=$3
    _plist_chain=$4
    _plist_port=$5
    _plist_chan=$6
    _plist_out=$7

    : > "$STDERR_FILE"
    [ -n "${STDOUT_CAPTURE:-}" ] && : > "$STDOUT_CAPTURE"

    rc=0
    out=$("$HERMES" --json --config "$_plist_cfg" query packet "$_plist_subcmd" \
            --chain "$_plist_chain" --port "$_plist_port" --channel "$_plist_chan" 2>>"$STDERR_FILE") || rc=$?
    [ -n "${STDOUT_CAPTURE:-}" ] && [ -n "$out" ] && printf '%s\n' "$out" > "$STDOUT_CAPTURE"

    if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
        return 1
    fi

    result_line=$(hermes_json_success_line "$out")
    [ -z "$result_line" ] && return 1

    if printf '%s' "$result_line" | jq -r --arg kind "$_plist_kind" "
        $hermes_jq_seq_expand
        (.result // [] | if type == \"array\" then . else [] end | .[] | expand_one)
        | \"\(\$kind):\\(.)\"
    " 2>/dev/null >> "$_plist_out"; then
        return 0
    fi

    rc=0
    out_text=$("$HERMES" --config "$_plist_cfg" query packet "$_plist_subcmd" \
            --chain "$_plist_chain" --port "$_plist_port" --channel "$_plist_chan" 2>>"$STDERR_FILE") || rc=$?
    [ -n "${STDOUT_CAPTURE:-}" ] && [ -n "$out_text" ] && printf '%s\n' "$out_text" > "$STDOUT_CAPTURE"
    [ "$rc" -ne 0 ] || [ -z "$out_text" ] && return 1

    printf '%s\n' "$out_text" | awk -v kind="$_plist_kind" '
        function emit_range(s,    parts, i, from, to) {
            gsub(/,/, "", s)
            if (s ~ /^[0-9]+\.\.=[0-9]+$/) {
                split(s, parts, "..=")
                from = parts[1] + 0
                to = parts[2] + 0
                for (i = from; i <= to; i++) {
                    print kind ":" i
                }
            } else if (s ~ /^[0-9]+$/) {
                print kind ":" s
            }
        }
        /SUCCESS/ { capture = 1; next }
        capture {
            for (i = 1; i <= NF; i++) {
                emit_range($i)
            }
        }
    ' >> "$_plist_out"
    return 0
}

# -----------------------------------------------------------------------------
# query packet pending summary — 실패 시 exit 1
# -----------------------------------------------------------------------------
query_pending_summary() {
    _psum_cfg=$1
    _psum_chain=$2
    _psum_port=$3
    _psum_chan=$4
    _psum_out=$5

    : > "$_psum_out"
    [ -n "${STDOUT_CAPTURE:-}" ] && : > "$STDOUT_CAPTURE"

    rc=0
    out=$("$HERMES" --json --config "$_psum_cfg" query packet pending \
            --chain "$_psum_chain" --port "$_psum_port" --channel "$_psum_chan" 2>"$STDERR_FILE") || rc=$?
    [ -n "${STDOUT_CAPTURE:-}" ] && [ -n "$out" ] && printf '%s\n' "$out" > "$STDOUT_CAPTURE"

    parsed=0
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
        result_line=$(hermes_json_success_line "$out")
        if [ -n "$result_line" ]; then
            if printf '%s' "$result_line" | jq -r "
                $hermes_jq_seq_expand
                (.result // {}) as \$r
                | (\$r.src // \$r.forward // {}) as \$src
                | (\$r.dst // \$r.reverse // {}) as \$dst
                | (pending_dir_seqs(\$src) + pending_dir_seqs(\$dst)) | unique | .[]
            " 2>/dev/null > "$_psum_out"; then
                parsed=1
            fi
        fi
    fi

    if [ "$parsed" -eq 1 ] && [ ! -s "$_psum_out" ]; then
        if printf '%s' "$result_line" | grep -qE '"unreceived_packets":\[[^]]|"unreceived_acks":\[[^]]'; then
            parsed=0
        fi
    fi

    if [ "$parsed" -eq 0 ]; then
        rc=0
        out_text=$("$HERMES" --config "$_psum_cfg" query packet pending \
                --chain "$_psum_chain" --port "$_psum_port" --channel "$_psum_chan" 2>"$STDERR_FILE") || rc=$?
        [ -n "${STDOUT_CAPTURE:-}" ] && [ -n "$out_text" ] && printf '%s\n' "$out_text" > "$STDOUT_CAPTURE"
        if [ "$rc" -ne 0 ] || [ -z "$out_text" ]; then
            return 1
        fi
        parse_pending_summary_text < "$out_text" | sort -u > "$_psum_out"
    else
        sort_seq_file_inplace "$_psum_out"
    fi

    return 0
}

# -----------------------------------------------------------------------------
# pending 조회 통합 — summary + pending-sends/acks (primary 및 선택 peer)
#   seq 형식: pkt:42 / ack:17 (쿼리 종류 무관 canonical)
#   stdout: 개수, 실패 시 exit 1 (summary 실패만 치명적)
# -----------------------------------------------------------------------------
query_pending_seqs() {
    _qps_cfg=$1
    _qps_chain=$2
    _qps_port=$3
    _qps_chan=$4
    _qps_out=$5
    _qps_peer_chain=${6:-}
    _qps_peer_port=${7:-}
    _qps_peer_chan=${8:-}

    summary_file=$(hermes_mktemp hermes_summary)
    aux_file=$(hermes_mktemp hermes_aux)

    if ! query_pending_summary "$_qps_cfg" "$_qps_chain" "$_qps_port" "$_qps_chan" "$summary_file"; then
        rm -f "$summary_file" "$aux_file"
        return 1
    fi

    : > "$_qps_out"
    append_seq_file "$summary_file" "$_qps_out"

    if query_packet_seq_list "$_qps_cfg" pending-sends pkt "$_qps_chain" "$_qps_port" "$_qps_chan" "$aux_file"; then
        append_seq_file "$aux_file" "$_qps_out"
    else
        warn "[WARN] pending-sends 실패 (유지: summary): $_qps_chain/$_qps_chan"
        hermes_log_stderr_full "pending-sends fail $_qps_chain/$_qps_chan"
        hermes_log_file_full "pending-sends stdout $_qps_chain/$_qps_chan" "${STDOUT_CAPTURE:-/dev/null}"
    fi
    : > "$aux_file"
    if query_packet_seq_list "$_qps_cfg" pending-acks ack "$_qps_chain" "$_qps_port" "$_qps_chan" "$aux_file"; then
        append_seq_file "$aux_file" "$_qps_out"
    else
        warn "[WARN] pending-acks 실패 (유지: summary): $_qps_chain/$_qps_chan"
        hermes_log_stderr_full "pending-acks fail $_qps_chain/$_qps_chan"
        hermes_log_file_full "pending-acks stdout $_qps_chain/$_qps_chan" "${STDOUT_CAPTURE:-/dev/null}"
    fi

    if [ -n "$_qps_peer_chain" ] && [ -n "$_qps_peer_port" ] && [ -n "$_qps_peer_chan" ]; then
        : > "$aux_file"
        if query_packet_seq_list "$_qps_cfg" pending-sends pkt "$_qps_peer_chain" "$_qps_peer_port" "$_qps_peer_chan" "$aux_file"; then
            append_seq_file "$aux_file" "$_qps_out"
        else
            warn "[WARN] pending-sends 실패 (peer): $_qps_peer_chain/$_qps_peer_chan"
            hermes_log_stderr_full "pending-sends peer fail $_qps_peer_chain/$_qps_peer_chan"
            hermes_log_file_full "pending-sends peer stdout $_qps_peer_chain/$_qps_peer_chan" "${STDOUT_CAPTURE:-/dev/null}"
        fi
        : > "$aux_file"
        if query_packet_seq_list "$_qps_cfg" pending-acks ack "$_qps_peer_chain" "$_qps_peer_port" "$_qps_peer_chan" "$aux_file"; then
            append_seq_file "$aux_file" "$_qps_out"
        else
            warn "[WARN] pending-acks 실패 (peer): $_qps_peer_chain/$_qps_peer_chan"
            hermes_log_stderr_full "pending-acks peer fail $_qps_peer_chain/$_qps_peer_chan"
            hermes_log_file_full "pending-acks peer stdout $_qps_peer_chain/$_qps_peer_chan" "${STDOUT_CAPTURE:-/dev/null}"
        fi
    fi

    sort_seq_file_inplace "$_qps_out"
    rm -f "$summary_file" "$aux_file"

    pkt_count=0
    if [ -f "$_qps_out" ]; then
        pkt_count=$(wc -l < "$_qps_out" | tr -d ' ')
    fi
    printf '%s' "$pkt_count"
    return 0
}

# Hermes stderr 에서 알림용 원인 메시지 추출 (INFO 로그만 있을 때 마지막 줄 대신 ERROR 우선)
hermes_stderr_reason() {
  _fallback=${1:-출력 없음}
  [ ! -s "$STDERR_FILE" ] && { printf '%s' "$_fallback"; return; }

  _reason=$(grep -E 'ERROR|Failed to relay|failed to|error:' "$STDERR_FILE" | tail -1)
  if [ -z "$_reason" ]; then
    _reason=$(grep -viE '"level":"INFO"|running Hermes|using default configuration' "$STDERR_FILE" | awk 'NF { last=$0 } END { print last }')
  fi
  if [ -z "$_reason" ]; then
    _reason=$(awk 'NF { last=$0 } END { print last }' "$STDERR_FILE")
  fi
  [ -z "$_reason" ] && _reason="$_fallback"
  printf '%s' "$_reason" \
    | tr '\n\r\t' '   ' | tr -s ' ' | tr -d '`' \
    | cut -c1-240
}

# 실패 시 journal 에 stderr 전체 기록 (stdout 캡처와 섞이지 않도록 >&2)
hermes_log_stderr_full() {
    _label=$1
    if [ ! -s "$STDERR_FILE" ]; then
        warn "hermes ${_label} stderr: (비어 있음)"
        return
    fi
    warn "hermes ${_label} stderr BEGIN ----"
    while IFS= read -r _line || [ -n "${_line:-}" ]; do
        warn "  ${_line}"
    done < "$STDERR_FILE"
    warn "hermes ${_label} stderr END ----"
}

# 실패 시 journal 에 텍스트/파일 전체 기록 (stdout 등)
hermes_log_text_full() {
    _label=$1
    _text=$2
    if [ -z "$_text" ]; then
        warn "hermes ${_label}: (비어 있음)"
        return
    fi
    warn "hermes ${_label} BEGIN ----"
    printf '%s\n' "$_text" | while IFS= read -r _line || [ -n "${_line:-}" ]; do
        warn "  ${_line}"
    done
    warn "hermes ${_label} END ----"
}

hermes_log_file_full() {
    _label=$1
    _file=$2
    if [ ! -s "$_file" ]; then
        warn "hermes ${_label}: (비어 있음)"
        return
    fi
    warn "hermes ${_label} BEGIN ----"
    while IFS= read -r _line || [ -n "${_line:-}" ]; do
        warn "  ${_line}"
    done < "$_file"
    warn "hermes ${_label} END ----"
}

# Slack 용: ERROR/WARN/실패 관련 줄만 모아 " | " 로 연결 (길이 상한)
# HERMES_ALERT_EXCERPT_MAXLEN (또는 구 HERMES_CLEAR_ALERT_MAXLEN) 기본 1800
hermes_stderr_alert_excerpt() {
    _fallback=${1:-출력 없음}
    _maxlen=${HERMES_ALERT_EXCERPT_MAXLEN:-${HERMES_CLEAR_ALERT_MAXLEN:-1800}}
    [ ! -s "$STDERR_FILE" ] && { printf '%s' "$_fallback"; return; }

    _excerpt=$(grep -E 'ERROR|WARN|Failed to relay|failed to|error:|insufficient|sequence mismatch|out of gas|rejected|timeout|ABCI|retries exhausted' "$STDERR_FILE" \
        | tr -d '`\r' \
        | awk '
            NF {
                gsub(/[[:space:]]+/, " ")
                sub(/^ /, "")
                sub(/ $/, "")
                if (n++) printf " | "
                printf "%s", $0
            }
        ')
    if [ -z "$_excerpt" ]; then
        _excerpt=$(hermes_stderr_reason "$_fallback")
    fi
    [ -z "$_excerpt" ] && _excerpt="$_fallback"
    printf '%s' "$_excerpt" | cut -c1-"$_maxlen"
}

# -----------------------------------------------------------------------------
# clear stderr 에 치명적 ERROR 가 남았는지 (exit 0 이라도 부분 실패 감지, 재조회 없음)
# -----------------------------------------------------------------------------
hermes_clear_stderr_has_error() {
    [ -s "$STDERR_FILE" ] && grep -qE 'ERROR|Failed to relay' "$STDERR_FILE"
}

# hermes clear packets (선택 timeout — HERMES_CLEAR_TIMEOUT 초, 0 이면 제한 없음)
run_hermes_clear_packets() {
    _clr_cfg=$1
    _clr_chain=$2
    _clr_port=$3
    _clr_chan=$4

    [ -n "${STDOUT_CAPTURE:-}" ] && : > "$STDOUT_CAPTURE"
    _clr_out="${STDOUT_CAPTURE:-/dev/null}"

    if command -v timeout >/dev/null 2>&1 && [ "$HERMES_CLEAR_TIMEOUT" -gt 0 ] 2>/dev/null; then
        timeout --kill-after=30 "$HERMES_CLEAR_TIMEOUT" \
            "$HERMES" --config "$_clr_cfg" clear packets \
            --chain "$_clr_chain" --port "$_clr_port" --channel "$_clr_chan" \
            >"$_clr_out" 2>"$STDERR_FILE"
    else
        "$HERMES" --config "$_clr_cfg" clear packets \
            --chain "$_clr_chain" --port "$_clr_port" --channel "$_clr_chan" \
            >"$_clr_out" 2>"$STDERR_FILE"
    fi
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
#   key 분리:
#     hermes-service : systemd 서비스 비활성
#     hermes-binary  : hermes 바이너리 미설치
#     hermes-query   : 채널 쿼리 실패
#     hermes-pending : pending packet 검출
#
# 쿨다운 우선순위:
#   1) HERMES_ALERT_COOLDOWN (ibc.env, hermes 전용 오버라이드)
#   2) ALERT_COOLDOWN         (config.env, 공통 기본값)
#   3) 1800 (30분)            (둘 다 미설정 시 fallback)
#   0 이면 매 점검마다 발송 (쿨다운 없음).
# -----------------------------------------------------------------------------
notify() {
    key="$1"
    body="$2"
    cooldown="${HERMES_ALERT_COOLDOWN:-${ALERT_COOLDOWN:-1800}}"
    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"

    mkdir -p "$state_dir" 2>/dev/null || true

    # state_dir 이 사용 불가하면 cooldown 비활성 (매번 발송) — 로컬 테스트 등 fallback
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
# hermes 바이너리 존재 확인
# -----------------------------------------------------------------------------
if ! command -v "$HERMES" >/dev/null 2>&1; then
    info "hermes 바이너리 미설치/미발견: HERMES_BINARY=${HERMES}"
    notify "hermes-binary" \
        ":boom: *[${INSTANCE_NAME}] hermes 바이너리 미설치*\n• HERMES_BINARY=${HERMES}"
    exit 1
fi

# -----------------------------------------------------------------------------
# 1) systemd 서비스 상태 점검 (옵션)
# -----------------------------------------------------------------------------
if [ -n "${HERMES_SERVICE:-}" ] && command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet "$HERMES_SERVICE"; then
        info "hermes systemd 서비스 비활성: ${HERMES_SERVICE}"
        if command -v systemctl >/dev/null 2>&1; then
            _svc_out=$(systemctl status "$HERMES_SERVICE" --no-pager -l 2>&1 || true)
            hermes_log_text_full "systemctl status ${HERMES_SERVICE}" "$_svc_out"
        fi
        notify "hermes-service" \
            ":fire: *[${INSTANCE_NAME}] hermes 서비스 비정상*\n• systemd: ${HERMES_SERVICE} is not active"
        exit 1
    fi
fi

# -----------------------------------------------------------------------------
# 2) 채널 목록 파싱 — name / config_id / chain / port / channel / clear
# -----------------------------------------------------------------------------
if [ -z "$HERMES_CHANNELS" ]; then
    info "[WARN] HERMES_CHANNELS 미설정 — 점검 대상 채널이 없습니다"
    info "OK"
    exit 0
fi

# subshell 에서 변수 누적이 사라지는 sh 특성 회피 → 임시 파일로 결과 집계
PENDING_FILE=$(hermes_mktemp hermes_pending)
ERROR_FILE=$(hermes_mktemp hermes_error)
STDERR_FILE=$(hermes_mktemp hermes_stderr)
STDOUT_CAPTURE=$(hermes_mktemp hermes_stdout)
CHANNEL_FILE=$(hermes_mktemp hermes_channels)
mkdir -p "$HERMES_STATE_DIR" 2>/dev/null || true
state_dir_writable=0
[ -d "$HERMES_STATE_DIR" ] && [ -w "$HERMES_STATE_DIR" ] && state_dir_writable=1
[ "$state_dir_writable" -eq 0 ] && \
    info "[WARN] STATE_DIR 쓰기 불가 ($HERMES_STATE_DIR) — pending 연속 확인 비활성, 후처리 생략"

cleanup_stalker_temp() {
    rm -f "$PENDING_FILE" "$ERROR_FILE" "$STDERR_FILE" "$STDOUT_CAPTURE" "$CHANNEL_FILE"
}
on_signal_exit() {
    cleanup_stalker_temp
    exit 143
}
trap cleanup_stalker_temp EXIT
trap on_signal_exit INT TERM

printf '%s\n' "$HERMES_CHANNELS" > "$CHANNEL_FILE"

while IFS= read -r raw_line || [ -n "${raw_line:-}" ]; do
    line=$(printf '%s' "$raw_line" | awk '{$1=$1; print}')
    [ -z "$line" ] && continue
    case "$line" in
        '#'*) continue ;;
    esac

    name=$(printf    '%s' "$line" | awk '{print $1}')
    cfg_id=$(printf  '%s' "$line" | awk '{print $2}')
    chain=$(printf   '%s' "$line" | awk '{print $3}')
    port=$(printf    '%s' "$line" | awk '{print $4}')
    channel=$(printf '%s' "$line" | awk '{print $5}')
    clear_flag=$(printf '%s' "$line" | awk '{print $6}')
    peer_chain=$(printf '%s' "$line" | awk '{print $7}')
    peer_port=$(printf '%s' "$line" | awk '{print $8}')
    peer_channel=$(printf '%s' "$line" | awk '{print $9}')

    if [ -z "$name" ] || [ -z "$chain" ] || [ -z "$port" ] || [ -z "$channel" ]; then
        info "[WARN] HERMES_CHANNELS 라인 형식 오류: '$line'"
        continue
    fi

    info "[$name] checking..."

    clear_enabled=0
    clear_succeeded=0
    case "$(printf '%s' "${clear_flag:-no}" | tr '[:upper:]' '[:lower:]')" in
        yes|true|1|on) clear_enabled=1 ;;
    esac

    case "$cfg_id" in
        default) cfg_path="$HERMES_CONFIG_DEFAULT" ;;
        others)  cfg_path="$HERMES_CONFIG_OTHERS"  ;;
        *)       cfg_path="$cfg_id" ;;
    esac

    if [ ! -r "$cfg_path" ]; then
        echo "$name $chain $channel cfg-missing $cfg_path" >> "$ERROR_FILE"
        info "hermes cfg-missing: [$name] $chain/$channel — config 파일 없음 ($cfg_path)"
        continue
    fi

    CURR_SEQ=$(hermes_mktemp hermes_curr_seq)
    CONFIRMED_SEQ=$(hermes_mktemp hermes_confirmed_seq)

    : > "$STDERR_FILE"
    if ! pkt_count=$(query_pending_seqs "$cfg_path" "$chain" "$port" "$channel" "$CURR_SEQ" \
            "$peer_chain" "$peer_port" "$peer_channel"); then
        rm -f "$CURR_SEQ" "$CONFIRMED_SEQ"
        hermes_log_stderr_full "query-failed [$name] $chain/$channel"
        hermes_log_file_full "query-failed stdout [$name] $chain/$channel" "$STDOUT_CAPTURE"
        reason_msg=$(hermes_stderr_alert_excerpt "출력 없음")

        printf '%s %s %s query-failed %s\n' "$name" "$chain" "$channel" "$reason_msg" >> "$ERROR_FILE"
        info "hermes query-failed: [$name] $chain/$channel msg=$reason_msg"
        continue
    fi

    state_file=$(hermes_pending_state_file "$name")
    confirmed_count=0

    case "$pkt_count" in
        ''|*[!0-9]*) pkt_count=0 ;;
    esac

    if [ "$pkt_count" -eq 0 ]; then
        log "[$name] $chain/$channel pending=0"
        if [ "$state_dir_writable" -eq 1 ]; then
            rm -f "$state_file" "${state_file}.tmp" 2>/dev/null || true
        fi
        rm -f "$CURR_SEQ" "$CONFIRMED_SEQ"
        continue
    fi

    seq_summary=$(tr '\n' ',' < "$CURR_SEQ" | sed 's/,$//')
    info "hermes pending 관측: [$name] $chain/$channel count=$pkt_count seqs=$seq_summary"

    if [ "$state_dir_writable" -eq 1 ]; then
        if [ -s "$state_file" ]; then
            comm -12 "$state_file" "$CURR_SEQ" > "$CONFIRMED_SEQ"
            confirmed_count=$(wc -l < "$CONFIRMED_SEQ" | tr -d ' ')
            if [ "$confirmed_count" -gt 0 ]; then
                confirmed_summary=$(tr '\n' ',' < "$CONFIRMED_SEQ" | sed 's/,$//')
                info "hermes pending 연속 확인: [$name] $chain/$channel confirmed=$confirmed_count/$pkt_count seqs=$confirmed_summary"
            else
                info "hermes pending 1차 seq: [$name] $chain/$channel — 직전 주기와 겹치는 seq 없음, 후처리 보류"
            fi
        else
            info "hermes pending 1차 관측: [$name] $chain/$channel — 다음 주기 동일 seq 연속 시 후처리"
        fi
        sort -u "$CURR_SEQ" > "${state_file}.tmp" 2>/dev/null && mv "${state_file}.tmp" "$state_file"
    fi

    if [ "$confirmed_count" -gt "$HERMES_PENDING_THRESHOLD" ]; then
        if [ "$clear_enabled" -eq 1 ]; then
            info "hermes clear 시도: [$name] $chain/$channel confirmed=$confirmed_count"
            clear_rc=0
            : > "$STDERR_FILE"
            run_hermes_clear_packets "$cfg_path" "$chain" "$port" "$channel" || clear_rc=$?
            if [ "$clear_rc" -eq 0 ] && ! hermes_clear_stderr_has_error; then
                clear_succeeded=1
                rm -f "$state_file" "${state_file}.tmp" 2>/dev/null || true
                info "hermes clear 완료: [$name] $chain/$channel confirmed=$confirmed_count — Slack 알림 생략 (재조회 없음)"
            else
                hermes_log_stderr_full "clear-failed [$name] $chain/$channel"
                hermes_log_file_full "clear-failed stdout [$name] $chain/$channel" "$STDOUT_CAPTURE"
                if [ "$clear_rc" -eq 124 ]; then
                    reason_msg="clear timeout (${HERMES_CLEAR_TIMEOUT}s)"
                    _excerpt=$(hermes_stderr_alert_excerpt "")
                    [ -n "$_excerpt" ] && reason_msg="${reason_msg} | ${_excerpt}"
                else
                    reason_msg=$(hermes_stderr_alert_excerpt "rc=$clear_rc")
                fi

                printf '%s %s %s clear-failed %s\n' "$name" "$chain" "$channel" "$reason_msg" >> "$ERROR_FILE"
                info "hermes clear-failed: [$name] $chain/$channel msg=$reason_msg"
                # clear 시도 직후는 부분 성공/데몬 정리 가능 → pending Slack 은 다음 주기 재관측으로 판단
                # (재조회 없이 clear 직전 seq 로 hermes-pending 을 내면 오탐)
                info "hermes pending Slack 보류: [$name] $chain/$channel — clear 실패 후 다음 주기 재확인"
            fi
        fi

        if [ "$clear_succeeded" -eq 1 ]; then
            log "[$name] $chain/$channel clear 성공 — pending Slack 알림 생략"
        elif [ "$clear_enabled" -eq 0 ]; then
            # clear 미사용 채널만 즉시 pending 알림
            info "hermes pending 확정: [$name] $chain/$channel confirmed=$confirmed_count (전체 $pkt_count)"
            echo "$name $chain $channel $confirmed_count $pkt_count" >> "$PENDING_FILE"
        fi
        # clear=yes 이고 clear_succeeded=0 이면 ERROR_FILE(clear-failed) 만 알림, PENDING_FILE 미등록
    else
        log "[$name] $chain/$channel pending=$pkt_count confirmed=$confirmed_count — 후처리 보류"
    fi

    rm -f "$CURR_SEQ" "$CONFIRMED_SEQ"
done < "$CHANNEL_FILE"

# -----------------------------------------------------------------------------
# 3) 결과 통합 → 알림
# -----------------------------------------------------------------------------
alert_lines=""

if [ -s "$ERROR_FILE" ]; then
    while IFS=' ' read -r name chain channel reason extra; do
        case "$reason" in
            cfg-missing)
                alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — config 파일 없음 (\`${extra}\`)\n" ;;
            query-failed)
                if [ -n "${extra:-}" ]; then
                    alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — hermes 쿼리 실패: \`${extra}\`\n"
                else
                    alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — hermes 쿼리 실패\n"
                fi ;;
            clear-failed)
                if [ -n "${extra:-}" ]; then
                    alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — hermes clear 실패: \`${extra}\`\n"
                else
                    alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — hermes clear 실패\n"
                fi ;;
            *)
                alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — ${reason}\n" ;;
        esac
    done < "$ERROR_FILE"

    notify "hermes-query" \
        ":satellite_antenna: *[${INSTANCE_NAME}] hermes 쿼리 실패*\n${alert_lines}"
    # 쿼리 실패가 있어도 pending 점검 결과는 별도 알림 키로 이어서 보고
    alert_lines=""
fi

if [ -s "$PENDING_FILE" ]; then
    total=0
    while IFS=' ' read -r name chain channel confirmed cnt; do
        alert_lines="${alert_lines}• [${name}] ${chain} / ${channel} — ${confirmed}개 연속 확인 (전체 ${cnt}개 pending)\n"
        total=$((total + confirmed))
    done < "$PENDING_FILE"

    body=":incoming_envelope: *[${INSTANCE_NAME}] hermes pending packets (연속 확인 ${total}개)*\n${alert_lines}"
    notify "hermes-pending" "$body"
    exit 1
fi

# 쿼리 실패가 있었다면 위에서 이미 알림 발송 + 종료코드 1 로 보고
if [ -s "$ERROR_FILE" ]; then
    exit 1
fi

info "OK"
exit 0
