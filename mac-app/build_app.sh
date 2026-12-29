#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$SCRIPT_DIR/Sources"
APP_DIR="${AI_OFFICE_APP_DIR:-$HOME/Applications/AI 비서실.app}"
APP_VERSION="${AI_OFFICE_APP_VERSION:-2.0}"
# 실행 파일 이름은 영문으로 둔다. 한글 이름이면 codesign이 비정상 종료해 서명이 깨진 앱이 만들어진다.
EXEC_NAME="AIOffice"
BIN_OUT="$APP_DIR/Contents/MacOS/$EXEC_NAME"
ICON_URL="http://localhost:8080/apple-touch-icon.png"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "오류: swiftc가 설치되어 있지 않습니다. 터미널에서 'xcode-select --install'을 먼저 실행해 주세요." >&2
  exit 1
fi

# 기존 실행 중인 동일 앱 프로세스가 있으면 먼저 종료 (덮어쓰기 시 Dock 빈 아이콘 중복 방지)
if pgrep -f "$BIN_OUT" >/dev/null 2>&1; then
  pkill -f "$BIN_OUT" 2>/dev/null || true
  sleep 0.5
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

# Refresh macOS LaunchServices icon cache so Dock never shows a blank generic icon
touch "$APP_DIR" 2>/dev/null || true
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
  "$LSREG" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "✓ 네이티브 SwiftUI 앱 빌드 완료 ($APP_DIR)"
