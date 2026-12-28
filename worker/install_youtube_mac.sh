#!/usr/bin/env bash
# 비서실 유튜브 내려받기 도우미를 맥북에 설치한다. 서버는 유튜브가 막아서 맥북이 대신 받는다.
#   설치:  bash install_youtube_mac.sh ~/Downloads/서버키.key ubuntu@서버주소
#   제거:  bash install_youtube_mac.sh --uninstall ~/Downloads/서버키.key ubuntu@서버주소
# 서버 키는 설치할 때 한 번만 쓴다. 도우미는 새로 만든 전용 키를 쓰고, 그 키로는 유튜브 일감만 주고받을 수 있다.
set -euo pipefail

UNINSTALL=0
if [ "${1:-}" = "--uninstall" ]; then UNINSTALL=1; shift; fi
if [ $# -ne 2 ]; then sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; fi
ADMIN_KEY="$1"
HOST="$2"
[[ "$HOST" =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9.-]+$ ]] || { echo "서버 주소는 ubuntu@1.2.3.4 모양이어야 합니다" >&2; exit 2; }
[ "$(uname)" = Darwin ] || { echo "맥에서만 설치합니다" >&2; exit 1; }

LABEL=com.jinchaejapchae.ai-office-youtube
DIR="$HOME/Library/Application Support/ai-office-youtube"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
admin() { ssh -i "$ADMIN_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$HOST" "$@"; }

if [ "$UNINSTALL" -eq 1 ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST" "$DIR/key" "$DIR/key.pub" "$DIR/known_hosts" "$DIR/config.json" "$DIR/youtube_mac_worker.py" "$DIR/worker.log"
  rmdir "$DIR" 2>/dev/null || true
  admin 'python3 -B ~/ai-office-tools/youtube_queue.py --unregister'
  echo "✓ 제거했습니다"
  exit 0
fi

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
for tool in yt-dlp ffmpeg deno; do
  command -v "$tool" >/dev/null || { echo "$tool 이 없습니다. 먼저 실행하세요: brew install yt-dlp ffmpeg deno" >&2; exit 1; }
done
admin 'test -f ~/ai-office-tools/youtube_queue.py' || { echo "서버에 접속하지 못했거나, 유튜브 기능이 아직 서버에 적용되지 않았습니다" >&2; exit 1; }

mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
chmod 700 "$DIR"
install -m 644 "$SRC/youtube_mac_worker.py" "$DIR/youtube_mac_worker.py"
echo "시험 삼아 짧은 영상을 내려받는 중..."
/usr/bin/python3 -B "$DIR/youtube_mac_worker.py" --try jNQXAC9IVRw

[ -f "$DIR/key" ] || ssh-keygen -q -t ed25519 -N "" -C ai-office-youtube -f "$DIR/key"
# 지금 믿고 있는 서버와만 연결한다.
ssh-keygen -F "${HOST#*@}" | grep -v '^#' > "$DIR/known_hosts"
printf '{"host": "%s"}\n' "$HOST" > "$DIR/config.json"
admin 'python3 -B ~/ai-office-tools/youtube_queue.py --register' < "$DIR/key.pub"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/python3</string><string>-B</string><string>$DIR/youtube_mac_worker.py</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$DIR/worker.log</string>
  <key>StandardErrorPath</key><string>$DIR/worker.log</string>
</dict></plist>
EOF
plutil -lint -s "$PLIST"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
for _ in 1 2 3 4 5; do launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break; sleep 1; done

for _ in $(seq 1 15); do
  sleep 2
  if [ "$(admin 'cd ~/ai-office-tools && python3 -B -c "import youtube_queue; print(youtube_queue.helper_state())"')" = online ]; then
    echo "✓ 설치했고 서버와 연결됐습니다. 맥북이 켜져 있는 동안 유튜브 영상을 받아 줍니다."
    exit 0
  fi
done
echo "설치했지만 서버와 연결되지 않았습니다. 기록: $DIR/worker.log" >&2
exit 1
