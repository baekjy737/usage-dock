#!/bin/bash
# 앱을 빌드하고 자체 점검을 통과하면 응용 프로그램 폴더에 설치한 뒤 다시 켠다.
# ./build.sh --zip 은 설치하지 않고 배포용 Usage-Dock.zip만 만든다.
set -euo pipefail
cd "$(dirname "$0")"
DEST="/Applications/Usage Dock.app"
ICON=AppIcon.icns
[ ! -f AppIcon.local.icns ] || ICON=AppIcon.local.icns # 내 맥에서만 쓸 아이콘
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Usage Dock.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
cp claude-login.command agy-login.command "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.claude-usage</string>
<key>CFBundleName</key><string>Usage Dock</string>
<key>CFBundleExecutable</key><string>UsageDock</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleDevelopmentRegion</key><string>ko</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos14.0" UsageDock.swift -o "$APP/Contents/MacOS/UsageDock"
codesign --force --sign - "$APP"
"$APP/Contents/MacOS/UsageDock" --self-check
if [ "${1:-}" = --zip ]; then
    rm -f Usage-Dock.zip
    ditto -c -k --keepParent "$APP" Usage-Dock.zip
    exit
fi
pkill -x UsageDock && sleep 1 || true
rm -rf "$DEST"
ditto "$APP" "$DEST"
open "$DEST"
