#!/usr/bin/env bash
# 맥북에서 실행: Galaxy S23 Ultra(Termux)를 오라클 AI 비서실의 24시간 YouTube 다운로드 워커로 연결합니다.
# 오라클 관리자 SSH 키는 폰에 복사하지 않고, 폰이 만든 제한된 전용 공개키만 오라클에 등록합니다.
#
# 사용법:
#   bash connect_oracle_youtube.sh <폰_SSH_대상> <오라클_관리자_키> [오라클_호스트]
# 예시:
#   bash connect_oracle_youtube.sh u0_a321@100.64.0.12 ~/.ssh/oracle.key ubuntu@your-relay.example.com
set -euo pipefail

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
  sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

PHONE_TARGET="$1"
ORACLE_KEY="$2"
ORACLE_HOST="${3:-ubuntu@your-relay.example.com}"
PHONE_PORT="${PHONE_SSH_PORT:-8022}"

[[ "$ORACLE_HOST" =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9.-]+$ ]] || { echo "오라클 호스트 형식 오류: $ORACLE_HOST" >&2; exit 2; }
[ -r "$ORACLE_KEY" ] || { echo "오라클 키를 읽을 수 없습니다: $ORACLE_KEY" >&2; exit 2; }

oracle_ssh() { ssh -i "$ORACLE_KEY" -o IdentitiesOnly=yes -o ConnectTimeout=15 "$ORACLE_HOST" "$@"; }
phone_ssh() { ssh -p "$PHONE_PORT" -o ConnectTimeout=15 "$PHONE_TARGET" "$@"; }

echo "[1/4] 폰에서 YouTube 워커 전용 공개키 확인 중..."
PUB_KEY="$(phone_ssh 'test -f ~/.config/android-server/youtube/key.pub && cat ~/.config/android-server/youtube/key.pub')"
[ -n "$PUB_KEY" ] || { echo "폰에 전용 공개키가 없습니다. 먼저 폰에서 setup_termux.sh 를 실행해 주세요." >&2; exit 1; }

echo "[2/4] 오라클 서버에 제한된 YouTube 워커 키 등록 중..."
printf '%s\n' "$PUB_KEY" | oracle_ssh 'python3 -B ~/ai-office-tools/youtube_queue.py --register'

echo "[3/4] 폰에 오라클 호스트 키(known_hosts) 및 config.json 저장 중..."
ORACLE_DOMAIN="${ORACLE_HOST#*@}"
KNOWN_LINE="$(ssh-keyscan -t ed25519 "$ORACLE_DOMAIN" 2>/dev/null | head -n 1)"
[ -n "$KNOWN_LINE" ] || { echo "오라클 호스트 공개키 스캔 실패: $ORACLE_DOMAIN" >&2; exit 1; }

phone_ssh "mkdir -p ~/.config/android-server/youtube && chmod 700 ~/.config/android-server/youtube"
printf '%s\n' "$KNOWN_LINE" | phone_ssh 'cat > ~/.config/android-server/youtube/known_hosts && chmod 600 ~/.config/android-server/youtube/known_hosts'
printf '{"host": "%s"}\n' "$ORACLE_HOST" | phone_ssh 'cat > ~/.config/android-server/youtube/config.json && chmod 600 ~/.config/android-server/youtube/config.json'

echo "[4/4] 폰에서 시험 다운로드 및 24시간 워커 시작 중..."
phone_ssh 'python3 -B ~/.config/android-server/youtube_android_worker.py --try jNQXAC9IVRw'
phone_ssh 'pkill -f youtube_android_worker.py 2>/dev/null || true; sh ~/.termux/boot/start-server.sh'

for _ in $(seq 1 10); do
  sleep 2
  STATE="$(oracle_ssh 'cd ~/ai-office-tools && python3 -B -c "import youtube_queue; print(youtube_queue.helper_state())"' 2>/dev/null || true)"
  if [ "$STATE" = "online" ]; then
    echo "✓ 연결 완료! 이제 맥북이 꺼져 있어도 Galaxy S23 Ultra가 24시간 유튜브 영상을 받아 줍니다."
    exit 0
  fi
done

echo "설정은 끝났지만 온라인 확인이 지연됐습니다. 폰 로그 확인: ssh -p $PHONE_PORT $PHONE_TARGET 'tail -n 30 ~/.config/android-server/logs/youtube_worker.log'" >&2
exit 1
