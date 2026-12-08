#!/bin/bash
# リリースビルドして build/WebcamTools.app と build/bin/camctl を作る。
# 使い方: scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP="build/WebcamTools.app"
mkdir -p "$APP/Contents/MacOS" build/bin
cp -f .build/release/WebcamTools "$APP/Contents/MacOS/WebcamTools"
cp -f Resources/Info.plist "$APP/Contents/Info.plist"
cp -f .build/release/camctl build/bin/camctl

# 開発者IDなしのローカル署名。ログイン項目の登録などに必要。
codesign --force --sign - "$APP"

echo "OK: $APP"
echo "OK: build/bin/camctl"
