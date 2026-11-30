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