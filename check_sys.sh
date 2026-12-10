#!/usr/bin/env sh
# =============================================================================
# check_sys.sh
# 머신의 CPU / RAM / Swap / Disk 사용량을 점검하여
# config.env 에 정의된 임계값을 초과할 경우 Slack 으로 알림을 전송한다.
# SYS_WATCH_DIRS 가 있으면 해당 디렉터리의 직계 파일/디렉터리 이름 목록이
# 이전 점검과 달라졌을 때도 경고한다 (내용은 비교하지 않음).
# `--boot` 는 재부팅 후 ssh.service + 네트워크 준비 시점에 SSH 접속 가능 정보를 보낸다.
#
# 사용법:
#   ./check_sys.sh                # 임계값 초과 / 감시 디렉터리 목록 변경 시에만 알림
#   ./check_sys.sh --verbose      # 항상 현재 사용량을 stdout 에 출력
#   ./check_sys.sh --boot         # 재부팅 후 SSH 가능 정보 알림 (boot_id 당 1회)
#   ./check_sys.sh --boot --verbose
# =============================================================================

unset LD_PRELOAD
set -u

# free / df / date 등의 출력을 로케일과 무관하게 영문/표준 포맷으로 고정
# (한국어 로케일에서는 "Mem:" / "Swap:" 가 "메모리:" / "스왑:" 으로 나와 파싱 실패)
LC_ALL=C
LANG=C
export LC_ALL LANG

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config-path.sh" || exit 1
ENV_FILE=$(config_path config.env)

# config.env source 가 덮어쓰기 전에 호출 측 환경변수를 보존한다.
# (예: STATE_DIR=/tmp/x SLACK_WEBHOOK_URL= SYS_BOOT_NOTIFY=0 ./check_sys.sh --boot)
[ "${SYS_WATCH_DIRS+set}" = set ] || [ "${GCP_WATCH_DIRS+set}" != set ] || SYS_WATCH_DIRS="$GCP_WATCH_DIRS"
[ "${SYS_WATCH_DIFF_MAX+set}" = set ] || [ "${GCP_WATCH_DIFF_MAX+set}" != set ] || SYS_WATCH_DIFF_MAX="$GCP_WATCH_DIFF_MAX"
[ "${SYS_BOOT_NOTIFY+set}" = set ] || [ "${GCP_BOOT_NOTIFY+set}" != set ] || SYS_BOOT_NOTIFY="$GCP_BOOT_NOTIFY"
_pre_sys_boot_set=0
[ "${SYS_BOOT_NOTIFY+set}" = set ] && { _pre_sys_boot="$SYS_BOOT_NOTIFY"; _pre_sys_boot_set=1; }
_pre_state_set=0
[ "${STATE_DIR+set}" = set ] && { _pre_state="$STATE_DIR"; _pre_state_set=1; }
_pre_slack_set=0
[ "${SLACK_WEBHOOK_URL+set}" = set ] && { _pre_slack="$SLACK_WEBHOOK_URL"; _pre_slack_set=1; }
_pre_watch_set=0
[ "${SYS_WATCH_DIRS+set}" = set ] && { _pre_watch="$SYS_WATCH_DIRS"; _pre_watch_set=1; }
_pre_watch_max_set=0
[ "${SYS_WATCH_DIFF_MAX+set}" = set ] && { _pre_watch_max="$SYS_WATCH_DIFF_MAX"; _pre_watch_max_set=1; }

if [ ! -r "$ENV_FILE" ]; then
    printf '[ERROR] env 파일을 찾을 수 없습니다: %s\n' "$ENV_FILE" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENV_FILE"
printf '설정 로드: config.env=%s\n' "$ENV_FILE"

[ "$_pre_sys_boot_set" -eq 1 ] && SYS_BOOT_NOTIFY="$_pre_sys_boot"
[ "$_pre_state_set" -eq 1 ] && STATE_DIR="$_pre_state"
[ "$_pre_slack_set" -eq 1 ] && SLACK_WEBHOOK_URL="$_pre_slack"
[ "$_pre_watch_set" -eq 1 ] && SYS_WATCH_DIRS="$_pre_watch"
[ "$_pre_watch_max_set" -eq 1 ] && SYS_WATCH_DIFF_MAX="$_pre_watch_max"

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

SYS_BOOT_NOTIFY="${SYS_BOOT_NOTIFY-${GCP_BOOT_NOTIFY:-1}}"
SYS_WATCH_DIRS="${SYS_WATCH_DIRS-${GCP_WATCH_DIRS:-}}"
# Slack 본문에 나열할 파일명 최대 개수 (추가/삭제 각각)
SYS_WATCH_DIFF_MAX="${SYS_WATCH_DIFF_MAX-${GCP_WATCH_DIFF_MAX:-40}}"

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
    if [ "$SYS_BOOT_NOTIFY" != "1" ]; then
        info "OK (SYS_BOOT_NOTIFY=$SYS_BOOT_NOTIFY — boot notify disabled)"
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

    info "머신 부팅 완료 — SSH 접속 가능 (uptime=${up_sec}s, kernel=$kernel)"
    body=":white_check_mark: *[${INSTANCE_NAME}] 머신 부팅 완료 — SSH 접속 가능*"
    body="${body}\n• hostname: \`${INSTANCE_NAME}\`"
    body="${body}\n• boot time: \`${boot_time}\`"
    body="${body}\n• uptime: ${up_sec}s"
    body="${body}\n• kernel: \`${kernel}\`"

    if send_slack "$body"; then
        if ! printf '%s\n' "$boot_id" > "$stamp"; then
            info "[ERROR] last_boot_id 기록 실패: $stamp"
            return 1
        fi
        info "alert sent (key=sys-booted)"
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
# 디렉터리 직계 항목 이름 감시
#   SYS_WATCH_DIRS 공백 구분. 재귀하지 않음 (하위는 경로를 따로 넣는다).
#   첫 관측은 기준선만 저장 (알림 없음). 이후 이름 목록이 달라지면 경고.
#   ALERT_COOLDOWN 을 쓰지 않는다. Slack 성공 후에만 스냅샷을 갱신해
#   전송 실패 시 다음 타이머가 같은 변경을 재시도한다.
# -----------------------------------------------------------------------------
dirwatch_state_file() {
    d="$1"
    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
    sum=$(printf '%s' "$d" | cksum | awk '{print $1 "-" $2}')
    printf '%s/last_dirwatch.%s' "$state_dir" "$sum"
}

# 직계 이름만 stdout 에 정렬 출력. 디렉터리 없거나 읽기 불가하면 return 1.
dirwatch_names() {
    d="$1"
    [ -d "$d" ] && [ -r "$d" ] || return 1
    command ls -1A "$d" 2>/dev/null | LC_ALL=C sort
}

dirwatch_strip_header() {
    awk 'p { print } /^---$/ { p=1 }' "$1" 2>/dev/null || true
}

# stdin 이름들을 Slack 줄로. 최대 max 개만 표시하고 나머지는 "외 N개".
dirwatch_excerpt() {
    max="$1"
    n=0
    shown=0
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        n=$((n + 1))
        if [ "$n" -le "$max" ]; then
            printf '\n  `%s`' "$name"
            shown=$((shown + 1))
        fi
    done
    extra=$((n - shown))
    if [ "$extra" -gt 0 ]; then
        printf '\n  … 외 %s개' "$extra"
    fi
}

dirwatch_write_snap() {
    snap="$1"
    d="$2"
    status="$3"
    names_file="$4"
    tmp="${snap}.tmp.$$"
    {
        printf '%s\n' '# dirwatch-v1'
        printf '# dir=%s\n' "$d"
        printf '# status=%s\n' "$status"
        printf '%s\n' '---'
        cat "$names_file"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$snap"
}

# 변경이 있으면 1 (알림 성공/실패 무관, 호출 측에서 비정상 종료로 취급).
# 변경 없거나 미설정이면 0.
check_watch_dirs() {
    [ -n "$SYS_WATCH_DIRS" ] || return 0

    state_dir="${STATE_DIR:-/var/lib/isekai-stalker}"
    if ! mkdir -p "$state_dir" 2>/dev/null || [ ! -w "$state_dir" ]; then
        info "[ERROR] STATE_DIR 쓰기 불가: $state_dir"
        return 1
    fi

    work=$(mktemp -d 2>/dev/null || true)
    if [ -z "$work" ]; then
        work="${state_dir}/dirwatch.tmp.$$"
        mkdir -p "$work" || { info "[ERROR] dirwatch 임시 디렉터리 생성 실패"; return 1; }
    fi

    changed=0
    body=""
    persist=""
    idx=0

    for d in $SYS_WATCH_DIRS; do
        # 루트만 예외, 그 외 trailing slash 제거
        [ "$d" != "/" ] && d="${d%/}"
        idx=$((idx + 1))
        names="$work/$idx.names"
        snap=$(dirwatch_state_file "$d")
        if dirwatch_names "$d" > "$names"; then
            status="ok"
            count=$(awk 'END { print NR }' "$names")
            log "DIRWATCH ${d}: ${count} entries"
        else
            status="missing"
            : > "$names"
            info "DIRWATCH ${d}: 디렉터리 없음 또는 읽기 불가"
        fi

        if [ ! -r "$snap" ]; then
            if dirwatch_write_snap "$snap" "$d" "$status" "$names"; then
                info "DIRWATCH ${d}: 기준선 저장 (status=$status, 알림 없음)"
            else
                info "[ERROR] DIRWATCH 기준선 기록 실패: $snap"
            fi
            continue
        fi

        prev="$work/$idx.prev"
        dirwatch_strip_header "$snap" > "$prev"
        prev_status=$(awk -F= '/^# status=/{print $2; exit}' "$snap" 2>/dev/null || echo ok)

        if [ "$status" = "$prev_status" ] && cmp -s "$prev" "$names"; then
            continue
        fi

        changed=1
        persist="${persist} ${idx}"
        printf '%s\n' "$snap" > "$work/$idx.snap"
        printf '%s\n' "$d" > "$work/$idx.dir"
        printf '%s\n' "$status" > "$work/$idx.status"

        added=$(comm -13 "$prev" "$names")
        removed=$(comm -23 "$prev" "$names")
        if [ -n "$added" ]; then
            added_n=$(printf '%s\n' "$added" | awk 'END { print NR }')
        else
            added_n=0
        fi
        if [ -n "$removed" ]; then
            removed_n=$(printf '%s\n' "$removed" | awk 'END { print NR }')
        else
            removed_n=0
        fi

        info "DIRWATCH ${d}: 목록 변경 (status ${prev_status}->${status}, +${added_n} -${removed_n})"

        body="${body}\n• \`${d}\`"
        if [ "$status" = "missing" ]; then
            body="${body} — 없음 또는 읽기 불가"
        elif [ "$prev_status" = "missing" ] && [ "$status" = "ok" ]; then
            body="${body} — 다시 읽힘"
        fi
        body="${body}  (+${added_n} / -${removed_n})"

        if [ "$added_n" -gt 0 ]; then
            names_ex=$(printf '%s\n' "$added" | dirwatch_excerpt "$SYS_WATCH_DIFF_MAX")
            body="${body}\n  추가:${names_ex}"
        fi
        if [ "$removed_n" -gt 0 ]; then
            names_ex=$(printf '%s\n' "$removed" | dirwatch_excerpt "$SYS_WATCH_DIFF_MAX")
            body="${body}\n  삭제:${names_ex}"
        fi
    done

    if [ "$changed" -eq 0 ]; then
        rm -rf "$work"
        return 0
    fi

    header=":warning: *[${INSTANCE_NAME}] 감시 디렉터리 파일 목록 변경*"
    msg=$(printf '%s%s' "$header" "$body")

    send_ok=0
    if send_slack "$msg"; then
        send_ok=1
        info "alert sent (key=sys-dirwatch)"
        for i in $persist; do
            snap=$(cat "$work/$i.snap")
            d=$(cat "$work/$i.dir")
            status=$(cat "$work/$i.status")
            if ! dirwatch_write_snap "$snap" "$d" "$status" "$work/$i.names"; then
                info "[ERROR] DIRWATCH 스냅샷 기록 실패: $snap"
                send_ok=0
            fi
        done
    else
        info "DIRWATCH 알림 실패 (slack) — 스냅샷 유지, 다음 점검에서 재시도"
    fi

    rm -rf "$work"
    return 1
}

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
rc=0

if [ -n "$alerts" ]; then
    header=":rotating_light: *[${INSTANCE_NAME}] 머신 리소스 임계치 초과*"
    body=$(printf '%s\n현재 사용량: CPU=%s%%  RAM=%s%%  Swap=%s%%\n\n%s' \
        "$header" "$cpu" "$ram" "$swap" "$alerts")
    notify "sys" "$body"
    rc=1
fi

check_watch_dirs || rc=1

if [ "$rc" -eq 0 ]; then
    info "OK"
fi
exit "$rc"
