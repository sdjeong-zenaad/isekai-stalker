#!/usr/bin/env bash
# =============================================================================
# uninstall.sh — 모니터링 systemd unit 제거
#
# 동작:
#   1) timer / service 비활성화 (disable --now)
#   2) /etc/systemd/system 에서 unit 파일 삭제
#   3) daemon-reload + reset-failed
#
# 보존:
#   /opt/isekai-stalker (스크립트 + config.env),
#   /var/lib/isekai-stalker (cooldown 상태),
#   /var/log/stalker (로그) 는 그대로 두어 운영 데이터가 사라지지 않게 한다.
#
# 주의:
#   /opt/isekai-stalker/config.env 가 남아있으면 다음 install.sh 실행 시 보존되어
#   옛 설정값(STATE_DIR, 임계값 등) 이 그대로 유지된다. 새 기본값으로 다시 시작하려면
#   config.env 를 함께 삭제해야 한다.
# =============================================================================

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] root 권한이 필요합니다. sudo 로 실행해 주세요." >&2
    exit 1
fi

UNIT_DIR="/etc/systemd/system"
UNITS="check-gcp.timer check-gcp.service check-gcp-boot.service check-sys.timer check-sys.service check-sys-boot.service \
       check-xpla.timer check-xpla.service \
       check-osmo.timer check-osmo.service \
       check-hermes.timer check-hermes.service \
       check-collector.timer check-collector.service \
       check-api.timer check-api.service \
       check-ubuntu.timer check-ubuntu.service \
       check-dao2vote.timer check-dao2vote.service"

echo "[1/3] 비활성화"
for u in $UNITS; do
    if systemctl list-unit-files --no-pager | grep -q "^$u"; then
        systemctl disable --now "$u" 2>/dev/null || true
    fi
done

echo "[2/3] unit 파일 삭제"
for u in $UNITS; do
    rm -f "$UNIT_DIR/$u"
done

echo "[3/3] reload"
systemctl daemon-reload
systemctl reset-failed 2>/dev/null || true

echo
echo "제거 완료. 운영 데이터는 보존되어 있습니다."
echo "  /opt/isekai-stalker/check_*.sh     (스크립트)"
echo "  /opt/isekai-stalker/config.env     (공통 설정 — Slack Webhook / 임계값 / STATE_DIR 등)"
echo "  /opt/isekai-stalker/ibc.env        (IBC relayer 전용 설정 — 채널 목록 / 임계 등)"
echo "  ~<운영계정>/show-checker.sh        (journal 추적 헬퍼, 기본 ~zenaad/show-checker.sh)"
echo "  /var/lib/isekai-stalker            (cooldown 상태)"
echo "  /var/log/stalker                   (로그)"
echo
echo "[주의] config.env / ibc.env 가 남아있으면 다음 install.sh 실행 시 파일이 보존되어"
echo "       옛 설정값이 그대로 유지됩니다. 새 기본값으로 초기화하려면 함께 삭제하세요."
echo
echo "선택적 정리 명령 (필요한 것만 실행):"
echo "  # 설정만 초기화 (스크립트/cooldown/로그는 유지)"
echo "  sudo rm -f /opt/isekai-stalker/config.env /opt/isekai-stalker/ibc.env"
echo
echo "  # 스크립트 + 설정 제거 (운영 상태는 유지)"
echo "  sudo rm -rf /opt/isekai-stalker"
echo
echo "  # 전체 삭제 (모든 운영 데이터 제거)"
echo "  sudo rm -rf /opt/isekai-stalker /var/lib/isekai-stalker /var/log/stalker"
