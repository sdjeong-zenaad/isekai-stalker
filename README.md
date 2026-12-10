# 노드 점검 스크립트

Cosmos SDK 기반 풀노드/검증자 노드와 그 노드가 올라가 있는
**머신**의 상태를 주기적으로 점검하고, 이상 발생 시 **Slack** 으로
알림을 보내는 POSIX `sh` 스크립트 모음.

---

기존 설치는 현재 사용하는 노드 옵션 전체를 지정해 설치기를 다시 실행하면
`check-gcp.timer`에서 `check-sys.timer`로 전환된다. 머신 점검만 설치할 때는
`sys`를 사용한다. 기존 `config.env`의 `GCP_BOOT_NOTIFY`, `GCP_WATCH_DIRS`,
`GCP_WATCH_DIFF_MAX`도 인식하며 같은 파일에 두 이름이 있으면 `SYS_*` 값을 사용한다.

## 외부 설정 디렉터리

서비스와 직접 실행한 점검 스크립트는 파일별로 `/etc/isekai-stalker/config.env`,
`/etc/isekai-stalker/ibc.env`를 먼저 찾고, 없으면 스크립트와 같은 디렉터리를 확인한다.
`ibc.env`는 Hermes 점검에서만 필요하다. 서비스 실행 계정이 파일을 읽을 수 있어야 한다.

다른 디렉터리를 지정해서 실행할 때는 다음처럼 절대 경로를 전달한다.

```sh
ISEKAI_CONFIG_DIR=/srv/node-config ./check_xpla.sh --verbose
```

이 변수를 지정하면 해당 디렉터리에서만 찾는다. systemd에서는 서비스의
`[Service]` 드롭인에 `Environment=ISEKAI_CONFIG_DIR=/srv/node-config`를 설정할 수 있다.
Hermes의 기존 `IBC_ENV_FILE` 지정은 디렉터리 설정보다 우선한다.

## 1. 구성 파일

| 파일                  | 역할                                                                                                                                     |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `config.env.sample`   | 공통 설정 템플릿 (항목 설명 / required·optional / 기본값). git 에 올리는 파일. 복사해 `config.env` 로 사용                                |
| `config.env`          | 공통 설정(Slack Webhook, 임계값, RPC 엔드포인트, cooldown 등). **gitignored**. 모든 점검 스크립트가 `source` 하여 사용                    |
| `ibc.env.sample`      | hermes 전용 설정 템플릿. git 에 올리는 파일. 복사해 `ibc.env` 로 사용                                                                     |
| `ibc.env`             | hermes 전용 설정(채널 목록, hermes 바이너리/config 경로, pending 임계 등). **gitignored**. `check_hermes.sh` 가 추가로 `source` 한다       |
| `check_sys.sh`        | 머신 리소스 점검 (CPU / RAM / Swap / Disk) + 지정 디렉터리 직계 파일명 목록 변경 감시                                           |
| `check_xpla.sh`       | XPLA 체인 노드 (xplad daemon) 상태 점검 (systemd / RPC / catching\_up / 블록 높이 비교) + FCD/LCD total supply 변경 감시                 |
| `check_osmo.sh`       | osmosis 노드 상태 점검 (systemd / RPC / catching\_up / 블록 높이 비교)                                                                   |
| `check_hermes.sh`     | hermes IBC relayer pending packet 점검 (systemd / xpla 측 `query packet pending`)                                                        |
| `check_collector.sh`  | pm2 기반 XPLA collector 의 처리 블록이 체인 헤드를 잘 따라가는지 점검 (pm2 jlist + out log 파싱 + public RPC 비교)                       |
| `check_api.sh`        | pm2 cluster 기반 api 프로세스 점검 (pm2 instance 상태 + HTTP health probe)                                                               |
| `check_ubuntu.sh`     | Ubuntu/Debian 패키지 업데이트 점검 (`apt-check` 보안 업데이트 가용 여부 + `/var/run/reboot-required` 마커) — 정보성 알림                  |
| `check_dao2vote.sh`   | XPLA DAO 투표 마감 감시 (LCD VOTING_PERIOD 조회 + 지정 주소 미투표 시 마감 24h/6h/2h/1h 전 경고)                                         |

---

## 2. 사전 요구사항

- **OS**: Linux (Ubuntu/Debian 등). `/proc/stat`, `free`, `df`, `systemctl` 사용
- **의존 명령**: `curl`, `jq`, `awk`, `sed` (대부분 기본 설치)

```bash
sudo apt-get update && sudo apt-get install -y curl jq
```

- **Slack Incoming Webhook URL** 1개
  Slack App → Incoming Webhooks 에서 발급 (게시 채널 선택 포함)
- **실행 계정**(systemd `User=` 또는 cron 컬럼) 이 `STATE_DIR` (기본 `/var/lib/isekai-stalker`) 에 쓰기 가능해야 함
- **hermes 인스턴스 추가 요구**: `hermes` 바이너리가 `PATH` 또는 `HERMES_BINARY` 경로에 존재하고, 실행 계정이 `HERMES_CONFIG_DEFAULT` / `HERMES_CONFIG_OTHERS` 파일을 읽을 수 있어야 함 (기본 `~/.hermes/config.toml`, `~/.hermes/config.others.toml`)
- **ubuntu 인스턴스 추가 요구**: `update-notifier-common` 패키지 설치 (apt-check 제공). 없으면 `check_ubuntu.sh` 가 OK 처리하면서 안내만 출력
  ```bash
  sudo apt-get install -y update-notifier-common
  ```

---

## 3. 설치

```bash
# 1) 스크립트 디렉터리에 파일 배치
ls
# check_sys.sh  ...  config.env.sample  ibc.env.sample  README.md

# 2) 실운영 설정은 gitignored. 템플릿을 복사한 뒤 필수값을 채운다
cp config.env.sample config.env
cp ibc.env.sample ibc.env   # hermes 인스턴스만
# config.env 의 SLACK_WEBHOOK_URL, dao2vote 면 DAO2VOTE_VOTER_ADDRESS,
# hermes 면 ibc.env 의 HERMES_CHANNELS 를 채운다

# 3) 실행 권한 / 비밀 보호
chmod +x check_sys.sh check_xpla.sh check_osmo.sh check_hermes.sh
chmod go-rw config.env ibc.env

# 4) cooldown 상태 디렉터리 사전 생성 (선택)
sudo install -d -o "$(whoami)" -g "$(id -gn)" -m 755 /var/lib/isekai-stalker

# 5) 로그 디렉터리 (cron 등록 시)
sudo install -d -o "$(whoami)" -g "$(id -gn)" -m 755 /var/log/stalker
```

---

## 4. 설정 — `config.env`

실값은 gitignored `config.env` 에만 둡니다. 각 항목의 required/optional·기본값은 `config.env.sample` 주석과 아래 표를 보세요.

| 변수                          | 기본값                             | 설명                                                                                                     |
| ----------------------------- | ---------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `SLACK_WEBHOOK_URL`           | (필수)                             | Slack Incoming Webhook URL. **채널/봇이름/아이콘은 Webhook 생성 시 결정되며 페이로드로 오버라이드 불가** |
| `INSTANCE_NAME`               | `$(hostname)`                      | 알림 메시지에 표기될 노드 식별자                                                                         |
| `CPU_THRESHOLD`               | `90`                               | CPU 사용률(%) 임계                                                                                       |
| `RAM_THRESHOLD`               | `90`                               | RAM 사용률(%) 임계                                                                                       |
| `SWAP_THRESHOLD`              | `20`                               | Swap 사용률(%) 임계                                                                                      |
| `DISK_THRESHOLD`              | `85`                               | Disk 사용률(%) 임계                                                                                      |
| `DISK_MOUNTPOINTS`            | `""` (`/` 만)                      | 점검할 마운트 포인트(공백 구분). 비우면 `/` 만                                                           |
| `SYS_BOOT_NOTIFY`             | `1`                                | 재부팅 후 SSH 가능 정보 알림 (`1` = 켜기). `check-sys-boot.service` 가 `check_sys.sh --boot` 호출         |
| `SYS_WATCH_DIRS`              | `""` (생략)                        | 직계 파일·디렉터리 이름 감시 경로(공백 구분). 비우면 점검 안 함. 재귀하지 않음                            |
| `SYS_WATCH_DIFF_MAX`          | `40`                               | Slack 본문에 나열할 추가/삭제 파일명 최대 개수 (각각). 초과분은 `외 N개`                                 |
| `XPLAD_LOCAL_RPC`             | `http://localhost:26657`           | 로컬 xplad RPC                                                                                           |
| `XPLAD_PUBLIC_RPC`            | `https://dimension-rpc.xpla.dev`   | 비교용 public RPC. testnet 은 `https://cube-rpc.xpla.dev`                                                |
| `XPLAD_HEIGHT_DIFF_THRESHOLD` | `20`                               | xplad 로컬-퍼블릭 블록 높이 허용 차이                                                                    |
| `XPLAD_SERVICE`               | `xplad`                            | xplad systemd 서비스 이름. 빈 문자열이면 점검 생략                                                       |
| `XPLAD_SUPPLY_WATCH`          | `0`                                | XPLA total supply 변경 감시 (`1` = 켜기). 로컬 노드와 무관                                               |
| `XPLAD_SUPPLY_FCD_URL`        | FCD `xplasupply/total`             | FCD total supply (XPLA 단위). 값이 바뀌면 경고                                                           |
| `XPLAD_SUPPLY_LCD_URL`        | LCD `supply/by_denom?denom=axpla`  | LCD axpla supply. 값이 바뀌면 경고                                                                       |
| `OSMO_LOCAL_RPC`              | `http://localhost:26657`           | 로컬 osmosis RPC                                                                                         |
| `OSMO_PUBLIC_RPC`             | `https://rpc.osmosis.zone`         | 비교용 osmosis mainnet public RPC                                                                        |
| `OSMO_HEIGHT_DIFF_THRESHOLD`  | `40`                               | osmosis 로컬-퍼블릭 블록 높이 허용 차이                                                                  |
| `OSMO_SERVICE`                | `cosmovisor` (sample)              | osmosis systemd 서비스 이름. 빈 문자열이면 점검 생략                                                     |
| `COLLECTOR_PM2_NAME`          | `collector`                        | pm2 jlist 에서 찾을 collector 프로세스 이름                                                              |
| `COLLECTOR_HEIGHT_DIFF_THRESHOLD` | `30`                            | collector 처리 높이 vs XPLA public RPC 헤드 차이 임계 (블록)                                             |
| `COLLECTOR_LOG_TAIL_LINES`    | `1000`                             | pm2 out log 에서 최근 처리 블록 라인을 찾을 때 검색할 라인 수                                            |
| `COLLECTOR_RESTART_THRESHOLD` | `3`                                | 직전 점검 이후 재시작 N회 이상 발생 시 별도 알림                                                         |
| `COLLECTOR_PM2_TIMEOUT`       | `10`                               | `pm2 jlist` 호출 timeout(초). pm2 daemon hang 방어                                                       |
| `API_PM2_NAME`                | `api`                              | pm2 jlist 에서 찾을 api 프로세스 이름 (cluster 모드면 동일 이름 instance 가 여러 개)                     |
| `API_HEALTH_URL`              | `http://localhost:3070/hello`      | API health 점검에 사용할 HTTP endpoint                                                                   |
| `API_HEALTH_EXPECTED`         | `OK`                               | 정상 응답 본문 (trailing newline/CR 은 자동 제거 후 비교)                                                |
| `API_RESTART_THRESHOLD`       | `3`                                | 직전 점검 이후 모든 instance 재시작 합계 N회 이상이면 별도 알림                                          |
| `API_PM2_TIMEOUT`             | `10`                               | `pm2 jlist` 호출 timeout(초)                                                                             |
| `API_CURL_TIMEOUT`            | `${CURL_TIMEOUT}`                  | HTTP probe 전용 curl timeout(초). 미지정 시 `CURL_TIMEOUT` 사용                                          |
| `PM2_BIN`                     | `pm2`                              | pm2 바이너리 경로 (collector / api 공유). systemd 설치 시 `install.sh` 가 SVC_USER 의 nvm/npm-global 위치를 자동 탐지해 service 의 PATH 에 주입하므로 보통 미설정 유지. 탐지 실패 시 절대경로 명시 |
| `UBUNTU_APT_CHECK_BIN`        | `/usr/lib/update-notifier/apt-check` | apt-check 바이너리 경로 (`update-notifier-common` 패키지 제공). 없으면 점검 skip                       |
| `UBUNTU_REBOOT_REQUIRED_FILE` | `/var/run/reboot-required`         | 재부팅 필요 마커. 존재 시 별도 알림 (`ubuntu-reboot`)                                                    |
| `UBUNTU_REBOOT_PKGS_FILE`     | `/var/run/reboot-required.pkgs`    | 재부팅 영향 패키지 목록 (있으면 알림 본문에 포함)                                                        |
| `UBUNTU_ALERT_ON_TOTAL`       | `0`                                | `1` 이면 보안 0건이라도 일반 업데이트가 있으면 알림 (`ubuntu-updates`)                                   |
| `UBUNTU_ALERT_COOLDOWN`       | `86400`                            | Ubuntu 알림 전용 cooldown(초). 24h 기본 (보안 업데이트는 빈도가 낮으므로 길게)                           |
| `DAO2VOTE_LCD`                | `https://dimension-lcd.xpla.dev`   | 거버넌스 조회용 LCD. testnet 은 `https://cube-lcd.xpla.dev`                                              |
| `DAO2VOTE_VOTER_ADDRESS`      | (필수)                             | 투표 여부 확인 주소. 공백으로 여러 주소 지정 가능                                                        |
| `DAO2VOTE_THRESHOLDS_SEC`     | `86400 21600 7200 3600`            | 마감 임박 경고 임계(초). 기본 24h / 6h / 2h / 1h                                                         |
| `DAO2VOTE_PAGE_LIMIT`         | `20`                               | LCD 프로포절 조회 페이지 크기                                                                            |
| `DAO2VOTE_MAX_PAGES`          | `5`                                | 최대 페이지 수 (총 최대 `PAGE_LIMIT × MAX_PAGES` 건)                                                     |
| `DAO2VOTE_ALERT_COOLDOWN`     | `604800`                           | 프로포절×임계 알림 cooldown(초). 7일 기본 → 창당 사실상 1회                                              |
| `DAO2VOTE_EXPLORER_URL`       | `https://explorer.xpla.io/mainnet/gov/%s` | 알림 본문 탐색기 링크 템플릿 (`%s` = proposal_id). 빈 문자열이면 링크 생략                        |
| `CURL_TIMEOUT`                | `5`                                | curl 타임아웃(초). 공통                                                                                  |
| `ALERT_COOLDOWN`              | `1800`                             | 동일 종류 알림 재발송 최소 간격(초). `0` 이면 매번 발송                                                  |
| `STATE_DIR`                   | `/var/lib/isekai-stalker`          | cooldown 상태 파일 디렉터리. `PrivateTmp=true` 와 충돌하지 않도록 `/var/tmp/` 외부에 위치                |

> Slack 채널 / 봇 이름 / 아이콘을 바꾸고 싶다면 **Slack App** 측에서 변경해야 합니다.
> 채널 변경 = Incoming Webhook 재발급, 이름/아이콘 변경 = App > Basic Information > Display Information.

### 4-1. ibc relayer 인스턴스 전용 — `ibc.env`

ibc relayer 관련 설정은 `config.env` 가 아니라 별도의 `ibc.env` 에 위치합니다 (`ibc.env.sample` 을 복사). `check_hermes.sh` 가 `config.env` 다음에 추가로 `source` 합니다. `install.sh hermes` 가 자동으로 `/opt/isekai-stalker/ibc.env` 에 배치하고, xpla/osmo 인스턴스에는 복사되지 않습니다.

| 변수                          | 기본값                             | 설명                                                                                                                                 |
| ----------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `HERMES_BINARY`               | `hermes`                           | hermes 실행 바이너리 (절대 경로 또는 PATH 기반 이름)                                                                                 |
| `HERMES_CONFIG_DEFAULT`       | `$HOME/.hermes/config.toml`        | hermes 기본 config 경로 (`HERMES_CHANNELS` 의 `default` config_id 가 가리킴)                                                         |
| `HERMES_CONFIG_OTHERS`        | `$HOME/.hermes/config.others.toml` | hermes 보조 config 경로 (`HERMES_CHANNELS` 의 `others` config_id 가 가리킴)                                                          |
| `HERMES_SERVICE`              | `hermes`                           | hermes systemd 서비스 이름. 빈 문자열이면 systemd 상태 점검 생략                                                                     |
| `HERMES_PENDING_THRESHOLD`    | `0`                                | pending packet 알림 임계 (초과 시 알림). `0` = 1개라도 있으면 알림                                                                   |
| `HERMES_ALERT_COOLDOWN`       | `0`                                | hermes 전용 알림 cooldown(초). `0` = 매번 발송. 미설정 시 `ALERT_COOLDOWN`                                                            |
| `HERMES_CLEAR_TIMEOUT`        | `300`                              | `hermes clear packets` 타임아웃(초). `0` = 제한 없음                                                                                 |
| `HERMES_ALERT_EXCERPT_MAXLEN` | `1800`                             | 실패 Slack 메시지 최대 길이(문자). journal 은 전체                                                                                   |
| `HERMES_CHANNELS`             | (없음, sample 주석 예시)           | 점검할 채널 목록. `<name> <config_id> <chain> <port> <channel> <clear> [<peer_*>]`. `#` 줄은 무시                                     |

`IBC_ENV_FILE` 환경변수로 경로 오버라이드 가능 (기본: 스크립트와 같은 디렉터리의 `ibc.env`).

---

## 5. 수동 실행

```bash
# 정상 종료 시 "OK" 한 줄만 출력, 임계 초과 시 알림 + "alert sent / suppressed"
./check_sys.sh
./check_sys.sh --boot
./check_xpla.sh
./check_osmo.sh
./check_hermes.sh
./check_collector.sh
./check_api.sh
./check_ubuntu.sh
./check_dao2vote.sh

# 상세 메트릭까지 출력 (cron 디버깅용)
./check_sys.sh       --verbose
./check_sys.sh --boot --verbose
./check_xpla.sh      --verbose
./check_osmo.sh      --verbose
./check_hermes.sh    --verbose
./check_collector.sh --verbose
./check_api.sh       --verbose
./check_ubuntu.sh    --verbose
./check_dao2vote.sh  --verbose

# Cooldown 무시하고 1회 강제 발송 (테스트용)
ALERT_COOLDOWN=0 ./check_xpla.sh
ALERT_COOLDOWN=0 ./check_osmo.sh
ALERT_COOLDOWN=0 ./check_hermes.sh
ALERT_COOLDOWN=0 ./check_collector.sh
ALERT_COOLDOWN=0 ./check_api.sh
UBUNTU_ALERT_COOLDOWN=0 ./check_ubuntu.sh
DAO2VOTE_ALERT_COOLDOWN=0 ./check_dao2vote.sh

# 부팅 알림 1회 재발송 (boot_id 리셋)
rm -f /var/lib/isekai-stalker/last_boot_id
./check_sys.sh --boot --verbose
```

**출력 예 (verbose 없음)**
```
2026-06-12 14:16:02 OK
2026-06-12 14:16:03 alert sent (key=xplad-service)
2026-06-12 14:16:35 alert suppressed (key=xplad-service, 32s since last < cooldown 1800s)
```

**출력 예 (`--verbose`)**
```
2026-06-12 14:16:03 CPU=57.1% RAM=50.7% SWAP=15.8%
2026-06-12 14:16:03 DISK /=72%
2026-06-12 14:16:03 OK
```

---

## 6. 실행 주기 등록

운영 환경에서는 **systemd timer 사용을 권장**합니다. journald 통합 / 부팅 후 누락 실행 보충 / 실행 사용자 격리 / 작업 중첩 방지 / 의존성 표현 등의 이점이 cron 대비 명확합니다.

### 6-1. 권장 주기

| 스크립트             | 주기    | 근거                                                                                                              |
| -------------------- | ------- | ----------------------------------------------------------------------------------------------------------------- |
| `check_sys.sh`       | **5분** | 리소스 임계 초과는 보통 지속 이벤트. 1분은 일시 스파이크로 false-positive 증가                                    |
| `check_sys.sh --boot` | **부팅 1회** | `check-sys-boot.service`: `ssh.service` + `network-online` 이후. SSH 접속 가능 시점 알림                    |
| `check_xpla.sh`      | **1분** | XPLA 블록 ~5초/블록 + total supply 변경을 빨리 보기 위해 1분. public RPC/FCD/LCD 부담은 분당 수 회 수준          |
| `check_osmo.sh`      | **2분** | osmosis 블록 ~6초/블록. 동일한 이유로 2분 권장                                                                    |
| `check_hermes.sh`    | **5분** | IBC pending 은 1~2 블록 즉시 처리되는 게 정상. 5분 후에도 남아있으면 stuck 가능성 → 점검 부담도 낮음              |
| `check_collector.sh` | **3분** | XPLA 블록 ~5s × 임계 30블록 ≈ 2.5분. 3분 간격이면 한 주기 안에 임계 위반을 잡아낼 수 있음                         |
| `check_api.sh`       | **5분** | API 는 사용자 트래픽 경로 — 블록 점검보다 빠른 5분 주기가 적절. localhost HTTP probe 라 부담 거의 없음             |
| `check_ubuntu.sh`    | **6시간** | apt 캐시는 `apt-daily.timer` 가 매일 갱신. 보안 업데이트 가용 알림은 정보성이라 자주 돌릴 필요 없음               |
| `check_dao2vote.sh`  | **15분**  | 마감 1시간 임계를 놓치지 않도록 비교적 짧은 주기. LCD 조회로 부하 작음                                           |

1회 실행 비용: CPU 시간 < 0.1초, 메모리 < 15 MB, 외부 트래픽 < 2 KB. 1분 주기여도 부하는 무시할 수준이므로 결정 기준은 "false-positive 와 알림 피로도".

### 6-2. systemd timer 등록 (권장)

레포지토리의 `systemd/` 디렉터리에 unit 파일과 설치 헬퍼가 준비되어 있습니다.

```
systemd/
├── check-sys.service
├── check-sys.timer
├── check-sys-boot.service   ← 부팅 1회 (SSH 가능 Slack). timer 없음, WantedBy=multi-user.target
├── check-xpla.service
├── check-xpla.timer
├── check-osmo.service
├── check-osmo.timer
├── check-hermes.service
├── check-hermes.timer
├── check-collector.service
├── check-collector.timer
├── check-api.service
├── check-api.timer
├── check-ubuntu.service
├── check-ubuntu.timer
├── check-dao2vote.service
├── check-dao2vote.timer
├── show-checker.sh.skel   ← journal 추적 헬퍼 템플릿 (install.sh 가 placeholder 치환 후 ~/show-checker.sh 로 배치, .skel = skeleton; 직접 실행하지 않음)
├── install.sh             ← 일괄 설치 (배치 + enable --now)
└── uninstall.sh           ← 일괄 제거 (운영 데이터는 보존)
```

#### A) 빠른 설치 (권장)

`install.sh` 는 **한 개 이상의 노드 종류** 를 인자로 받습니다 (`xpla`, `osmo`, `hermes`, `collector`, `api`, `ubuntu`, `dao2vote`, `sys` 중 1개 이상, 중복은 자동 제거). `check-sys.timer` 와 `check-sys-boot.service` 는 어떤 경우에도 자동 활성화되고, 명시한 각 노드의 점검 timer 가 enable, 명시하지 않은 노드의 timer 는 (이전에 켜져있었다면) 자동 disable 됩니다. `sys` 단독으로 주면 `check-sys.timer` + `check-sys-boot.service` 만 활성화됩니다.

> **한 머신에서 다중 노드 점검** (예: 같은 호스트에 `xpla` 풀노드 + pm2 `collector` 가 함께 있는 케이스) 은 인자에 노드 타입을 나열하기만 하면 됩니다. 마지막에 실행한 명령이 "이 머신이 가져야 할 상태" 가 되어 reconcile 되므로, 노드를 추가/제거하려면 원하는 최종 상태를 다시 한 번 호출하세요.

```bash
# 단일: xpla 풀노드 인스턴스
sudo ./systemd/install.sh xpla

# 단일: osmo 풀노드 인스턴스
sudo ./systemd/install.sh osmo

# 단일: hermes 릴레이어 인스턴스
sudo ./systemd/install.sh hermes

# 단일: pm2 XPLA collector 인스턴스
sudo ./systemd/install.sh collector

# 단일: pm2 cluster api 인스턴스
sudo ./systemd/install.sh api

# 단일: 머신 리소스만 점검 (노드 점검 timer 는 모두 비활성화)
sudo ./systemd/install.sh sys

# 다중: xpla 풀노드 + collector 가 같은 머신에 있는 경우
sudo ./systemd/install.sh xpla collector

# 다중: xpla + Ubuntu 보안 업데이트 점검까지 (어떤 조합이든 가능)
sudo ./systemd/install.sh xpla ubuntu

# DAO 투표 마감 감시 (단독 또는 다른 타입과 조합)
sudo ./systemd/install.sh dao2vote
sudo ./systemd/install.sh xpla dao2vote

# 사용자/그룹 다른 환경
sudo SVC_USER=other-user SVC_GROUP=other-group ./systemd/install.sh xpla

# 도움말
./systemd/install.sh --help
```

> 재실행 시 reconcile 예시:
> - 처음에 `sudo ./install.sh xpla` 실행 → `xpla` 만 활성
> - 나중에 `sudo ./install.sh xpla collector` → `collector` 추가 활성
> - 다시 `sudo ./install.sh xpla` → `collector` 자동 disable, `xpla` 만 남음

설치 스크립트는 ① 스크립트를 `/opt/isekai-stalker` 에 배치하고, `config.env` 는 소스에 있으면 그것을·없으면 `config.env.sample` 에서 생성 (`hermes` 가 포함되어 있으면 `ibc.env` 도 동일 규칙으로 배치) ② `/var/lib/isekai-stalker`, `/var/log/stalker` 디렉터리 생성 ③ systemd unit 을 모두 `/etc/systemd/system` 에 복사 ④ `show-checker.sh.skel` 템플릿의 `__NODE_UNIT_FLAGS__` 자리를 활성 노드 점검 service 의 `-u` 플래그 목록으로 치환해 **`SVC_USER` 의 홈(`~zenaad/show-checker.sh`)** 에 `SVC_USER:SVC_GROUP` 소유 / `755` 로 배치 ⑤ `check-sys.timer` + `check-sys-boot.service` + 명시된 각 `check-<NODE_TYPE>.timer` 를 `enable --now`, 명시되지 않은 노드 timer 는 `disable --now` 로 reconcile. `collector` / `api` 포함 시 [init] 단계에서 SVC_USER 의 pm2 실제 위치를 자동 탐지하여 해당 service 의 `Environment="PATH=..."` 끝에 append.
대상 머신의 `/opt/isekai-stalker/config.env` / `ibc.env` 가 이미 존재하면 덮어쓰지 않고 보존합니다 (`.env.sample` 과 차이가 있으면 안내). sample 만으로 처음 생성한 경우 Webhook 등 `[required]` 값을 직접 채워야 합니다. 배치된 `~/show-checker.sh` 는 매번 새로 덮어씁니다 (`.skel` 템플릿에서 재생성). 옛 위치(`/opt/isekai-stalker/show-checker.sh`)에 잔재가 있으면 자동 제거합니다. 또한 rename(`xplad` → `xpla`) 이전 버전이 남긴 `check-xplad.{service,timer}` / `/opt/isekai-stalker/check_xplad.sh` 가 발견되면 disable + 제거합니다.

설치 후 journal 실시간 추적 (운영 계정으로 ssh 접속 후):

```bash
~/show-checker.sh
```

제거:
```bash
sudo ./systemd/uninstall.sh
```

#### B) 수동 설치

```bash
sudo install -d -m 755 /opt/isekai-stalker
sudo install -m 755 check_sys.sh check_xpla.sh check_osmo.sh check_hermes.sh /opt/isekai-stalker/
# 실운영 env 가 있으면 그것을, 없으면 sample 을 복사
sudo install -m 600 -o zenaad -g zenaad config.env /opt/isekai-stalker/ \
  || sudo install -m 600 -o zenaad -g zenaad config.env.sample /opt/isekai-stalker/config.env
# hermes 인스턴스만 추가로 ibc.env 배치
# sudo install -m 600 -o zenaad -g zenaad ibc.env /opt/isekai-stalker/ \
#   || sudo install -m 600 -o zenaad -g zenaad ibc.env.sample /opt/isekai-stalker/ibc.env
sudo install -d -o zenaad -g zenaad -m 755 /var/lib/isekai-stalker
sudo install -d -o zenaad -g zenaad -m 755 /var/log/stalker
sudo install -m 644 systemd/check-*.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable  --now check-sys.timer
sudo systemctl enable  --now check-sys-boot.service
# xpla 인스턴스라면
sudo systemctl enable  --now check-xpla.timer
sudo systemctl disable --now check-osmo.timer   2>/dev/null || true
sudo systemctl disable --now check-hermes.timer 2>/dev/null || true
# osmo 인스턴스라면
# sudo systemctl enable  --now check-osmo.timer
# sudo systemctl disable --now check-xpla.timer   2>/dev/null || true
# sudo systemctl disable --now check-hermes.timer 2>/dev/null || true
# hermes 인스턴스라면 (ibc.env 도 같이 배치되어야 함)
# sudo systemctl enable  --now check-hermes.timer
# sudo systemctl disable --now check-xpla.timer  2>/dev/null || true
# sudo systemctl disable --now check-osmo.timer 2>/dev/null || true
# sys 전용 인스턴스라면 (노드 점검 모두 비활성화)
# sudo systemctl disable --now check-xpla.timer   2>/dev/null || true
# sudo systemctl disable --now check-osmo.timer   2>/dev/null || true
# sudo systemctl disable --now check-hermes.timer 2>/dev/null || true
```

unit 파일 본문은 `systemd/` 디렉터리에 위치합니다. 필요 시 `User=`, `Group=`, `WorkingDirectory=`, `ExecStart=` 만 환경에 맞게 수정 후 `daemon-reload` 하세요.

#### C) 운영 명령

```bash
# 등록된 타이머 / 다음 발사 시각
systemctl list-timers --all | grep check-

# 강제 1회 실행 (테스트용)
sudo systemctl start check-xpla.service

# 상태 / 로그
systemctl status  check-xpla.service
journalctl -u     check-xpla.service -f
journalctl -u     check-sys.service  --since today

# 일시 정지 / 해제
sudo systemctl disable --now check-sys.timer
sudo systemctl enable  --now check-sys.timer
sudo systemctl disable --now check-sys-boot.service
sudo systemctl enable  --now check-sys-boot.service
```

#### D) `OnBootSec` vs `OnCalendar`

기본 unit 파일은 **`OnBootSec` + `OnUnitActiveSec`** 방식 — 이전 실행 종료 시점 기준이라 작업 중첩이 절대 없음.
**cron 스타일 시계 정렬** (00:00, 00:05, ... ) 이 필요하면 timer 파일의 `[Timer]` 섹션을 다음으로 교체:

```ini
# */5 * * * * 와 동등
OnCalendar=*:0/5
Persistent=true
AccuracySec=10s
```

### 6-3. cron 등록 (대안)

systemd 가 없는 환경(컨테이너 등) 이나 기존 cron 운영 흐름에 통합해야 할 경우에 사용.

인스턴스가 어떤 노드 타입인지에 따라 해당 노드의 라인만 남기세요.

```cron
# /etc/cron.d/isekai-stalker
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 모든 인스턴스 공통: 리소스 점검
*/5 * * * * zenaad /opt/isekai-stalker/check_sys.sh    >> /var/log/stalker/check_sys.log    2>&1

# xpla 노드 인스턴스에만
* * * * * zenaad /opt/isekai-stalker/check_xpla.sh     >> /var/log/stalker/check_xpla.log   2>&1

# osmo 노드 인스턴스에만 (xpla 라인과 같이 두지 말 것)
# */2 * * * * zenaad /opt/isekai-stalker/check_osmo.sh   >> /var/log/stalker/check_osmo.log   2>&1

# hermes 인스턴스에만
# */5 * * * * zenaad /opt/isekai-stalker/check_hermes.sh >> /var/log/stalker/check_hermes.log 2>&1
```

주의사항:
- 스크립트 절대 경로 사용. 경로에 공백이 있으면 따옴표 또는 escape (`\ `) 필요
- `logrotate` 등록 권장 (장기 누적 방지)
- cron 은 부팅 누락 실행 보충이 없음 — `Persistent=true` 가 필요하면 systemd 사용
- cron 은 작업이 길어지면 다음 실행이 겹칠 수 있음 — flock 필요시 `flock -n /tmp/check.lock <cmd>` 패턴 추가

---

## 7. 알림 종류와 Cooldown

알림은 종류(`key`)별로 독립적인 cooldown 을 가집니다. 한 종류가 cooldown 중이어도 다른 종류 문제는 즉시 알림됩니다.

| key                | 발생 조건                                                              | 발생 스크립트     |
| ------------------ | ---------------------------------------------------------------------- | ----------------- |
| `sys`              | CPU/RAM/Swap/Disk 임계 초과                                            | `check_sys.sh`    |
| `sys-booted`       | 재부팅 후 SSH 가능 (boot_id 당 1회, 쿨다운 없음)                       | `check_sys.sh --boot` |
| `sys-dirwatch`     | `SYS_WATCH_DIRS` 직계 파일명 목록 변경 (스냅샷 기준 1회, 쿨다운 없음) | `check_sys.sh`    |
| `xplad-service`    | `systemctl is-active xplad` 실패                                       | `check_xplad.sh`  |
| `xplad-rpc`        | 로컬 xplad RPC `/status` 응답 없음 / 파싱 실패                         | `check_xplad.sh`  |
| `xplad-status`     | xplad `catching_up=true` 또는 블록 높이 차이 초과                      | `check_xplad.sh`  |
| `xplad-public-rpc` | xplad public RPC `/status` 응답 없음 (외부 의존성, 로컬 노드는 정상)   | `check_xplad.sh`  |
| `xplad-supply`     | FCD/LCD XPLA total supply 가 직전 점검과 다름 (스냅샷 기준, 쿨다운 없음) | `check_xpla.sh` |
| `osmo-service`     | `systemctl is-active osmosisd` 실패                                    | `check_osmo.sh`   |
| `osmo-rpc`         | 로컬 osmosis RPC `/status` 응답 없음 / 파싱 실패                       | `check_osmo.sh`   |
| `osmo-status`      | osmosis `catching_up=true` 또는 블록 높이 차이 초과                    | `check_osmo.sh`   |
| `osmo-public-rpc`  | osmosis public RPC `/status` 응답 없음 (외부 의존성, 로컬 노드는 정상) | `check_osmo.sh`   |
| `hermes-binary`    | `hermes` 바이너리 미설치 / 실행 불가                                   | `check_hermes.sh` |
| `hermes-service`   | `systemctl is-active hermes` 실패                                      | `check_hermes.sh` |
| `hermes-query`     | 채널에 대한 `query packet pending` 실패 또는 config 파일 없음          | `check_hermes.sh` |
| `hermes-pending`   | 임의 채널에서 pending packet 수가 `HERMES_PENDING_THRESHOLD` 초과      | `check_hermes.sh` |
| `collector-pm2`        | `pm2` 미설치 / `pm2 jlist` 실패 / 대상 프로세스 미등록 / status != online   | `check_collector.sh` |
| `collector-log`        | pm2 out log 접근 불가 또는 처리 블록 패턴 미발견                            | `check_collector.sh` |
| `collector-public-rpc` | XPLA public RPC `/status` 응답 없음 (외부 의존성, exit 0 으로 OK 처리)      | `check_collector.sh` |
| `collector-lag`        | 처리 높이 vs public RPC 헤드 차이 > `COLLECTOR_HEIGHT_DIFF_THRESHOLD`       | `check_collector.sh` |
| `collector-restart`    | 직전 점검 이후 재시작 ≥ `COLLECTOR_RESTART_THRESHOLD` 회                    | `check_collector.sh` |
| `api-pm2`              | `pm2` 미설치 / `pm2 jlist` 실패 / 대상 프로세스 미등록 / 일부 instance ≠ online | `check_api.sh`       |
| `api-health`           | `API_HEALTH_URL` 응답 코드 ≠ 200 또는 본문이 `API_HEALTH_EXPECTED` 와 불일치 | `check_api.sh`       |
| `api-restart`          | 직전 점검 이후 모든 instance 재시작 합계 ≥ `API_RESTART_THRESHOLD` 회       | `check_api.sh`       |
| `ubuntu-security`      | `apt-check` 결과 `security > 0` (보안 업데이트 가용 — 정보성)               | `check_ubuntu.sh`    |
| `ubuntu-updates`       | 보안 0건이지만 일반 업데이트 존재 (`UBUNTU_ALERT_ON_TOTAL=1` 일 때만 — 정보성) | `check_ubuntu.sh`    |
| `ubuntu-reboot`        | `/var/run/reboot-required` 존재 (재부팅 필요 — 정보성)                      | `check_ubuntu.sh`    |
| `dao2vote-lcd`         | LCD 프로포절 조회 실패                                                      | `check_dao2vote.sh`  |
| `dao2vote-<id>-<Nh>`   | 프로포절 `#id` 마감 Nh 이내인데 `DAO2VOTE_VOTER_ADDRESS` 미투표 (예: `dao2vote-123-24h`) | `check_dao2vote.sh` |

상태 파일: `${STATE_DIR}/last_alert.<key>`
- 파일의 mtime 이 마지막 알림 시각
- 강제 재발송: `rm ${STATE_DIR}/last_alert.<key>` 후 다음 실행
- 부팅 알림 (`sys-booted`) 은 쿨다운이 아니라 `${STATE_DIR}/last_boot_id` 로 중복을 막는다. 강제 재발송: `rm ${STATE_DIR}/last_boot_id`

**Cooldown 동작 예** (`ALERT_COOLDOWN=1800`):
```
14:00:00  alert sent      (key=sys)
14:01:00  alert suppressed (key=sys, 60s since last < cooldown 1800s)
14:30:01  alert sent      (key=sys)   ← 1801초 경과로 재발송
```

---

## 8. Slack 메시지 포맷

```
🚨 *[xpla-node-01] 머신 리소스 임계치 초과*
현재 사용량: CPU=95.0%  RAM=92.0%  Swap=15.8%

• CPU: 95.0% (임계 90%)
• RAM: 92.0% (임계 90%)
```

```
✅ *[xpla-node-01] 머신 부팅 완료 — SSH 접속 가능*
• hostname: xpla-node-01
• boot time: 2026-08-16 02:01:03
• uptime: 18s
• kernel: 6.8.0-71-generic
```

```
⚠️ *[xpla-node-01] xplad 노드 상태 이상*
• local_height: 12345
• public_height: 12400
• latest_block_time: 2026-06-12T05:16:03.123456789Z
• voting_power: 1500000

• 블록 높이 차이 55 > 임계 20 (local=12345, public=12400)
```

```
🔥 *[xpla-node-01] xplad 서비스 비정상*
• systemd: xplad is not active
```

```
📨 *[hermes-relayer-01] hermes pending packets (총 7개)*
• osmosis-1 / channel-1634 — 3개 pending
• dimension_37-1 / channel-9 — 4개 pending
```

```
ℹ️ *[xpla-node-01] Ubuntu 보안 업데이트 가용*
• 보안 업데이트: 5건
• 전체 업데이트: 12건
(코드블록으로 패키지 목록: linux-generic, openssl, libssl3, curl, libcurl4 …)
• 적용: sudo apt update && sudo apt upgrade (또는 unattended-upgrades 자동 처리)
```

```
🔄 *[xpla-node-01] Ubuntu 재부팅 필요*
• marker: /var/run/reboot-required
(영향 패키지: linux-image-6.5.0-..., libc6 …)
• 재부팅: 운영 일정에 맞춰 sudo reboot
```

```
⚠️ *[xpla-node-01] DAO 투표 마감 임박 — 미투표*
• proposal: #123 — MsgUpdateParams
• voting_end: 2026-08-20T12:53:17Z
• 남은 시간: 5h 12m (임계 6h)
• 미투표 주소:
  • xpla1abc...
• explorer: https://explorer.xpla.io/mainnet/gov/123
```

---

## 9. 트러블슈팅

### `service inactive → alert sent`
머신에 `xplad` systemd 유닛이 없어서 발생하는 **정상 동작**입니다.
로컬에서 디버깅하려면 `config.env` 의 `XPLAD_SERVICE=""` 로 비우거나 일시적으로 다음과 같이 실행:
```bash
XPLAD_SERVICE="" ./check_xpla.sh --verbose
```

### cooldown 을 즉시 해제하고 싶어요
```bash
sudo rm /var/lib/isekai-stalker/last_alert.*
# 또는 특정 key 만
sudo rm /var/lib/isekai-stalker/last_alert.xplad-status
sudo rm /var/lib/isekai-stalker/last_alert.hermes-pending
```

### hermes 점검에서 `ibc.env 를 찾을 수 없습니다`
hermes 인스턴스에는 `config.env` 외에 `ibc.env` 도 필요합니다. `install.sh hermes` 가 자동으로 배치하지만, 수동 배포 시 누락될 수 있습니다.

```bash
ls /opt/isekai-stalker/ibc.env
# 없다면 소스의 ibc.env (gitignore) 또는 템플릿에서 복사
sudo install -m 600 -o zenaad -g zenaad ibc.env /opt/isekai-stalker/ \
  || sudo install -m 600 -o zenaad -g zenaad ibc.env.sample /opt/isekai-stalker/ibc.env
```

### hermes 점검에서 `cfg-missing` 오류
`HERMES_CONFIG_DEFAULT` / `HERMES_CONFIG_OTHERS` 경로가 서비스 실행 계정 입장에서 읽기 가능해야 합니다. systemd unit 의 `User=`(기본 `zenaad`) 가 `~/.hermes/config*.toml` 의 소유자/그룹과 일치하는지, `ProtectHome=read-only` 환경에서도 본인 홈은 read 가능한지 확인하세요.

```bash
sudo -u zenaad test -r ~zenaad/.hermes/config.toml && echo OK
sudo -u zenaad test -r ~zenaad/.hermes/config.others.toml && echo OK
```

### hermes JSON 파싱 실패
hermes 0.x 등 구버전은 `--json` 글로벌 옵션이 없습니다. 그 경우 스크립트는 자동으로 텍스트 출력 fallback 파서로 전환하며, `Sequence(N)` 또는 시퀀스 번호 라인을 카운트합니다. 잘못된 값이 보이면 `--verbose` 로 확인하세요.

```bash
HERMES_PENDING_THRESHOLD=999999 ./check_hermes.sh --verbose
```

### `check_ubuntu.sh` 가 "apt-check 미존재" 라고만 출력하고 끝남
`update-notifier-common` 패키지가 없는 환경입니다 (RHEL/CentOS, slim 컨테이너 등). Ubuntu/Debian 이라면 설치 후 다시 실행하세요.

```bash
sudo apt-get install -y update-notifier-common
```

`update-notifier-common` 을 설치할 수 없거나 Ubuntu/Debian 이 아니라면 이 노드 타입은 사용하지 마세요 — `install.sh` 인자에서 `ubuntu` 만 빼면 됩니다 (다른 점검은 그대로 동작).

### Ubuntu 보안 업데이트 알림이 24h 마다만 옵니다
의도된 동작입니다. `UBUNTU_ALERT_COOLDOWN` 기본값이 `86400` (24h) 이라 같은 보안 업데이트 풀이 24시간 안에 반복 알림되지 않습니다. 더 빠르게 받고 싶다면:

```bash
# 영구 변경
sudo sed -i 's/^UBUNTU_ALERT_COOLDOWN=.*/UBUNTU_ALERT_COOLDOWN=3600/' /opt/isekai-stalker/config.env

# 일회성 강제 발송 (cooldown 무시)
UBUNTU_ALERT_COOLDOWN=0 /opt/isekai-stalker/check_ubuntu.sh
```

### `check_dao2vote.sh` 가 `DAO2VOTE_VOTER_ADDRESS 미설정` 으로 즉시 종료
투표 확인할 주소는 필수입니다. `config.env` 에 설정하세요.

```bash
# /opt/isekai-stalker/config.env
DAO2VOTE_VOTER_ADDRESS="xpla1yourvalidatoroperatororaccount..."
# 여러 주소:
# DAO2VOTE_VOTER_ADDRESS="xpla1aaa... xpla1bbb..."
```

검증자라면 **operator 주소**가 아니라 실제 투표에 쓰는 **계정 주소**(delegator / voting account) 를 넣어야 합니다. 잘못된 주소면 LCD 가 에러를 반환하고 스크립트는 미투표로 간주합니다.

---

## 10. 동작 원리 요약

### `check_sys.sh`
1. `/proc/stat` 을 1초 간격 2회 샘플링하여 CPU 사용률 계산
2. `LC_ALL=C free` 출력을 `awk` 로 파싱하여 RAM / Swap 사용률
3. `DISK_MOUNTPOINTS` 의 각 경로에 대해 `df -P` 사용률
4. 임계 초과 항목이 있으면 한 번에 모아 Slack 알림 (key=`sys`)
5. `SYS_WATCH_DIRS` 가 있으면 각 경로의 직계 항목 이름(`ls -1A`)을 `$STATE_DIR/last_dirwatch.*` 와 비교. 첫 관측은 기준선만 저장. 이후 추가/삭제되면 `:warning:` 알림 (key=`sys-dirwatch`). Slack 성공 후에만 스냅샷 갱신. `ALERT_COOLDOWN` 없음. 내용은 비교하지 않으며 재귀하지 않음

`--boot` (`check-sys-boot.service`, 모든 인스턴스에서 부팅 1회):
1. `SYS_BOOT_NOTIFY=0` 이면 skip
2. `/proc/sys/kernel/random/boot_id` 를 `$STATE_DIR/last_boot_id` 와 비교. 같으면 skip
3. 다르면 `:white_check_mark:` 정보 알림 (key=`sys-booted`) 후 boot_id 기록. Slack 실패 시 파일을 쓰지 않아 systemd `Restart=on-failure` 가 재시도
4. `ALERT_COOLDOWN` 을 쓰지 않음. 짧은 간격 재부팅도 알린다
5. 인스턴스 내부에서 `sshd` + 네트워크가 뜬 시점이지, 외부 방화벽 개방 여부는 확인하지 않음

### `check_xpla.sh`
1. FCD `xplasupply/total` 과 LCD `supply/by_denom?denom=axpla` 를 `$STATE_DIR/last_xpla_supply` 와 비교 (로컬 노드와 무관, 노드가 죽어 있어도 실행). 첫 관측·한쪽만 성공한 경우는 기준선만 저장. 이후 값이 바뀌면 `:warning:` 알림 (key=`xplad-supply`). Slack 시도 후 스냅샷 갱신. `ALERT_COOLDOWN` 없음
2. `systemctl is-active "$XPLAD_SERVICE"` — 실패 시 즉시 알림 (key=`xplad-service`) 후 종료
3. `${XPLAD_LOCAL_RPC}/status` — 미응답/파싱 실패 시 알림 (key=`xplad-rpc`) 후 종료
4. `sync_info.catching_up == true` 또는 public RPC 와 높이 차이 > `XPLAD_HEIGHT_DIFF_THRESHOLD` → 알림 (key=`xplad-status`)
5. public RPC 미응답 시 별도 알림 (key=`xplad-public-rpc`)
6. 노드 이상 알림 본문에 `local_height`, `public_height`, `latest_block_time`, `voting_power` 포함

> 참고: 파일/CLI 식별자는 체인 이름 `xpla` 를 쓰지만, 환경변수 prefix (`XPLAD_*`) 와 cooldown 키 (`xplad-*`) 는 xplad daemon 바이너리를 가리키므로 그대로 유지됩니다.

### `check_osmo.sh`
`check_xpla.sh` 와 동일 패턴. 변수 prefix 만 `OSMO_*` 사용, cooldown key 는 `osmo-*` 사용.

### `check_hermes.sh`
1. `config.env` → `ibc.env` 순으로 `source` (`ibc.env` 누락 시 즉시 종료)
2. `command -v "$HERMES_BINARY"` — 미설치 시 즉시 알림 (key=`hermes-binary`) 후 종료
3. (옵션) `systemctl is-active "$HERMES_SERVICE"` — 실패 시 즉시 알림 (key=`hermes-service`) 후 종료
4. `HERMES_CHANNELS` 를 한 줄씩 파싱 (`<name> <config_id> <chain> <port> <channel> <clear>`). **쌍당 xpla 측(`dimension_37-1`) 한 줄만** 활성. 상대 체인 줄은 `#` 주석 참고용:
   - `name` = 연결 쌍 식별자 (예: `osmo-xpla`). 알림·로그에 표시
   - `config_id` = `default` → `HERMES_CONFIG_DEFAULT`
   - `config_id` = `others`  → `HERMES_CONFIG_OTHERS`
   - 그 외 → 절대 경로
   - `clear` = pending 조회 후 패킷이 있을 때 `hermes clear packets` 실행 여부 (`yes`/`true`/`1`/`on` → 실행)
5. 각 채널에 대해 `hermes --json --config <cfg> query packet pending ...` 실행. seq 목록을 `$STATE_DIR/hermes_pending.<name>.seq` 에 저장하고 **직전 주기와 교집합(연속 2회 관측)이 있을 때만** clear / Slack 후처리. 1차 관측은 로그만
6. `--json` 미지원 시 텍스트 Summary 출력 fallback
7. `clear=yes` 이고 연속 확인된 pending > `HERMES_PENDING_THRESHOLD` 이면 `hermes clear packets` 실행. **exit 0 이면 재조회 없이 Slack pending 알림 생략**
8. 연속 확인된 pending 만 한 번에 모아 알림 (key=`hermes-pending`)
9. 쿼리/clear 실패 (`cfg-missing`, `query-failed`, `clear-failed`) 는 별도 키 (`hermes-query`) 로 보고

### `check_collector.sh`
> systemd 설치 시 `install.sh` 가 SVC_USER 의 pm2 실제 위치 (`bash -lc 'command -v pm2'` → `~/.nvm/versions/node/*/bin` 스캔 → `~/.npm-global/bin` 등 표준 위치 순) 를 자동 탐지하여 `check-collector.service` 의 `Environment="PATH=..."` 에 추가합니다. 따라서 `PM2_BIN` 은 보통 명시할 필요가 없습니다. 탐지 실패 시에만 `config.env` 의 `PM2_BIN` 을 절대경로로 설정하세요.

1. `pm2 jlist` (JSON) 로 `COLLECTOR_PM2_NAME` 프로세스 entry 추출. `pm2` 가 PATH 에 없거나 daemon 미동작 / 프로세스 미등록 / status ≠ online 이면 즉시 알림 (key=`collector-pm2`) 후 종료
2. `.pm2_env.restart_time` 을 `$STATE_DIR/collector_restart.txt` 에 누적 저장. 직전 값보다 증가분이 `COLLECTOR_RESTART_THRESHOLD` 이상이면 별도 알림 (key=`collector-restart`)
3. `pm_out_log_path` 의 마지막 `COLLECTOR_LOG_TAIL_LINES` 줄에서 다음 패턴 추출:
   - 우선 `flow.loop.block| block height X / Y` → X = 처리 완료 높이, Y = 체인 최신 (collector 시점)
   - 없으면 `flow.loop.block| wait for height X <= Y` → X-1 = 마지막 처리, Y = 체인 최신
   - 둘 다 없으면 알림 (key=`collector-log`) 후 종료
4. `XPLAD_PUBLIC_RPC/status` 의 `latest_block_height` 와 처리 높이의 차이를 계산
   - 차이 > `COLLECTOR_HEIGHT_DIFF_THRESHOLD` → 알림 (key=`collector-lag`)
   - public RPC 미응답 시 별도 알림 (key=`collector-public-rpc`) 후 OK 종료 (외부 의존성, collector 자체는 정상으로 간주)

### `check_api.sh`
> `check_collector.sh` 와 동일한 pm2 자동 탐지 메커니즘이 적용됩니다. 같은 머신에서 collector / api 가 공존하면 동일 pm2 install 을 공유하므로 한 번만 탐지됩니다.

1. `pm2 jlist` (JSON) 로 `API_PM2_NAME` 으로 필터한 entry 배열을 추출. `pm2` 미설치 / daemon 미동작 / 미등록이면 즉시 알림 (key=`api-pm2`) 후 종료
   - cluster 모드에서는 동일 이름으로 N개 entry 가 있어 `[ .[] | select(.name == $name) ]` 로 모두 수집
   - 어느 instance 라도 `status ≠ online` 이면 알림 (key=`api-pm2`) — 알림 본문에 `id=<pm_id> status=... pid=... restarts=...` per-instance 요약 포함
2. 모든 instance 의 `.pm2_env.restart_time` 합계를 `$STATE_DIR/api_restart.txt` 에 누적 저장. 직전 값보다 증가분이 `API_RESTART_THRESHOLD` 이상이면 정보성 알림 (key=`api-restart`, exit_code 변경 없음)
3. `curl -sS -m $API_CURL_TIMEOUT -o body -w '%{http_code}' "$API_HEALTH_URL"` 로 HTTP probe:
   - 응답 코드 ≠ 200 → 알림 (key=`api-health`)
   - 본문 (trailing `\n`/`\r` 제거 후) ≠ `API_HEALTH_EXPECTED` → 알림 (key=`api-health`)
   - 본문이 큰 경우 알림에는 첫 200자만 포함

### `check_ubuntu.sh`
> apt 캐시(`/var/cache/apt`) 는 sudo 없이도 읽기 가능하고, 시스템의 `apt-daily.timer` 가 매일 갱신하므로 별도로 `apt update` 를 호출하지 않습니다. 점검 자체는 1초 이내로 끝납니다.

1. `UBUNTU_APT_CHECK_BIN` (`/usr/lib/update-notifier/apt-check`) 실행 — stderr 로 `total;security` 한 줄 출력. 미설치면 점검 skip 후 OK 종료
2. `security > 0` 이면 `:information_source:` 정보성 알림 (key=`ubuntu-security`):
   - `apt list --upgradable` 출력 중 `-security` 가 포함된 라인에서 패키지명만 추출 (최대 30개) 알림 본문에 첨부
   - exit 0 — 경고/장애 아님
3. `UBUNTU_ALERT_ON_TOTAL=1` 이고 `security == 0` 이지만 `total > 0` 이면 `ubuntu-updates` 정보성 알림
4. `/var/run/reboot-required` 가 존재하면 별도 알림 (key=`ubuntu-reboot`):
   - `/var/run/reboot-required.pkgs` 가 읽기 가능하면 영향 패키지 목록을 본문에 포함
5. cooldown 우선순위: `UBUNTU_ALERT_COOLDOWN` (기본 24h) → `ALERT_COOLDOWN` → 1800
   - 보안 업데이트 정보는 매번 보내면 노이즈가 되므로 cooldown 을 길게 잡는 것이 권장

### `check_dao2vote.sh`
> Cosmos SDK gov REST (`/cosmos/gov/v1beta1`) 를 LCD 로 조회합니다. RPC 보다 프로포절/투표 조회가 간단합니다.

1. `DAO2VOTE_VOTER_ADDRESS` 미설정 시 즉시 종료 (필수 설정)
2. `${DAO2VOTE_LCD}/cosmos/gov/v1beta1/proposals?proposal_status=2&pagination.reverse=true` 로 **VOTING_PERIOD** 프로포절만 최신순 조회 (페이지네이션, 최대 `DAO2VOTE_MAX_PAGES`)
3. 각 프로포절의 `voting_end_time` 으로 남은 시간 계산
4. 남은 시간 ≤ `DAO2VOTE_THRESHOLDS_SEC` 중 하나일 때만 vote 조회:
   - `GET .../proposals/{id}/votes/{voter}` — vote 객체 있으면 투표 완료, 없으면 미투표
   - 여러 주소 중 **하나라도** 미투표면 경고 대상
5. 미투표 + 임계 도달 시 `:warning:` 알림 (key=`dao2vote-<id>-<24h|6h|2h|1h>`)
   - 스크립트가 중간에 내려가 있었다면, 재기동 후 남은 시간에 해당하는 **모든** 임계를 한 번에 발송 (놓친 창 보정)
6. cooldown: `DAO2VOTE_ALERT_COOLDOWN` (기본 7일) → 프로포절×임계 당 사실상 1회

### Slack 전송 공통 (`send_slack`)
- 입력 메시지의 `\n` 등 escape 를 `printf '%b'` 로 실제 제어문자로 변환
- `jq -Rs '{text: .}'` 로 안전한 JSON 인코딩
- `{"text": "..."}` 단일 필드만 전송 (오버라이드 필드 제거)
- HTTP 200 / `ok` 응답 확인

### Cooldown (`notify`)
- `${STATE_DIR}/last_alert.<key>` 파일의 mtime 을 마지막 알림 시각으로 사용 (`date -r`)
- 현재 시각과의 차이가 `ALERT_COOLDOWN` 미만이면 **suppressed**, 이상이면 **sent** 후 `touch`

---

## 11. 빠른 점검 체크리스트

배포 직후 한 번 돌려보세요.

```bash
# 의존성
which curl jq awk sed                 # 모두 있어야 함
systemctl is-active xplad             # active (xpla 운영 시)
systemctl is-active osmosisd          # active (osmosis 운영 시)
systemctl is-active hermes            # active (hermes 운영 시)

# RPC — xplad
curl -sS "$XPLAD_LOCAL_RPC/status"  | jq .result.sync_info.latest_block_height
curl -sS "$XPLAD_PUBLIC_RPC/status" | jq .result.sync_info.latest_block_height
# RPC — osmosis
curl -sS "$OSMO_LOCAL_RPC/status"   | jq .result.sync_info.latest_block_height
curl -sS "$OSMO_PUBLIC_RPC/status"  | jq .result.sync_info.latest_block_height
# hermes — 단일 채널 동작 확인 (xpla 측 endpoint, 양방향)
hermes --json query packet pending \
  --chain dimension_37-1 --port transfer --channel channel-9 | tail -n1 | jq .

# Slack Webhook
curl -X POST -H 'Content-type: application/json' \
  --data '{"text":"hello from isekai-stalker"}' \
  "$(grep '^SLACK_WEBHOOK_URL' config.env | cut -d'"' -f2)"

# api — health endpoint 단발 확인 (api 운영 시)
curl -sS -w '\nHTTP=%{http_code}\n' "$API_HEALTH_URL"

# 스크립트
./check_sys.sh       --verbose
./check_sys.sh --boot --verbose
./check_xpla.sh      --verbose
./check_osmo.sh      --verbose
./check_hermes.sh    --verbose
./check_collector.sh --verbose
./check_api.sh       --verbose
./check_ubuntu.sh    --verbose
./check_dao2vote.sh  --verbose

# Ubuntu — apt-check 단독 동작 확인 (ubuntu 운영 시)
/usr/lib/update-notifier/apt-check 2>&1     # "<total>;<security>" 출력 기대
ls /var/run/reboot-required 2>/dev/null     # 재부팅 필요 마커 존재 여부

# dao2vote — LCD 프로포절 / 투표 단발 확인
curl -sS "$DAO2VOTE_LCD/cosmos/gov/v1beta1/proposals?proposal_status=2&pagination.limit=5&pagination.reverse=true" \
  | jq '.proposals[] | {id: .proposal_id, end: .voting_end_time, status}'
# (주소 설정 후) curl -sS "$DAO2VOTE_LCD/cosmos/gov/v1beta1/proposals/<id>/votes/$DAO2VOTE_VOTER_ADDRESS" | jq .

# Cooldown 상태
ls -la /var/lib/isekai-stalker/

# systemd timer 등록 후 검증
systemctl list-timers --all | grep check-
journalctl -u check-sys.service -u check-sys-boot.service -u check-xpla.service -u check-osmo.service -u check-hermes.service -u check-collector.service -u check-api.service -u check-ubuntu.service -u check-dao2vote.service --since "10 minutes ago"
```
