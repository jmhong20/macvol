#!/bin/bash
# macvol.app 번들 조립. full Xcode가 없으므로 직접 만든다 (CLAUDE.md 3.1).
# 사용법: ./scripts/bundle.sh [debug|release]
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/macvol.app"

swift build -c "$CONFIG" --product MacVolApp

BIN="$(swift build -c "$CONFIG" --product MacVolApp --show-bin-path)/MacVolApp"
[ -f "$BIN" ] || { echo "빌드 산출물을 찾지 못했다: $BIN" >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/macvol"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

# ad-hoc 서명. Process Tap은 서명된 번들을 요구하므로 실행 파일 단독 테스트는 하지 않는다.
codesign --force --sign - \
	--entitlements "$ROOT/Resources/macvol.entitlements" \
	"$APP" >/dev/null

echo "만들어짐: $APP"
echo "실행:    open \"$APP\"    (메뉴바 아이콘으로 뜬다)"
