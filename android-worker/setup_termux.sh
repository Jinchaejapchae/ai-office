#!/usr/bin/env bash
# Galaxy S23 Ultra (Termux) 24시간 홈서버 원클릭 설치 스크립트
# CWD-independent: 어느 폴더에서 실행해도 스크립트 위치를 기준으로 동작합니다.
# 실행: bash setup_termux.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG_DIR="$HOME/.config/android-server"
LOG_DIR="$CFG_DIR/logs"
YT_DIR="$CFG_DIR/youtube"
FILES_DIR="$HOME/server-files"
BOOT_DIR="$HOME/.termux/boot"
BIN_DIR="$HOME/bin"

echo "=== Galaxy S23 Ultra 24시간 홈서버 설치 ==="

if ! command -v pkg >/dev/null 2>&1; then
  echo "안내: 이 스크립트는 Android Termux (F-Droid 버전) 안에서 실행해야 합니다." >&2
  exit 1
fi

echo "[1/5] 기본 리눅스 패키지 설치 중 (openssh, python, nodejs-lts, git, ffmpeg, tmux, termux-api)..."
pkg update -y
pkg upgrade -y
pkg install -y openssh python nodejs-lts git ffmpeg tmux jq curl wget termux-api cronie

echo "[2/5] yt-dlp 설치/업데이트 중..."
python3 -m pip install --upgrade --quiet yt-dlp

echo "[3/5] 홈서버 디렉터리·스크립트·접속 토큰 준비 중..."
mkdir -p "$CFG_DIR" "$LOG_DIR" "$YT_DIR" "$FILES_DIR" "$BOOT_DIR" "$BIN_DIR" "$HOME/.ssh"
chmod 700 "$CFG_DIR" "$YT_DIR" "$HOME/.ssh"

cp -f "$SCRIPT_DIR/server_hub.py" "$CFG_DIR/server_hub.py"
cp -f "$SCRIPT_DIR/youtube_android_worker.py" "$CFG_DIR/youtube_android_worker.py"
chmod 755 "$CFG_DIR/server_hub.py" "$CFG_DIR/youtube_android_worker.py"

if [ ! -f "$CFG_DIR/hub_token" ]; then
  python3 -c 'import secrets; print(secrets.token_urlsafe(24))' > "$CFG_DIR/hub_token"
  chmod 600 "$CFG_DIR/hub_token"
fi

if [ ! -f "$YT_DIR/key" ]; then
  ssh-keygen -q -t ed25519 -N "" -C "s23-ultra-youtube-worker" -f "$YT_DIR/key"
  chmod 600 "$YT_DIR/key"
fi

echo "[4/5] Termux:Boot 자동 시작 스크립트 및 s23-status 명령어 생성 중..."
cat > "$BOOT_DIR/start-server.sh" <<'BOOTEOF'
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock || true
sshd || true
crond || true

CFG_DIR="$HOME/.config/android-server"
LOG_DIR="$CFG_DIR/logs"
mkdir -p "$LOG_DIR"

if ! pgrep -f "$CFG_DIR/server_hub.py" >/dev/null 2>&1; then
  nohup python3 -B "$CFG_DIR/server_hub.py" >> "$LOG_DIR/server_hub.log" 2>&1 &
fi

if [ -f "$CFG_DIR/youtube/config.json" ] && ! pgrep -f "$CFG_DIR/youtube_android_worker.py" >/dev/null 2>&1; then
  nohup python3 -B "$CFG_DIR/youtube_android_worker.py" "$CFG_DIR/youtube" >> "$LOG_DIR/youtube_worker.log" 2>&1 &
fi
BOOTEOF
chmod 755 "$BOOT_DIR/start-server.sh"

cat > "$BIN_DIR/s23-status" <<'STATUSEOF'
#!/usr/bin/env bash
set -euo pipefail
CFG_DIR="$HOME/.config/android-server"
echo "=== Galaxy S23 Ultra 홈서버 상태 ==="
echo "사용자: $(whoami)"
echo "SSH 포트: 8022"
if command -v ip >/dev/null 2>&1; then
  echo "네트워크 IP:"
  ip -4 addr show | awk '/inet / && !/127\.0\.0\.1/ {print "  - " $NF ": " $2}' || true
fi
if command -v termux-battery-status >/dev/null 2>&1; then
  echo "배터리:"
  termux-battery-status | jq -r '"  - 잔량: \(.percentage)% · 온도: \(.temperature)°C · 상태: \(.status) (\(.plugged))"' 2>/dev/null || true
fi
echo "실행 중인 서비스:"
for svc in "sshd" "server_hub.py" "youtube_android_worker.py"; do
  if pgrep -f "$svc" >/dev/null 2>&1; then
    echo "  ✓ $svc (실행 중)"
  else
    echo "  ✗ $svc (중지됨)"
  fi
done
echo "웹 대시보드 & NAS 포트: 8080 (접속 토큰: cat ~/.config/android-server/hub_token)"
echo "YouTube 워커 공개키(오라클 등록용): ~/.config/android-server/youtube/key.pub"
STATUSEOF
chmod 755 "$BIN_DIR/s23-status"

if ! grep -q 'HOME/bin' "$HOME/.bashrc" 2>/dev/null; then
  echo 'export PATH="$HOME/bin:$PATH"' >> "$HOME/.bashrc"
fi

echo "[5/5] 서버 시작 중..."
sh "$BOOT_DIR/start-server.sh"
sleep 1

echo ""
echo "✓ Galaxy S23 Ultra 홈서버 기본 설치 완료!"
echo "  1) SSH 비밀번호가 아직 없다면 지금 'passwd' 명령으로 설정하세요."
echo "  2) 상태 확인: ~/bin/s23-status"
echo "  3) 웹 대시보드 & 파일 NAS: http://<폰_집_WiFi_IP>:8080"
echo "  4) 접속 토큰 확인: cat ~/.config/android-server/hub_token"
echo "  5) AI 비서실 24시간 YouTube 워커 연결: 맥북에서 connect_oracle_youtube.sh 실행"
