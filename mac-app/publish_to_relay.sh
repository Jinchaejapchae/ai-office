#!/usr/bin/env bash
set -euo pipefail

# 맥북에서 한 번 실행하면 AI 비서실.app을 새 버전으로 빌드해 Relay 릴레이에 올립니다.
# 업로드가 끝나면 로그인된 모든 맥 네이티브 앱에 [지금 업데이트] 배너가 자동으로 뜹니다.
# CWD-independent. API 키는 절대 화면이나 로그에 출력하지 않습니다.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_SH="$SCRIPT_DIR/build_app.sh"
APP_DIR="${AI_OFFICE_APP_DIR:-$HOME/Applications/AI 비서실.app}"
RELAY_URL_FILE="${AI_OFFICE_RELAY_URL_FILE:-${AI_OFFICE_CONFIG_DIR:-$HOME/.config/ai-office}/relay_url}"
RELAY_URL="${AI_OFFICE_RELAY_URL:-}"
if [ -z "$RELAY_URL" ] && [ -r "$RELAY_URL_FILE" ]; then
  RELAY_URL="$(tr -d '\r\n' < "$RELAY_URL_FILE")"
fi
[ -n "$RELAY_URL" ] || RELAY_URL="http://localhost:8000"
while [[ "$RELAY_URL" == */ ]]; do RELAY_URL="${RELAY_URL%/}"; done
WEB_URL_FILE="${AI_OFFICE_CONFIG_DIR:-$HOME/.config/ai-office}/web_url"
WEB_URL="${AI_OFFICE_WEB_URL:-}"
if [ -z "$WEB_URL" ] && [ -r "$WEB_URL_FILE" ]; then
  WEB_URL="$(tr -d '[:space:]' < "$WEB_URL_FILE")"
fi
KEY_FILE="${AI_OFFICE_KEY_FILE:-$HOME/.config/ai-office/api_key}"

DRY_RUN=0
SKIP_BUILD=0
VERSION=""
NOTES=""

usage() {
  cat <<'HELP'
사용법: bash publish_to_relay.sh [옵션]
  --version <버전>   버전 문자열 (기본: YYYY.MM.DD-HHMM)
  --notes <설명>     사용자에게 보일 한 줄 변경사항 (기본: 최신 기능 및 버그 수정)
  --skip-build       이미 빌드된 .app을 그대로 압축·업로드
  --dry-run          실제 빌드·업로드 없이 단계만 미리보기
환경변수: AI_OFFICE_RELAY_URL, AI_OFFICE_WEB_URL, AI_OFFICE_APP_DIR, AI_OFFICE_KEY_FILE
HELP
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:-}"; shift 2 ;;
    --notes) NOTES="${2:-}"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "알 수 없는 옵션: $1 (--help 참조)" >&2; exit 2 ;;
  esac
done

# --skip-build면 이미 빌드된 앱의 버전을 그대로 써야 한다. 다르면 받는 쪽 앱이 업데이트를 거부한다.
if [ -z "$VERSION" ] && [ "$SKIP_BUILD" -eq 1 ] && [ -f "$APP_DIR/Contents/Info.plist" ]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_DIR/Contents/Info.plist" 2>/dev/null || true)"
fi
[ -n "$VERSION" ] || VERSION="$(date +%Y.%m.%d-%H%M)"
[ -n "$NOTES" ] || NOTES="최신 기능 및 버그 수정"

echo "=== AI 비서실 맥 앱 Relay 배포 (v$VERSION) ==="

if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] AI_OFFICE_APP_VERSION=$VERSION bash $BUILD_SH"
  echo "[dry-run] ditto -c -k --sequesterRsrc --keepParent \"$APP_DIR\" <tmp>/AI-Office-Mac.zip"
  echo "[dry-run] POST $RELAY_URL/api/admin/app-release/mac (version=$VERSION, notes=$NOTES)"
  exit 0
fi

API_KEY="${AI_OFFICE_API_KEY:-}"
if [ -z "$API_KEY" ] && [ -r "$KEY_FILE" ]; then
  API_KEY="$(tr -d '\r\n' < "$KEY_FILE")"
fi
if [ -z "$API_KEY" ]; then
  echo "오류: 관리자 API 키가 없습니다 ($KEY_FILE 또는 AI_OFFICE_API_KEY)." >&2
  exit 1
fi

# 초대 안내에 웹앱 주소가 들어간다. 지금 앱을 바꾸기 전에 먼저 확인한다.
check_web_url() {
  case "$RELAY_URL" in http://localhost*|http://127.0.0.1*) return 0 ;; esac
  case "$1" in
    ""|http://localhost*|http://127.0.0.1*)
      echo "오류: 초대 안내에 쓸 웹앱 주소가 없어요. AI_OFFICE_WEB_URL이나 $WEB_URL_FILE 에 적고 다시 실행해 주세요." >&2
      exit 1 ;;
  esac
}

if [ "$SKIP_BUILD" -eq 0 ]; then
  check_web_url "$WEB_URL"
  AI_OFFICE_RELAY_URL="$RELAY_URL" AI_OFFICE_WEB_URL="$WEB_URL" AI_OFFICE_APP_VERSION="$VERSION" AI_OFFICE_APP_DIR="$APP_DIR" bash "$BUILD_SH"
fi

if [ ! -f "$APP_DIR/Contents/Info.plist" ]; then
  echo "오류: 빌드된 앱을 찾을 수 없습니다 ($APP_DIR)." >&2
  exit 1
fi
BUILT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_DIR/Contents/Info.plist" 2>/dev/null || true)"
if [ -n "$BUILT_VER" ] && [ "$BUILT_VER" != "$VERSION" ]; then
  echo "오류: 앱 버전($BUILT_VER)과 올릴 버전($VERSION)이 달라요. 받는 쪽에서 업데이트가 거부됩니다." >&2
  exit 1
fi

# 설정 파일이 없는 맥은 앱에 들어 있는 주소로 붙는다. 다른 주소가 든 앱을 나눠 주면 그 맥의 연결이 끊긴다.
BUILT_RELAY="$(/usr/libexec/PlistBuddy -c 'Print :AIOfficeRelayURL' "$APP_DIR/Contents/Info.plist" 2>/dev/null || true)"
if [ "$BUILT_RELAY" != "$RELAY_URL" ]; then
  echo "오류: 앱에 든 릴레이 주소(${BUILT_RELAY:-없음})가 올릴 릴레이($RELAY_URL)와 달라요. --skip-build 없이 다시 실행해 주세요." >&2
  exit 1
fi

BUILT_WEB="$(/usr/libexec/PlistBuddy -c 'Print :AIOfficeWebURL' "$APP_DIR/Contents/Info.plist" 2>/dev/null || true)"
check_web_url "$BUILT_WEB"

if command -v codesign >/dev/null 2>&1 && ! codesign --verify --deep --strict "$APP_DIR"; then
  echo "오류: 앱 서명이 올바르지 않아 업로드를 중단했습니다. --skip-build 없이 다시 빌드해 주세요." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
ZIP_PATH="$TMP_DIR/AI-Office-Mac.zip"

echo "앱 패키지 압축 중..."
if command -v ditto >/dev/null 2>&1; then
  ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"
else
  (cd "$(dirname "$APP_DIR")" && zip -qr "$ZIP_PATH" "$(basename "$APP_DIR")")
fi

echo "Relay 릴레이($RELAY_URL)로 업로드 중..."
RESP_FILE="$TMP_DIR/resp.json"
HTTP_CODE="$(curl -sS --max-time 180 \
  -H "X-API-Key: $API_KEY" \
  -F "version=$VERSION" \
  -F "notes=$NOTES" \
  -F "file=@$ZIP_PATH;type=application/zip" \
  -o "$RESP_FILE" -w '%{http_code}' \
  "$RELAY_URL/api/admin/app-release/mac")"
unset API_KEY

if [ "$HTTP_CODE" != "200" ]; then
  echo "오류: Relay 업로드 실패 (HTTP $HTTP_CODE)" >&2
  cat "$RESP_FILE" >&2 || true
  exit 1
fi

echo "✓ Relay에 맥 앱 v$VERSION 업로드 완료!"
echo "  이제 로그인된 모든 맥 네이티브 앱에 [지금 업데이트] 알림이 자동으로 뜹니다."
if [ "$(uname -s)" = "Darwin" ] && [ "${AI_OFFICE_NO_OPEN:-0}" != "1" ]; then
  open "$APP_DIR" >/dev/null 2>&1 || true
fi

