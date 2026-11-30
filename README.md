# Linux 서버 운영 미션 — 요구사항 수행 내역서

Nov 26, 2026 · @김정현

## 0. 수행 환경

모든 작업은 Windows의 WSL2 위 Ubuntu 26.04 LTS에서 VS Code(WSL 연결)로 수행했다. 과제 조건의 "Ubuntu 22.04 LTS 또는 동등 리눅스 환경"에 해당하며, systemd가 PID 1로 동작하는 것을 확인했다(`ps -p 1 -o comm=` → `systemd`).

| 항목 | 값 |
| --- | --- |
| OS | Ubuntu 26.04 LTS, Linux 6.18.58.1-microsoft-standard-WSL2 x86\_64 |
| 작업 계정 | `user` (sudo 그룹, 환경 구성 전용) |
| 앱 실행 계정 | `agent-admin` (일반 계정, root 실행 금지 준수) |
| 제공 앱 | `agent-app-linux-x86` (PyInstaller로 묶인 Python 3.10 실행 파일) |
| AGENT\_HOME | `/home/agent-admin/agent-app` |
| 로그 디렉토리 | `/var/log/agent-app` |
| 방화벽 | UFW |

제공 앱은 `agent_app.py` 스크립트가 아니라 단일 실행 파일이므로 `python3`가 아닌 `./agent-app-linux-x86`으로 실행했고, monitor.sh의 프로세스 점검도 이 파일명을 기준으로 한다.

## 1. SSH 포트 변경 및 Root 원격 접속 차단

SSH는 20022 포트에서만 접속을 받고, root 원격 로그인은 거부된다. 기존 22번은 `Connection refused`, root는 `Permission denied`를 확인했다.

```bash
sudo apt install -y openssh-server
sudo cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak            # 원본 백업
sudo sed -i -E 's/^#?Port .*/Port 20022/' /etc/ssh/sshd_config
sudo sed -i -E 's/^#?PermitRootLogin .*/PermitRootLogin no/' /etc/ssh/sshd_config
sudo sshd -t                                                      # 문법 검사

# Ubuntu 22.10+ 는 ssh.socket(systemd)이 포트를 대신 여는 방식
# → sshd가 sshd_config의 Port로 직접 LISTEN 하도록 전환
sudo systemctl disable --now ssh.socket
sudo systemctl enable --now ssh.service
sudo systemctl restart ssh.service
```

확인 결과

```text
$ grep -nE "^Port|^PermitRootLogin" /etc/ssh/sshd_config
35:Port 20022
54:PermitRootLogin no

$ sudo sshd -T | grep -E "^port|^permitrootlogin"
port 20022
permitrootlogin no

$ sudo ss -tulnp | grep sshd
tcp LISTEN 0 128    0.0.0.0:20022  0.0.0.0:*  users:(("sshd",pid=5636,fd=6))
tcp LISTEN 0 128       [::]:20022     [::]:*  users:(("sshd",pid=5636,fd=7))
```

| 접속 테스트 | 결과 |
| --- | --- |
| `ssh -p 20022 agent-admin@localhost` | 로그인 성공 (Welcome to Ubuntu 26.04 LTS) |
| `ssh -p 22 agent-admin@localhost` | `Connection refused` |
| `ssh -p 20022 root@localhost` | `Permission denied, please try again.` |

트러블슈팅: Ubuntu 26.04는 `ssh.socket`이 기본 22번을 열어 두기 때문에, `sshd_config`만 고치고 재시작하면 20022가 열리지 않는다. socket을 끄고 `ssh.service`를 직접 사용해 `ss`에서 `sshd` 프로세스가 20022를 LISTEN하는 것을 확인했다.

## 2. 방화벽 (UFW)

UFW를 활성화하고, 인바운드는 기본 차단한 뒤 20022/tcp(SSH)와 15034/tcp(APP)만 허용했다.

```bash
sudo apt install -y ufw
sudo ufw default deny incoming     # 허용 목록에 없는 외부 접속은 모두 차단
sudo ufw default allow outgoing    # 서버 → 외부 연결(apt 등)은 허용
sudo ufw allow 20022/tcp
sudo ufw allow 15034/tcp
sudo ufw enable
```

확인 결과

```text
$ sudo ufw status verbose
Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), disabled (routed)
New profiles: skip

To                         Action      From
--                         ------      ----
20022/tcp                  ALLOW IN    Anywhere
15034/tcp                  ALLOW IN    Anywhere
20022/tcp (v6)             ALLOW IN    Anywhere (v6)
15034/tcp (v6)             ALLOW IN    Anywhere (v6)
```

`(v6)` 규칙은 같은 포트의 IPv6 버전이다. 허용 규칙은 두 포트 외에 없다.

## 3. 계정 및 그룹

역할별 계정 3개와 권한용 그룹 2개를 만들었다. agent-test는 agent-core에서 제외해 보안 디렉토리에 접근할 수 없다.

| 계정 | 역할 | agent-common | agent-core |
| --- | --- | --- | --- |
| agent-admin | 운영/관리, 앱·cron 실행자 | O | O |
| agent-dev | 개발/운영, monitor.sh 작성자 | O | O |
| agent-test | QA/테스트 | O | X |

```bash
sudo groupadd agent-common
sudo groupadd agent-core

sudo useradd -m -s /bin/bash agent-admin
sudo useradd -m -s /bin/bash agent-dev
sudo useradd -m -s /bin/bash agent-test
sudo passwd agent-admin; sudo passwd agent-dev; sudo passwd agent-test

sudo usermod -aG agent-common,agent-core agent-admin
sudo usermod -aG agent-common,agent-core agent-dev
sudo usermod -aG agent-common            agent-test
```

확인 결과

```text
$ id agent-admin
uid=1001(agent-admin) gid=1004(agent-admin) groups=1004(agent-admin),1002(agent-common),1003(agent-core)
$ id agent-dev
uid=1002(agent-dev) gid=1005(agent-dev) groups=1005(agent-dev),1002(agent-common),1003(agent-core)
$ id agent-test
uid=1003(agent-test) gid=1006(agent-test) groups=1006(agent-test),1002(agent-common)
```

생성한 계정은 sudo 그룹에 넣지 않았다. 앱 실행과 관제에는 root 권한이 필요 없기 때문이다(최소 권한 원칙).

## 4. 디렉토리 구조와 권한(ACL)

공유 디렉토리(upload\_files)는 agent-common, 보안 디렉토리(api\_keys, /var/log/agent-app)는 agent-core만 읽고 쓸 수 있다. 기타 사용자 권한은 모두 0이다.

| 경로 | 소유자:그룹 | 권한 | ACL | 접근 가능 |
| --- | --- | --- | --- | --- |
| `/home/agent-admin` | agent-admin:agent-admin | 750 (기본) | `g:agent-common:x` | common은 통과만(목록 조회 불가) |
| `$AGENT_HOME` | agent-admin:agent-common | 750 | - | common |
| `$AGENT_HOME/upload_files` | agent-admin:agent-common | 2770 | `g:agent-common:rwx` + default | common R/W |
| `$AGENT_HOME/api_keys` | agent-admin:agent-core | 2770 | `g:agent-core:rwx` + default | core R/W |
| `$AGENT_HOME/bin` | agent-dev:agent-core | 750 | - | dev 수정, core 실행 |
| `/var/log/agent-app` | agent-admin:agent-core | 2770 | `g:agent-core:rwx` + default | core R/W |

```bash
sudo apt install -y acl
sudo mkdir -p /home/agent-admin/agent-app/{upload_files,api_keys,bin} /var/log/agent-app

# admin 홈은 기본 750이라 dev/test가 통과할 수 없음 → common에게 x만 추가
sudo setfacl -m g:agent-common:x /home/agent-admin

sudo chown agent-admin:agent-common /home/agent-admin/agent-app
sudo chmod 750 /home/agent-admin/agent-app

sudo chown agent-admin:agent-common /home/agent-admin/agent-app/upload_files
sudo chmod 2770 /home/agent-admin/agent-app/upload_files
sudo setfacl -m g:agent-common:rwx -d -m g:agent-common:rwx /home/agent-admin/agent-app/upload_files

sudo chown agent-admin:agent-core /home/agent-admin/agent-app/api_keys
sudo chmod 2770 /home/agent-admin/agent-app/api_keys
sudo setfacl -m g:agent-core:rwx -d -m g:agent-core:rwx /home/agent-admin/agent-app/api_keys

sudo chown agent-admin:agent-core /var/log/agent-app
sudo chmod 2770 /var/log/agent-app
sudo setfacl -m g:agent-core:rwx -d -m g:agent-core:rwx /var/log/agent-app

sudo chown agent-dev:agent-core /home/agent-admin/agent-app/bin
sudo chmod 750 /home/agent-admin/agent-app/bin
```

설계 이유

- setgid(2770의 2): 디렉토리 안에 새로 만든 파일이 디렉토리의 그룹을 물려받는다.
- default ACL(`-d`): 계정마다 umask가 달라도, 앞으로 생길 파일에 그룹 rw가 유지된다.
- 홈 디렉토리 ACL: 기본 권한의 그룹 슬롯은 admin 개인 그룹이 차지한다. 그룹을 바꾸거나 기타에 x를 열면 필요 이상으로 열리므로, ACL로 agent-common에만 통과(x)를 추가했다.

확인 결과

```text
$ sudo ls -l /home/agent-admin/agent-app/
-rwxr-x---  1 agent-admin agent-core   6498144 Nov 24 16:49 agent-app-linux-x86
drwxrws---+ 2 agent-admin agent-core      4096 Nov 24 15:55 api_keys
drwxr-x---  2 agent-dev   agent-core      4096 Nov 24 15:55 bin
drwxrws---+ 2 agent-admin agent-common    4096 Nov 24 15:55 upload_files
```

그룹 자리의 `s`는 setgid, 끝의 `+`는 ACL이 적용됐다는 표시다.

ACL 및 접근 테스트 (2026-11-30)

```text
$ sudo getfacl /home/agent-admin /home/agent-admin/agent-app/upload_files /home/agent-admin/agent-app/api_keys /var/log/agent-app
# file: home/agent-admin
# owner: agent-admin
# group: agent-admin
user::rwx
group::r-x
group:agent-common:--x
mask::r-x
other::---

# file: home/agent-admin/agent-app/upload_files
# owner: agent-admin
# group: agent-common
# flags: -s-
user::rwx
group::rwx
group:agent-common:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-common:rwx
default:mask::rwx
default:other::---

# file: home/agent-admin/agent-app/api_keys
# owner: agent-admin
# group: agent-core
# flags: -s-
user::rwx
group::rwx
group:agent-core:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-core:rwx
default:mask::rwx
default:other::---

# file: var/log/agent-app
# owner: agent-admin
# group: agent-core
# flags: -s-
user::rwx
group::rwx
group:agent-core:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-core:rwx
default:mask::rwx
default:other::---

$ sudo ls -ld /var/log/agent-app
drwxrws---+ 2 agent-admin agent-core 4096 Nov 26 16:21 /var/log/agent-app

$ sudo -u agent-test ls /home/agent-admin/agent-app/api_keys
ls: cannot open directory '/home/agent-admin/agent-app/api_keys': Permission denied

$ sudo -u agent-test touch /home/agent-admin/agent-app/upload_files/test.txt && echo "upload OK"
upload OK
```

agent-test는 공유 디렉토리에는 파일을 만들 수 있지만 보안 디렉토리는 목록조차 볼 수 없다. user 계정에서 `sudo ls -ld /home/agent-admin/agent-app/*`를 실행하면 `*`를 sudo가 아닌 user 쉘이 먼저 펼치는데, user는 admin 홈에 들어갈 수 없어 실패한다. 이 역시 권한이 의도대로 막혀 있다는 표시다.

## 5. 앱 실행 환경 (환경 변수, 키 파일, 실행)

agent-admin 계정으로 앱을 실행해 Boot Sequence 5단계가 모두 `[OK]`, 마지막에 `Agent READY`가 출력됐고, `0.0.0.0:15034`가 LISTEN 상태가 됐다. 과제 문서와 실제 앱의 기대값이 다른 부분 2건을 Boot 로그로 찾아 맞추었다.

### 앱 파일 배치

```bash
mkdir -p ~/tmp-agent && cd ~/tmp-agent
unzip -o /mnt/c/Users/user/Downloads/agent-app.zip       # 임시 폴더에서 압축 해제
sudo cp agent-app-linux-x86 /home/agent-admin/agent-app/  # x86 바이너리만 배치
sudo chown agent-admin:agent-core /home/agent-admin/agent-app/agent-app-linux-x86
sudo chmod 750 /home/agent-admin/agent-app/agent-app-linux-x86
rm -r ~/tmp-agent
```

### 환경 변수 (agent-admin의 \~/.bashrc)

```bash
export AGENT_HOME=/home/agent-admin/agent-app
export AGENT_PORT=15034
export AGENT_UPLOAD_DIR=$AGENT_HOME/upload_files
export AGENT_KEY_PATH=$AGENT_HOME/api_keys      # 앱 요구에 따라 디렉터리 경로로 설정
export AGENT_LOG_DIR=/var/log/agent-app
```

환경 변수는 계정별 `.bashrc`에 저장되므로, 앱을 실행하는 agent-admin의 `.bashrc`에 등록했다. 확인은 `env | grep AGENT`로 한다.

### 키 파일

```bash
echo "agent_api_key_test" > $AGENT_KEY_PATH/t_secret.key
chmod 640 $AGENT_KEY_PATH/t_secret.key
ln -s t_secret.key $AGENT_KEY_PATH/secret.key    # 앱이 찾는 이름으로 링크
```

키 값은 환경 변수에 직접 넣지 않고 파일로 두어, api\_keys 디렉토리 권한(agent-core 전용)으로 보호한다.

### 트러블슈팅

| 시도 | Boot 로그 | 원인 | 조치 |
| --- | --- | --- | --- |
| 1 | `[2/5] ... [FAIL] Key Path Mismatch. Expected: /home/agent-admin/agent-app/api_keys` | 앱은 `AGENT_KEY_PATH`를 파일이 아닌 디렉토리로 기대 | `AGENT_KEY_PATH=$AGENT_HOME/api_keys`로 수정 |
| 2 | `[3/5] ... [FAIL] Missing File: secret.key` | 앱은 `t_secret.key`가 아닌 `secret.key`를 찾음 | `secret.key -> t_secret.key` 심볼릭 링크 생성 |
| 3 | 5단계 모두 `[OK]`, `Agent READY` | - | - |

### 실행 결과

```text
agent-admin@messiah:~/agent-app$ ./agent-app-linux-x86
>>> Starting Agent Boot Sequence...
[1/5] Checking User Account               [OK]
   ... Running as service user 'agent-admin' (uid=1001)
[2/5] Verifying Environment Variables     [OK]
   ... All required Envs correct
[3/5] Checking Required Files             [OK]
   ... Verified 'secret.key' with correct key string.
[4/5] Checking Port Availability          [OK]
   ... Port 15034 is available.
[5/5] Verifying Log Permission            [OK]
   ... Log directory is writable: /var/log/agent-app
------------------------------------------------------------
All Boot Checks Passed!
Agent READY

$ ss -tulnp | grep 15034
tcp LISTEN 0 1  0.0.0.0:15034  0.0.0.0:*  users:(("agent-app-linux",pid=3259,fd=4))

$ pgrep -a agent-app
3254 ./agent-app-linux-x86
3259 ./agent-app-linux-x86
```

PyInstaller 실행 파일이라 프로세스가 2개(부트로더 3254, 실제 앱 3259) 뜬다. 포트를 연 것은 실제 앱(3259)이다. 앱은 기동 후 CPU와 메모리 부하를 주기적으로 올렸다 내리며(0 → 256MB/Lv10 → 0), 운영 중에는 `nohup ./agent-app-linux-x86 > ~/agent-app.out 2>&1 &`로 백그라운드 실행했다.

## 6. 시스템 관제 스크립트 (monitor.sh)

monitor.sh는 프로세스와 포트가 비정상이면 `exit 1`로 종료하고, 방화벽·자원 임계값은 `[WARNING]`만 출력한 뒤 지정 형식으로 monitor.log에 한 줄씩 기록한다. Bash와 기본 리눅스 명령(pgrep, ss, free, df, awk)만 사용했다.

### 설치

```bash
# ~/monitor.sh 작성(줄바꿈 LF) 후, 소유자·그룹·권한을 지정해 설치
sudo install -o agent-dev -g agent-core -m 750 ~/monitor.sh /home/agent-admin/agent-app/bin/monitor.sh
sudo ls -l /home/agent-admin/agent-app/bin/     # -rwxr-x--- agent-dev agent-core monitor.sh
```

### 기능 구성

| 구간 | 내용 | 비정상 시 |
| --- | --- | --- |
| Health Check | `pgrep -n -f agent-app-linux-x86`로 실제 앱 PID, `ss -tln`으로 15034 LISTEN 확인 | `[ERROR]` 출력 후 `exit 1` |
| 방화벽 점검 | `/etc/ufw/ufw.conf`의 `ENABLED=yes` 확인 (`ufw status`는 root 전용이라 cron의 일반 계정에서 실패) | `[WARNING]`, 계속 진행 |
| 자원 수집 | CPU: `/proc/stat` 1초 간격 2회 측정 / MEM: `free` used÷total / DISK: `df -P /` Use% | - |
| 임계값 경고 | CPU > 20%, MEM > 10%, DISK > 80% | `[WARNING]`, 계속 진행 |
| 로그 기록 | `[YYYY-MM-DD HH:MM:SS] PID:... CPU:..% MEM:..% DISK_USED:..%` | - |
| 로그 용량 관리 | 10MB 초과 시 `.1.gz`로 압축·회전, 현재 1개 + 압축본 9개 = 최대 10개 유지 | - |

cron은 `.bashrc`를 읽지 않으므로 스크립트 안에서 `${AGENT_HOME:-/home/agent-admin/agent-app}`처럼 기본값을 지정했다.

### 실행 결과 (agent-admin)

```text
agent-admin@messiah:~$ $AGENT_HOME/bin/monitor.sh; echo "exit code: $?"
====== SYSTEM MONITOR RESULT ======
[HEALTH CHECK]
Process : agent-app-linux-x86 running (PID: 14789) ... [OK]
Port    : TCP 15034 LISTEN ... [OK]

[FIREWALL CHECK]
Firewall: UFW active ... [OK]

[RESOURCE MONITORING]
CPU Usage  : 1.5%
MEM Usage  : 14.6%
DISK Used  : 1%
[WARNING] MEM threshold exceeded (14.6% > 10%)

[INFO] Log appended: /var/log/agent-app/monitor.log
exit code: 0
```

트러블슈팅: 초기 버전은 방화벽을 `ufw.conf`와 `systemctl is-active ufw` 둘 다로 판단했다. UFW는 `ufw enable`로 켜져 있었지만, 설치 직후에는 부팅 시 실행되는 `ufw.service`가 active로 잡히지 않아(부팅 시 실행되는 서비스라 설치 직후에는 아직 돌지 않은 것으로 추정) `[WARNING]`이 잘못 출력됐다. `ufw.conf`의 `ENABLED=yes`만으로 판단하도록 수정했다.

수정본을 재설치한 뒤(2026-11-30) 방화벽은 `[OK]`로 정상 판정되고, MEM 14.6%가 기준 10%를 넘어 `[WARNING]`만 출력된 뒤 `exit code: 0`으로 종료되는 것을 확인했다. CPU는 WSL의 여러 코어 전체 기준이라 앱이 코어 하나를 점유해도 20% 아래로 측정됐다.

## 7. cron 자동 실행

agent-admin의 crontab에 monitor.sh를 매분 실행하도록 등록했다. 2026-11-30 15:13:34에 114줄이던 monitor.log가 2분 뒤 117줄이 됐고, 새 줄은 매분 자동으로 기록됐다.

```bash
systemctl is-active cron                 # cron 서비스 동작 확인
sudo -iu agent-admin
crontab -e
# 추가한 줄 (분 시 일 월 요일 = 매분)
* * * * * /home/agent-admin/agent-app/bin/monitor.sh >> /home/agent-admin/monitor_cron.out 2>&1
```

화면 출력(`[OK]`, `[WARNING]`)은 `monitor_cron.out`에 따로 쌓아 문제 발생 시 원인 추적에 쓴다. 관제 로그는 스크립트가 monitor.log에 기록한다.

확인 결과

```text
agent-admin@messiah:~$ crontab -l
# (기본 안내 주석 생략)
# m h  dom mon dow   command
* * * * * /home/agent-admin/agent-app/bin/monitor.sh >> /home/agent-admin/monitor_cron.out 2>&1

agent-admin@messiah:~$ wc -l /var/log/agent-app/monitor.log; date
114 /var/log/agent-app/monitor.log
Mon Nov 30 15:13:34 KST 2026
agent-admin@messiah:~$ sleep 120
agent-admin@messiah:~$ wc -l /var/log/agent-app/monitor.log
117 /var/log/agent-app/monitor.log
agent-admin@messiah:~$ tail -n 5 /var/log/agent-app/monitor.log
[2026-11-30 15:13:02] PID:14789 CPU:2.9% MEM:14.6% DISK_USED:1%
[2026-11-30 15:13:24] PID:14789 CPU:1.5% MEM:14.6% DISK_USED:1%
[2026-11-30 15:14:03] PID:14789 CPU:2.3% MEM:14.6% DISK_USED:1%
[2026-11-30 15:15:02] PID:14789 CPU:1.9% MEM:14.4% DISK_USED:1%
[2026-11-30 15:16:02] PID:14789 CPU:2.2% MEM:14.4% DISK_USED:1%
```

15:13:24 줄은 수동 실행, 나머지는 cron 자동 실행이다. 매분 2\~3초에 찍힌 것은 CPU 측정을 위해 1초 대기하기 때문이다. 로그 용량은 monitor.sh 내부 로직으로 관리한다(10MB 초과 시 gzip 압축 후 회전, 최대 10개 파일). 앱은 2026-11-26 16:23에 nohup으로 재실행해 PID가 14789로 바뀌었다(`pgrep -a agent-app` → 14784, 14789).

## 8. 필수 증거 자료 체크리스트

8항목 모두 증거를 갖추었고, 2026-11-30에 전 항목을 다시 실행해 확인했다.

| # | 항목 | 증거 | 섹션 |
| --- | --- | --- | --- |
| 1 | SSH 포트 20022, Root 원격 접속 차단 | `sshd_config` grep, `sshd -T`, `ss`(sshd 20022), 접속 테스트 3건 | 1 |
| 2 | UFW 활성화, 20022·15034/tcp만 허용 | `ufw status verbose` | 2 |
| 3 | 계정/그룹 생성 | `id` 3건 | 3 |
| 4 | 디렉토리 구조 및 권한(ACL) | `ls -l`, `getfacl` 4건, agent-test 접근 테스트 | 4 |
| 5 | Boot 5단계 \[OK\], Agent READY | Boot 출력, `ss`(0.0.0.0:15034), `pgrep` | 5 |
| 6 | monitor.sh 실행 결과 | 프로세스·포트 \[OK\], 방화벽 \[OK\], 자원 3종, MEM \[WARNING\], exit code 0 | 6 |
| 7 | monitor.log 누적(최근 라인) | `tail -n 5` | 7 |
| 8 | crontab 매분 등록, 1분 후 로그 증가 | `crontab -l`, `wc -l` 114→117 | 7 |

## 9. 과제 목표별 정리

1. SSH 포트 변경과 Root 차단이 기본 보안인 이유
   - 22번은 모두가 아는 포트라 자동화 봇의 무차별 대입 공격이 집중된다. 포트를 바꾸면 이런 시도와 로그 잡음이 크게 줄어 실제 이상 징후가 잘 보인다.
   - root는 모든 서버에 있는 최고 권한 계정이다. 차단하면 일반 계정 로그인 후 sudo를 거쳐야 해 방어가 한 단계 늘고, 누가 언제 무엇을 했는지 기록이 남는다.
   - 포트 변경은 숨기기에 가까워 단독으로는 부족하므로 방화벽·계정 통제와 함께 쓴다(심층 방어).
2. "필요 포트만 허용" 방화벽 정책
   - `default deny incoming`으로 전부 막고 20022/tcp, 15034/tcp만 열었다. 다른 프로그램이 실수로 포트를 열어도 외부에서 도달할 수 없다. 검증은 `ufw status verbose`로 한다.
   - 클라우드(EC2 보안 그룹)는 인스턴스 밖, UFW는 OS 안에서 막는 방화벽이다. 실무에서는 둘을 겹쳐 쓴다.
3. 공유 디렉토리와 보안 디렉토리를 분리하는 이유
   - 권한을 사람이 아닌 그룹(역할)에 주면, 인원이 바뀌어도 그룹 가입만 조정하면 된다.
   - QA(agent-test)는 업로드 파일은 다루되 API 키와 운영 로그는 볼 수 없다. 키 유출 범위를 필요한 사람으로 제한하는 최소 권한 원칙이다.
   - ACL은 "소유자 1 + 그룹 1 + 기타"로 부족한 경우(홈 디렉토리 통과)와 새 파일의 그룹 권한 유지(default ACL)에 썼다.
4. 환경 변수로 실행 환경을 고정하는 이유
   - 경로·포트 같은 설정을 코드에서 분리해, 코드 수정 없이 환경마다 값만 바꾼다.
   - 검증은 `env | grep AGENT`와 앱의 Boot 2단계로 했다. 실제로 값이 틀리자 앱이 기동 단계에서 멈춰, 잘못된 설정으로 서비스가 뜨는 것을 막았다.
5. 쉘 스크립트로 상태를 수집하고 로그로 추적하는 흐름
   - 생존 여부(프로세스·포트)는 실패 시 `exit 1`로 즉시 알리고, 추세 지표(CPU·MEM·DISK)는 경고 후 계속 기록한다.
   - 시각이 찍힌 한 줄 로그가 쌓이면, 장애 시점 전후의 PID 변화와 자원 추이를 근거로 원인을 찾을 수 있다.
6. cron 주기 실행과 로그 보존 정책이 필요한 이유
   - 사람이 없는 시간에도 매분 기록이 남아야 장애를 뒤에서 분석할 수 있다.
   - 매분 쌓이는 로그를 방치하면 디스크가 차서 서비스가 멈출 수 있다. 10MB·10개 제한과 gzip 압축으로 용량 상한을 고정했다(최대 약 10MB + 압축본 9개).

## 부록. monitor.sh 전체 소스

경로 `/home/agent-admin/agent-app/bin/monitor.sh`, 소유 `agent-dev:agent-core`, 권한 `750`. 방화벽 점검을 수정한 최종본이다.

```bash
#!/bin/bash
# ============================================================
# monitor.sh : agent-app 시스템 상태 수집 및 로깅 스크립트
#   위치   : $AGENT_HOME/bin/monitor.sh
#   소유   : agent-dev:agent-core, 권한 750
#   실행   : agent-admin (crontab, 매분)
# ============================================================

# ------------------------------------------------------------
# 0. 설정값
#    cron은 .bashrc를 읽지 않아서 환경 변수가 비어 있을 수 있음
#    → ${변수:-기본값} : 변수가 비어 있으면 기본값을 사용
# ------------------------------------------------------------
AGENT_HOME="${AGENT_HOME:-/home/agent-admin/agent-app}"
AGENT_PORT="${AGENT_PORT:-15034}"
AGENT_LOG_DIR="${AGENT_LOG_DIR:-/var/log/agent-app}"

APP_NAME="agent-app-linux-x86"          # 감시할 프로세스 이름
LOG_FILE="$AGENT_LOG_DIR/monitor.log"   # 로그 파일

CPU_LIMIT=20      # CPU 경고 기준(%)
MEM_LIMIT=10      # 메모리 경고 기준(%)
DISK_LIMIT=80     # 디스크 경고 기준(%)

MAX_LOG_SIZE=$((10 * 1024 * 1024))   # 로그 최대 크기: 10MB
MAX_LOG_FILES=10                     # 유지할 로그 파일 수 (현재 1개 + 압축본 9개)


# ------------------------------------------------------------
# 함수: 소수 비교 (bash는 정수만 비교 가능해서 awk 사용)
#   사용법: is_over 값 기준  → 값 > 기준이면 참(0)
# ------------------------------------------------------------
is_over() {
    awk -v v="$1" -v t="$2" 'BEGIN { if (v > t) exit 0; else exit 1 }'
}


# ------------------------------------------------------------
# 함수: 로그 용량 관리 (10MB 넘으면 회전, 최대 10개 유지)
#   monitor.log       ← 현재 기록 중
#   monitor.log.1.gz  ← 가장 최근 압축본
#   ...
#   monitor.log.9.gz  ← 가장 오래된 압축본 (다음 회전 때 삭제)
# ------------------------------------------------------------
rotate_log() {
    # 로그 파일이 없으면 할 일 없음
    if [ ! -f "$LOG_FILE" ]; then
        return
    fi

    size=$(stat -c %s "$LOG_FILE")
    if [ "$size" -lt "$MAX_LOG_SIZE" ]; then
        return
    fi

    last=$((MAX_LOG_FILES - 1))   # 9

    # 가장 오래된 파일 삭제
    rm -f "$LOG_FILE.$last.gz"

    # 8→9, 7→8, ..., 1→2 순서로 번호 한 칸씩 밀기
    i=$((last - 1))
    while [ "$i" -ge 1 ]; do
        if [ -f "$LOG_FILE.$i.gz" ]; then
            mv "$LOG_FILE.$i.gz" "$LOG_FILE.$((i + 1)).gz"
        fi
        i=$((i - 1))
    done

    # 현재 로그를 .1로 옮기고 압축, 새 로그 파일은 다음 기록 때 생성됨
    mv "$LOG_FILE" "$LOG_FILE.1"
    gzip "$LOG_FILE.1"
}


echo "====== SYSTEM MONITOR RESULT ======"

# ------------------------------------------------------------
# 1. Health Check (실패 시 exit 1)
# ------------------------------------------------------------
echo "[HEALTH CHECK]"

# 1-1. 프로세스 확인
#   PyInstaller 앱은 프로세스가 2개(껍데기 + 실제 앱) 뜨므로
#   -n 옵션으로 가장 최근에 생성된 것(실제 앱)의 PID를 사용
PID=$(pgrep -n -f "$APP_NAME")
if [ -z "$PID" ]; then
    echo "[ERROR] Process '$APP_NAME' is NOT running"
    exit 1
fi
echo "Process : $APP_NAME running (PID: $PID) ... [OK]"

# 1-2. 포트 확인 (15034 LISTEN 여부)
if ss -tln | grep -q ":$AGENT_PORT "; then
    echo "Port    : TCP $AGENT_PORT LISTEN ... [OK]"
else
    echo "[ERROR] Port $AGENT_PORT is NOT listening"
    exit 1
fi


# ------------------------------------------------------------
# 2. 방화벽 상태 점검 (경고만, 종료하지 않음)
#   'ufw status'는 root 권한이 필요해서 일반 계정(cron)으로는 실패함
#   → 누구나 읽을 수 있는 UFW 설정 파일의 ENABLED 값으로 판단
#     ('ufw enable' 시 yes, 'ufw disable' 시 no로 기록됨)
# ------------------------------------------------------------
echo ""
echo "[FIREWALL CHECK]"
if grep -q "^ENABLED=yes" /etc/ufw/ufw.conf 2>/dev/null; then
    echo "Firewall: UFW active ... [OK]"
else
    echo "[WARNING] Firewall (UFW) is NOT active"
fi


# ------------------------------------------------------------
# 3. 자원 수집
# ------------------------------------------------------------
echo ""
echo "[RESOURCE MONITORING]"

# 3-1. CPU 사용률
#   /proc/stat의 첫 줄(cpu 전체 누적 시간)을 1초 간격으로 두 번 읽고
#   그 사이 '쉬지 않은 시간'의 비율을 계산
read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
sleep 1
read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat

idle1=$((i1 + w1))
idle2=$((i2 + w2))
total1=$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1))
total2=$((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2))

CPU=$(awk -v t="$((total2 - total1))" -v i="$((idle2 - idle1))" \
      'BEGIN { if (t == 0) print "0.0"; else printf "%.1f", (t - i) * 100 / t }')

# 3-2. 메모리 사용률 = 사용 중 / 전체
MEM=$(free | awk '/^Mem:/ { printf "%.1f", $3 * 100 / $2 }')

# 3-3. 디스크 사용률 (루트 파티션 /, Used%)
DISK=$(df -P / | awk 'NR == 2 { gsub("%", "", $5); print $5 }')

echo "CPU Usage  : ${CPU}%"
echo "MEM Usage  : ${MEM}%"
echo "DISK Used  : ${DISK}%"


# ------------------------------------------------------------
# 4. 임계값 경고 (경고만, 종료하지 않음)
# ------------------------------------------------------------
if is_over "$CPU" "$CPU_LIMIT"; then
    echo "[WARNING] CPU threshold exceeded (${CPU}% > ${CPU_LIMIT}%)"
fi
if is_over "$MEM" "$MEM_LIMIT"; then
    echo "[WARNING] MEM threshold exceeded (${MEM}% > ${MEM_LIMIT}%)"
fi
if is_over "$DISK" "$DISK_LIMIT"; then
    echo "[WARNING] DISK threshold exceeded (${DISK}% > ${DISK_LIMIT}%)"
fi


# ------------------------------------------------------------
# 5. 로그 기록
#   형식: [YYYY-MM-DD HH:MM:SS] PID:... CPU:..% MEM:..% DISK_USED:..%
# ------------------------------------------------------------
rotate_log

NOW=$(date '+%Y-%m-%d %H:%M:%S')
echo "[$NOW] PID:$PID CPU:${CPU}% MEM:${MEM}% DISK_USED:${DISK}%" >> "$LOG_FILE"

echo ""
echo "[INFO] Log appended: $LOG_FILE"
exit 0
```
