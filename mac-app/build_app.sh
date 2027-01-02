#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$SCRIPT_DIR/Sources"
APP_DIR="${AI_OFFICE_APP_DIR:-$HOME/Applications/AI 비서실.app}"
APP_VERSION="${AI_OFFICE_APP_VERSION:-$(date +%Y.%m.%d-%H%M)}"
# 실행 파일 이름은 영문으로 둔다. 한글 이름이면 codesign이 비정상 종료해 서명이 깨진 앱이 만들어진다.
EXEC_NAME="AIOffice"
BIN_OUT="$APP_DIR/Contents/MacOS/$EXEC_NAME"

# 앱 안에 넣을 주소: 환경변수 > ~/.config/ai-office 파일 > localhost.
# 설정 파일이 없는 다른 맥도 이 주소로 붙으므로, 나눠 줄 앱은 실제 주소로 빌드해야 한다.
app_url() {
  local value="$1" file="${AI_OFFICE_CONFIG_DIR:-$HOME/.config/ai-office}/$2"
  if [ -z "$value" ] && [ -r "$file" ]; then value="$(tr -d '[:space:]' < "$file")"; fi
  value="${value:-$3}"
  if ! [[ "$value" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]]; then
    echo "오류: $2 주소 형식이 올바르지 않습니다." >&2
    return 1
  fi
  while [[ "$value" == */ ]]; do value="${value%/}"; done
  printf '%s' "$value"
}
RELAY_URL="$(app_url "${AI_OFFICE_RELAY_URL:-}" relay_url http://localhost:8000)"
WEB_URL="$(app_url "${AI_OFFICE_WEB_URL:-}" web_url http://localhost:8080)/"
ICON_URL="${WEB_URL}apple-touch-icon.png"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "오류: swiftc가 설치되어 있지 않습니다. 터미널에서 'xcode-select --install'을 먼저 실행해 주세요." >&2
  exit 1
fi

# 기존 실행 중인 동일 앱 프로세스가 있으면 먼저 종료 (덮어쓰기 시 Dock 빈 아이콘 중복 방지)
if pgrep -f "$BIN_OUT" >/dev/null 2>&1; then
  pkill -f "$BIN_OUT" 2>/dev/null || true
  sleep 0.5
fi

# 업데이트/재빌드 전 직전 정상 버전(.app) 스냅샷 보관 (이미 미검증 pending 상태면 기존 정상 백업 유지)
ROLLBACK_DIR="${AI_OFFICE_ROLLBACK_DIR:-$HOME/Library/Application Support/AIOffice/Rollback}"
ROLLBACK_APP="$ROLLBACK_DIR/Previous.app"
ROLLBACK_META="$ROLLBACK_DIR/meta.json"
PENDING_CHECK="$ROLLBACK_DIR/pending_check.json"
BOOT_OK_FILE="$ROLLBACK_DIR/boot_ok.json"
BACKED_UP_PREV_VER=""
if [ -f "$APP_DIR/Contents/Info.plist" ] && [ -x "$BIN_OUT" ]; then
  if [ ! -f "$PENDING_CHECK" ] || [ ! -f "$ROLLBACK_APP/Contents/Info.plist" ]; then
    mkdir -p "$ROLLBACK_DIR"
    PREV_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_DIR/Contents/Info.plist" 2>/dev/null || echo '이전')"
    STAGE_BAK="$ROLLBACK_DIR/Previous.staging.app"
    rm -rf "$STAGE_BAK"
    if command -v ditto >/dev/null 2>&1 && ditto "$APP_DIR" "$STAGE_BAK" 2>/dev/null; then
      rm -rf "$ROLLBACK_APP"
      mv "$STAGE_BAK" "$ROLLBACK_APP"
      BACKED_UP_PREV_VER="$PREV_VER"
      python3 - "$ROLLBACK_META" "$PREV_VER" "$APP_VERSION" <<'PY' 2>/dev/null || true
import datetime, json, sys
meta = {
    "previous_version": sys.argv[2],
    "target_version": sys.argv[3],
    "backed_up_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "source": "local_build",
}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(meta, ensure_ascii=False))
PY
    else
      rm -rf "$STAGE_BAK"
    fi
  fi
fi

echo "SwiftUI 네이티브 앱 컴파일 중..."
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

# Copy bundled official agent circular badge assets (muse, gemini, claude, antigravity)
if [ -d "$SCRIPT_DIR/Resources" ]; then
  cp -f "$SCRIPT_DIR/Resources"/*.png "$APP_DIR/Contents/Resources/" 2>/dev/null || true
fi

swiftc \
  -O \
  -parse-as-library \
  -framework SwiftUI \
  -framework AppKit \
  -framework WebKit \
  -framework AVKit \
  -framework AVFoundation \
  -framework UniformTypeIdentifiers \
  -framework UserNotifications \
  "$SRC_DIR"/*.swift \
  -o "$BIN_OUT"

chmod +x "$BIN_OUT"

ICON_ICNS="$APP_DIR/Contents/Resources/AppIcon.icns"
if [ ! -s "$ICON_ICNS" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
  TMP_ICON_DIR="$(mktemp -d)"
  if curl -fsSL --max-time 8 "$ICON_URL" -o "$TMP_ICON_DIR/icon.png" 2>/dev/null; then
    ICONSET="$TMP_ICON_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 64 128 256 512; do
      sips -z "$sz" "$sz" "$TMP_ICON_DIR/icon.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null 2>&1 || true
      sz2=$((sz * 2))
      sips -z "$sz2" "$sz2" "$TMP_ICON_DIR/icon.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1 || true
    done
    iconutil -c icns "$ICONSET" -o "$ICON_ICNS" 2>/dev/null || true
  fi
  rm -rf "$TMP_ICON_DIR"
fi
ICON_PLIST=""
if [ -s "$ICON_ICNS" ]; then
  ICON_PLIST="  <key>CFBundleIconFile</key>
  <string>AppIcon</string>"
fi

mkdir -p "$APP_DIR/Contents/Resources/ko.lproj"
cat > "$APP_DIR/Contents/Resources/ko.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "AI 비서실";
"CFBundleDisplayName" = "AI 비서실";
STRINGS

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>AI 비서실</string>
  <key>CFBundleDisplayName</key>
  <string>AI 비서실</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>ko</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>ko</string>
  </array>
  <key>CFBundleIdentifier</key>
  <string>com.jinchaejapchae.ai-office-native</string>
  <key>CFBundleVersion</key>
  <string>$APP_VERSION</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>AIOfficeRelayURL</key>
  <string>$RELAY_URL</string>
  <key>AIOfficeWebURL</key>
  <string>$WEB_URL</string>
  <key>CFBundleExecutable</key>
  <string>$EXEC_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
$ICON_PLIST
</dict>
</plist>
EOF

# Clean old executables: v1.x shell-script launcher and the Korean-named binary
rm -f "$APP_DIR/Contents/MacOS/ai-office-launcher" "$APP_DIR/Contents/MacOS/AI 비서실"

# Sign so Apple Silicon macOS runs the compiled binary cleanly.
# If AI_OFFICE_CODESIGN_ID is set (e.g. a local self-signed or Apple Development cert), macOS keeps TCC folder grants across updates.
if command -v codesign >/dev/null 2>&1; then
  xattr -cr "$APP_DIR"  # Finder 정보가 붙어 있으면 codesign이 거부한다
  SIGN_ID="${AI_OFFICE_CODESIGN_ID:--}"
  if ! codesign --force --deep --sign "$SIGN_ID" "$APP_DIR" || ! codesign --verify --deep --strict "$APP_DIR"; then
    echo "오류: 앱 서명에 실패했습니다. 이 앱은 배포하지 마세요 ($APP_DIR)." >&2
    exit 1
  fi
fi

# 백업이 있으면 새 빌드 실행 후 30초 헬스체크(이상 시 롤백 팝업)를 활성화한다
if [ -f "$ROLLBACK_APP/Contents/Info.plist" ]; then
  rm -f "$BOOT_OK_FILE"
  PREV_FOR_CHK="${BACKED_UP_PREV_VER:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROLLBACK_APP/Contents/Info.plist" 2>/dev/null || echo '이전')}"
  python3 - "$PENDING_CHECK" "$APP_VERSION" "$PREV_FOR_CHK" <<'PY' 2>/dev/null || true
import json, sys, time
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({
    "new_version": sys.argv[2],
    "previous_version": sys.argv[3],
    "updated_at": time.time(),
}, ensure_ascii=False))
PY
fi

# Refresh macOS LaunchServices icon cache so Dock never shows a blank generic icon
touch "$APP_DIR" 2>/dev/null || true
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
  "$LSREG" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "✓ 네이티브 SwiftUI 앱 빌드 완료 ($APP_DIR)"
