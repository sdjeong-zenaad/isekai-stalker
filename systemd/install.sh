#!/usr/bin/env bash
# =============================================================================
# install.sh — 모니터링 systemd unit 설치 헬퍼
#
# 사용법:
#   sudo ./systemd/install.sh <NODE_TYPE> [<NODE_TYPE> ...]
#
# 여러 NODE_TYPE 을 함께 지정하면 한 머신에서 동시에 점검할 수 있습니다.
# 명시되지 않은 노드 점검은 (이전에 켜져 있었다면) 자동 disable 되어 선언한
# 상태로 reconcile 됩니다. (예: 이전에 `xpla` 단독 설치 → `xpla collector` 재실행
# 시 collector 추가 활성화, 새로 `xpla` 단독 재실행 시 collector disable)
#
# NODE_TYPE 지원 값:
#   sys        머신 리소스만 점검 (단독 지정 시 다른 노드 점검 모두 disable)
#   xpla       XPLA 풀노드        (check-xpla)
#   osmo       osmosis 풀노드     (check-osmo)
#   hermes     hermes IBC relayer (check-hermes)
#   collector  pm2 기반 XPLA collector (check-collector)
#   api        pm2 cluster 기반 api (check-api) — pm2 상태 + HTTP probe
#   ubuntu     Ubuntu/Debian 패키지 업데이트 점검 (check-ubuntu) — 보안 업데이트 정보성 알림
#   dao2vote   XPLA DAO 투표 마감 감시 (check-dao2vote) — 미투표 시 마감 N시간 전 경고
#
# check-sys.timer 와 check-sys-boot.service 는 모든 경우에 자동 활성화됩니다
# (머신 리소스 점검 + 재부팅 후 SSH 가능 알림은 공통).
#
# 환경변수 (선택):
#   SVC_USER, SVC_GROUP, INSTALL_DIR, STATE_DIR, LOG_DIR
#
# 예시:
#   sudo ./systemd/install.sh sys                  # 머신 리소스 점검만
#   sudo ./systemd/install.sh xpla                 # 머신 + xpla
#   sudo ./systemd/install.sh xpla collector       # 머신 + xpla + collector (한 머신)
#   sudo ./systemd/install.sh api                  # 머신 + api
#   sudo ./systemd/install.sh hermes               # 머신 + hermes
#   sudo ./systemd/install.sh xpla ubuntu          # 머신 + xpla + Ubuntu 업데이트 점검
#   sudo ./systemd/install.sh dao2vote             # 머신 + DAO 투표 마감 감시
#   sudo ./systemd/install.sh xpla dao2vote        # 머신 + xpla + DAO 투표 마감 감시
#   sudo SVC_USER=other-user ./systemd/install.sh xpla
#
# 동작:
#   [init] NODE_TYPES 에 collector 또는 api 가 포함되면 SVC_USER 환경에서
#          `which pm2` 로 실제 설치 위치 탐지 (NVM 처럼 ~/.nvm/versions/node/vX.Y.Z/bin
#          같은 동적 경로 대응) → 실패 시 ~/.nvm/versions/node/* 직접 스캔 → 표준 위치 fallback
#   1) /opt/isekai-stalker 에 스크립트 / config.env 배치 (이미 있으면 보존).
#      소스의 config.env 가 없으면 config.env.sample 에서 생성 (gitignored 비밀값).
#   2) /var/lib/isekai-stalker (cooldown 상태) 생성
#   3) /var/log/stalker (보조 로그) 생성
#   4) systemd unit 전체를 /etc/systemd/system 에 복사
#      + show-checker.sh.skel 템플릿을 활성 노드 점검 service 목록으로 치환하여
#        SVC_USER 홈(~/show-checker.sh)에 배치
#      + check-hermes / check-collector / check-api 의 Environment=PATH 에 SVC_HOME 반영
#      + collector / api 포함 시: [init] 에서 탐지한 pm2 디렉터리를 해당 service 의
#        PATH 끝에 append
#      + 이전 버전의 check-xplad.* (rename: xplad → xpla) 가 남아있다면 자동 정리
#   5) check-sys.timer + check-sys-boot.service + 명시된 NODE_TYPE 각각의
#      check-<X>.timer 를 enable --now, 명시되지 않은 노드 timer 는
#      (켜져 있었다면) disable --now 로 reconcile
#   설치 완료 후 NODE_TYPES 에 collector / api 포함 시 발견한 pm2 절대경로를 요약 출력에 표시
# =============================================================================

set -euo pipefail

usage() {
    awk '/^# =====/ { c++; if (c >= 2) exit; next } c == 1 { print }' "$0" \
        | sed 's/^# \{0,1\}//'
}

# Help / no args
if [ $# -lt 1 ]; then
    echo "[ERROR] NODE_TYPE 인자가 1개 이상 필요합니다." >&2
    echo "" >&2
    usage >&2
    exit 1
fi
case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
esac

# 다중 NODE_TYPE 수집 (순서 보존 / 중복 제거).
# NODE_TYPES 는 공백으로 구분된 정규화된 리스트.
NODE_TYPES=""
for arg in "$@"; do
    case "$arg" in
        xpla|osmo|hermes|collector|api|ubuntu|dao2vote|sys)
            case " $NODE_TYPES " in
                *" $arg "*) : ;;  # 이미 포함
                *) NODE_TYPES="${NODE_TYPES:+$NODE_TYPES }$arg" ;;
            esac
            ;;
        *)
            echo "[ERROR] 알 수 없는 NODE_TYPE: '$arg' (지원: sys, xpla, osmo, hermes, collector, api, ubuntu, dao2vote)" >&2
            exit 1
            ;;
    esac
done

# 멤버십 helper. sys 는 항상 활성화되므로 별도 처리 불필요.
has_node_type() {
    case " $NODE_TYPES " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] root 권한이 필요합니다. sudo 로 실행해 주세요." >&2
    exit 1
fi

SVC_USER="${SVC_USER:-zenaad}"
SVC_GROUP="${SVC_GROUP:-$SVC_USER}"
INSTALL_DIR="${INSTALL_DIR:-/opt/isekai-stalker}"
STATE_DIR="${STATE_DIR:-/var/lib/isekai-stalker}"
LOG_DIR="${LOG_DIR:-/var/log/stalker}"
UNIT_DIR="/etc/systemd/system"

if ! id "$SVC_USER" >/dev/null 2>&1; then
    echo "[ERROR] 사용자 '$SVC_USER' 가 존재하지 않습니다." >&2
    exit 1
fi
if ! getent group "$SVC_GROUP" >/dev/null 2>&1; then
    echo "[ERROR] 그룹 '$SVC_GROUP' 가 존재하지 않습니다." >&2
    exit 1
fi

SVC_HOME="$(getent passwd "$SVC_USER" | cut -d: -f6)"
if [ -z "${SVC_HOME:-}" ] || [ ! -d "$SVC_HOME" ]; then
    echo "[ERROR] $SVC_USER 의 홈디렉터리를 결정할 수 없습니다 ($SVC_HOME)" >&2
    exit 1
fi

SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SYSTEMD_SRC="$SRC_DIR/systemd"

# -----------------------------------------------------------------------------
# pm2 (collector 전용) 실제 설치 위치 자동 탐지.
# NVM (~/.nvm/versions/node/vX.Y.Z/bin) 처럼 버전이 들어간 동적 경로 대응.
# 탐지 우선순위:
#   1) SVC_USER 로그인 셸 PATH: `which pm2` → `command -v pm2` fallback
#      (Ubuntu/Debian 기본 .profile → .bashrc 흐름이면 nvm 자동 로드)
#   2) ~/.nvm/alias/default 또는 ~/.nvm/versions/node/* 최신 버전 직접 스캔
#   3) ~/.npm-global/bin, ~/.local/bin, /usr/local/bin, /usr/bin 등 표준 위치
# -----------------------------------------------------------------------------
detect_pm2_path() {
    local user="$1"
    local home="$2"
    local pm2 ver latest cand

    if command -v runuser >/dev/null 2>&1; then
        pm2=$(runuser -u "$user" -- bash -lc \
            'which pm2 2>/dev/null || command -v pm2 2>/dev/null' \
            2>/dev/null | head -n1 || true)
        if [ -n "${pm2:-}" ] && [ -x "$pm2" ]; then
            printf '%s\n' "$pm2"
            return 0
        fi
    fi

    if [ -d "$home/.nvm/versions/node" ]; then
        if [ -r "$home/.nvm/alias/default" ]; then
            ver=$(head -n1 "$home/.nvm/alias/default" 2>/dev/null || true)
            if [ -n "${ver:-}" ]; then
                pm2="$home/.nvm/versions/node/$ver/bin/pm2"
                [ -x "$pm2" ] && { printf '%s\n' "$pm2"; return 0; }
            fi
        fi
        latest=$(ls -1 "$home/.nvm/versions/node" 2>/dev/null | sort -V | tail -n1 || true)
        if [ -n "${latest:-}" ]; then
            pm2="$home/.nvm/versions/node/$latest/bin/pm2"
            [ -x "$pm2" ] && { printf '%s\n' "$pm2"; return 0; }
        fi
    fi

    for cand in "$home/.npm-global/bin/pm2" "$home/.local/bin/pm2" \
                "/usr/local/bin/pm2" "/usr/bin/pm2"; do
        [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done

    return 1
}

# NODE_TYPES 에 collector 또는 api 포함 시 unit 배치 이전에 미리 한 번 탐지하여 캐싱.
# collector / api 는 동일 머신에서 동일 pm2 install 을 공유하므로 한 번만 탐지하면 됨.
PM2_BIN_PATH=""
PM2_BIN_DIR=""
if has_node_type collector || has_node_type api; then
    echo "[init] pm2 위치 탐지 (which pm2 → nvm scan fallback, user=$SVC_USER)"
    PM2_BIN_PATH=$(detect_pm2_path "$SVC_USER" "$SVC_HOME" || true)
    if [ -n "$PM2_BIN_PATH" ]; then
        PM2_BIN_DIR=$(dirname "$PM2_BIN_PATH")
        echo "       발견: $PM2_BIN_PATH"
    else
        echo "       ※ pm2 를 찾지 못했습니다. (설치 자체는 계속 진행)"
        echo "         설치 후 $INSTALL_DIR/config.env 의 PM2_BIN 을 절대경로로 설정하거나"
        echo "         sudo systemctl edit check-<svc>.service 로 Environment=\"PATH=...\" 를 보강해 주세요."
    fi
fi

for f in check_sys.sh check_xpla.sh check_osmo.sh check_hermes.sh \
         check_collector.sh check_api.sh check_ubuntu.sh check_dao2vote.sh \
         config-path.sh config.env.sample; do
    [ -r "$SRC_DIR/$f" ] || { echo "[ERROR] $SRC_DIR/$f 없음" >&2; exit 1; }
done
if has_node_type hermes \
   && [ ! -r "$SRC_DIR/ibc.env" ] && [ ! -r "$SRC_DIR/ibc.env.sample" ]; then
    echo "[ERROR] $SRC_DIR/ibc.env 또는 ibc.env.sample 없음 (hermes 인스턴스에는 필수)" >&2
    exit 1
fi
for u in check-sys.service check-sys.timer check-sys-boot.service \
         check-xpla.service check-xpla.timer \
         check-osmo.service check-osmo.timer \
         check-hermes.service check-hermes.timer \
         check-collector.service check-collector.timer \
         check-api.service check-api.timer \
         check-ubuntu.service check-ubuntu.timer \
         check-dao2vote.service check-dao2vote.timer; do
    [ -r "$SYSTEMD_SRC/$u" ] || { echo "[ERROR] $SYSTEMD_SRC/$u 없음" >&2; exit 1; }
done
[ -r "$SYSTEMD_SRC/show-checker.sh.skel" ] || { echo "[ERROR] $SYSTEMD_SRC/show-checker.sh.skel 없음" >&2; exit 1; }

echo "[1/5] 설치 경로 준비: $INSTALL_DIR"
install -d -m 755 "$INSTALL_DIR"
install -m 644 "$SRC_DIR/config-path.sh" "$INSTALL_DIR/config-path.sh"
install -m 755 "$SRC_DIR/check_sys.sh"       "$INSTALL_DIR/check_sys.sh"
install -m 755 "$SRC_DIR/check_xpla.sh"      "$INSTALL_DIR/check_xpla.sh"
install -m 755 "$SRC_DIR/check_osmo.sh"      "$INSTALL_DIR/check_osmo.sh"
install -m 755 "$SRC_DIR/check_hermes.sh"    "$INSTALL_DIR/check_hermes.sh"
install -m 755 "$SRC_DIR/check_collector.sh" "$INSTALL_DIR/check_collector.sh"
install -m 755 "$SRC_DIR/check_api.sh"       "$INSTALL_DIR/check_api.sh"
install -m 755 "$SRC_DIR/check_ubuntu.sh"    "$INSTALL_DIR/check_ubuntu.sh"
install -m 755 "$SRC_DIR/check_dao2vote.sh"  "$INSTALL_DIR/check_dao2vote.sh"

# legacy 정리: rename(xplad → xpla) 이전 버전의 스크립트가 남아있다면 제거
if [ -e "$INSTALL_DIR/check_xplad.sh" ]; then
    echo "       legacy $INSTALL_DIR/check_xplad.sh → 제거 (rename: xplad → xpla)"
    rm -f "$INSTALL_DIR/check_xplad.sh"
fi

# env 파일 보존 처리 헬퍼: 이미 있으면 덮어쓰지 않음, 차이가 있으면 안내.
# 복사 원본: 로컬 config.env / ibc.env (gitignore, 운영 비밀) 가 있으면 그것,
#            없으면 *.env.sample.
install_env_file() {
    local name="$1"   # 예: config.env / ibc.env
    local sample="$SRC_DIR/${name}.sample"
    local src dst diff_ref
    if [ -e "/etc/isekai-stalker/$name" ] || [ -L "/etc/isekai-stalker/$name" ]; then
        echo "       $name 외부 설정 사용: /etc/isekai-stalker/$name"
        return
    fi
    if [ -r "$SRC_DIR/$name" ]; then
        src="$SRC_DIR/$name"
    elif [ -r "$sample" ]; then
        src="$sample"
    else
        echo "[ERROR] $SRC_DIR/$name 및 ${name}.sample 없음" >&2
        exit 1
    fi
    dst="$INSTALL_DIR/$name"
    if [ -e "$dst" ]; then
        echo "       $name 이미 존재 → 보존 (새 기본값은 적용되지 않음)"
        diff_ref="$src"
        [ -r "$sample" ] && diff_ref="$sample"
        if ! diff -q "$diff_ref" "$dst" >/dev/null 2>&1; then
            echo "       ※ $(basename "$diff_ref") 와 차이가 있습니다. 차이 확인:"
            echo "         sudo diff $diff_ref $dst"
            echo "       기본값으로 재설정하려면:"
            echo "         sudo rm $dst && sudo $0 $NODE_TYPES"
        fi
    else
        install -m 600 -o "$SVC_USER" -g "$SVC_GROUP" "$src" "$dst"
        if [ "$src" = "$sample" ]; then
            echo "       $name 을 템플릿에서 생성함 → $dst 의 [required] 값(Webhook 등)을 채워 주세요"
        fi
    fi
}

install_env_file config.env

# ibc.env 는 hermes 점검에서만 의미가 있으므로 hermes 포함 시에만 배치한다.
if has_node_type hermes; then
    install_env_file ibc.env
else
    # 과거에 hermes 로 설치한 머신을 다른 노드로 재용도시 ibc.env 가 남아있을 수 있다.
    # 의미가 없으므로 안내만 출력 (자동 삭제는 하지 않음).
    if [ -e "$INSTALL_DIR/ibc.env" ]; then
        echo "       ibc.env 가 남아있음 (NODE_TYPES=[$NODE_TYPES], hermes 미포함)"
        echo "       필요 없다면: sudo rm $INSTALL_DIR/ibc.env"
    fi
fi

echo "[2/5] 상태 디렉터리: $STATE_DIR"
install -d -o "$SVC_USER" -g "$SVC_GROUP" -m 755 "$STATE_DIR"

echo "[3/5] 로그 디렉터리: $LOG_DIR"
install -d -o "$SVC_USER" -g "$SVC_GROUP" -m 755 "$LOG_DIR"

echo "[4/5] systemd unit 배치: $UNIT_DIR"
for u in check-sys.service check-sys.timer check-sys-boot.service \
         check-xpla.service check-xpla.timer \
         check-osmo.service check-osmo.timer \
         check-hermes.service check-hermes.timer \
         check-collector.service check-collector.timer \
         check-api.service check-api.timer \
         check-ubuntu.service check-ubuntu.timer \
         check-dao2vote.service check-dao2vote.timer; do
    install -m 644 "$SYSTEMD_SRC/$u" "$UNIT_DIR/$u"
done

# SVC_USER 가 zenaad 가 아니면 unit 의 User/Group 도 교체
if [ "$SVC_USER" != "zenaad" ] || [ "$SVC_GROUP" != "zenaad" ]; then
    sed -i "s/^User=zenaad$/User=$SVC_USER/"   "$UNIT_DIR"/check-*.service
    sed -i "s/^Group=zenaad$/Group=$SVC_GROUP/" "$UNIT_DIR"/check-*.service
fi

# check-hermes / check-collector / check-api 의 Environment=PATH 에 박힌
# /home/zenaad 를 실제 SVC_HOME 으로 치환 (SVC_HOME 이 /home/zenaad 면 no-op).
#   - hermes: ~/.cargo/bin (rust cargo install)
#   - collector / api: ~/.npm-global/bin (npm/pm2)
#   - 공통: ~/.local/bin
for svc in check-hermes.service check-collector.service check-api.service; do
    sed -i "s|/home/zenaad/\.cargo/bin|$SVC_HOME/.cargo/bin|g; \
            s|/home/zenaad/\.npm-global/bin|$SVC_HOME/.npm-global/bin|g; \
            s|/home/zenaad/\.local/bin|$SVC_HOME/.local/bin|g" \
        "$UNIT_DIR/$svc"
done

# pm2 를 쓰는 service (collector / api) 에 대해 PATH 끝에 탐지된 pm2 디렉터리를 append.
# 해당 NODE_TYPE 이 NODE_TYPES 에 없으면 service 가 실행되지 않으므로 no-op.
pm2_boost_services=""
has_node_type collector && pm2_boost_services="$pm2_boost_services check-collector.service"
has_node_type api       && pm2_boost_services="$pm2_boost_services check-api.service"

if [ -n "$pm2_boost_services" ] && [ -n "$PM2_BIN_DIR" ]; then
    for svc in $pm2_boost_services; do
        if grep -F "$PM2_BIN_DIR" "$UNIT_DIR/$svc" >/dev/null 2>&1; then
            echo "       pm2 PATH ($svc): 이미 포함됨 ($PM2_BIN_DIR)"
        else
            sed -i "s|^\(Environment=\"PATH=[^\"]*\)\"$|\1:$PM2_BIN_DIR\"|" \
                "$UNIT_DIR/$svc"
            echo "       pm2 PATH 보강 ($svc): $PM2_BIN_DIR"
        fi
    done
fi

# legacy 정리: rename(xplad → xpla) 이전 버전의 unit 이 남아있다면 disable + 제거
# (daemon-reload 보다 먼저 처리해야 systemctl 이 unit 을 알고있는 동안 disable 가능)
if [ -e "$UNIT_DIR/check-xplad.service" ] || [ -e "$UNIT_DIR/check-xplad.timer" ]; then
    echo "       legacy check-xplad.* → disable + 제거 (rename: xplad → xpla)"
    systemctl disable --now check-xplad.timer   2>/dev/null || true
    systemctl disable --now check-xplad.service 2>/dev/null || true
    rm -f "$UNIT_DIR/check-xplad.service" "$UNIT_DIR/check-xplad.timer"
fi

# show-checker.sh.skel 템플릿의 __NODE_UNIT_FLAGS__ 를 활성 노드 점검 service 의
# `-u` 플래그 목록으로 치환하여 SVC_USER 홈에 `show-checker.sh` 로 배치.
# NODE_TYPES="sys" (단독) 일 경우는 빈 문자열로 치환되어 check-sys.service 만 추적된다.
node_unit_flags=""
for n in xpla osmo hermes collector api ubuntu dao2vote; do
    if has_node_type "$n"; then
        node_unit_flags="${node_unit_flags:+$node_unit_flags }-u check-${n}.service"
    fi
done

SHOW_CHECKER_DST="$SVC_HOME/show-checker.sh"
echo "       헬퍼 스크립트: $SHOW_CHECKER_DST (NODE_TYPES=[$NODE_TYPES])"
sed "s|__NODE_UNIT_FLAGS__|$node_unit_flags|g" "$SYSTEMD_SRC/show-checker.sh.skel" \
    > "$SHOW_CHECKER_DST.tmp"
install -m 755 -o "$SVC_USER" -g "$SVC_GROUP" "$SHOW_CHECKER_DST.tmp" "$SHOW_CHECKER_DST"
rm -f "$SHOW_CHECKER_DST.tmp"

# 옛 위치($INSTALL_DIR/show-checker.sh)에 잔재가 있으면 정리
if [ -e "$INSTALL_DIR/show-checker.sh" ]; then
    echo "       옛 위치 제거: $INSTALL_DIR/show-checker.sh"
    rm -f "$INSTALL_DIR/show-checker.sh"
fi

echo "[5/5] 활성화 (NODE_TYPES=[$NODE_TYPES])"
systemctl daemon-reload

# 이전 이름의 타이머와 부팅 알림을 먼저 중지해 중복 실행을 막는다.
for unit in check-gcp.timer check-gcp-boot.service; do
    if [ -e "$UNIT_DIR/$unit" ]; then
        systemctl disable --now "$unit"
    fi
done
if [ -e "$UNIT_DIR/check-gcp.service" ]; then
    systemctl stop check-gcp.service
fi

# Reconcile: 명시되지 않은 노드 점검 timer 는 (이전에 켜져 있었다면) 비활성화.
#   NODE_TYPES="sys" (단독) 일 경우 모든 노드 timer 가 disable 된다.
for n in xpla osmo hermes collector api ubuntu dao2vote; do
    if has_node_type "$n"; then
        continue
    fi
    unit="check-${n}.timer"
    systemctl is-enabled --quiet "$unit" 2>/dev/null \
      || systemctl is-active  --quiet "$unit" 2>/dev/null \
      || continue
    echo "       $unit → disable (NODE_TYPES=[$NODE_TYPES] 에 미포함)"
    systemctl disable --now "$unit" 2>/dev/null || true
done

# 활성화: check-sys.timer / check-sys-boot.service 는 항상, 그리고 명시된 각 NODE_TYPE 의 timer.
declare -a timers_to_enable=("check-sys.timer")
for n in xpla osmo hermes collector api ubuntu dao2vote; do
    if has_node_type "$n"; then
        timers_to_enable+=("check-${n}.timer")
    fi
done
systemctl enable --now "${timers_to_enable[@]}"
systemctl enable --now check-sys-boot.service

echo
echo "=== 등록된 타이머 ==="
systemctl list-timers --all --no-pager | grep -E 'NEXT|check-' || true

if has_node_type collector || has_node_type api; then
    echo
    echo "=== pm2 환경 (collector / api 공통) ==="
    if [ -n "$PM2_BIN_PATH" ]; then
        boost_targets=""
        has_node_type collector && boost_targets="$boost_targets check-collector.service"
        has_node_type api       && boost_targets="$boost_targets check-api.service"
        echo "  pm2: $PM2_BIN_PATH"
        echo "       (자동 탐지 →${boost_targets} 의 Environment=\"PATH=...\" 에 $PM2_BIN_DIR 추가됨)"
    else
        echo "  pm2: 자동 탐지 실패"
        echo "       → $INSTALL_DIR/config.env 의 PM2_BIN 을 절대경로로 설정하거나"
        echo "         sudo systemctl edit check-<svc>.service 로 Environment=\"PATH=...\" 를 보강해 주세요."
    fi
fi

echo
echo "설치 완료. 로그 확인:"
echo "  journalctl -u check-sys.service --since today"
echo "  journalctl -u check-sys-boot.service --since today"
enabled_non_sys=""
for n in xpla osmo hermes collector api ubuntu dao2vote; do
    if has_node_type "$n"; then
        echo "  journalctl -u check-${n}.service --since today"
        enabled_non_sys="${enabled_non_sys:+$enabled_non_sys }check-${n}"
    fi
done
if [ -n "$enabled_non_sys" ]; then
    echo "  $SHOW_CHECKER_DST   # check-sys + $enabled_non_sys journal 실시간 추적"
else
    echo "  $SHOW_CHECKER_DST   # check-sys journal 실시간 추적"
fi
echo "    (위 파일은 $SVC_USER 계정의 홈에 있습니다. 해당 계정으로 ssh 한 뒤 \`~/show-checker.sh\` 호출)"
