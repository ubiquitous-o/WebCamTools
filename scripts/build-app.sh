#!/bin/bash
# リリースビルドして WebcamTools.app と camctl を作る。
#
# 使い方: scripts/build-app.sh
#   → build/WebcamTools.app と build/bin/camctl ができる
#
# 環境変数（どれも省略できる）:
#   VERSION=1.2.3     アプリのバージョン表示。省略時は Resources/Info.plist の値。
#   BUILD_NUMBER=42   ビルド番号。省略時は Resources/Info.plist の値。
#   UNIVERSAL=1       Apple Silicon と Intel の両方で動くバイナリにする。配布用。
#   OUT_DIR=path      出力先。省略時は build。
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH_FLAGS=""
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    ARCH_FLAGS="--arch arm64 --arch x86_64"
fi
OUT="${OUT_DIR:-build}"

# shellcheck disable=SC2086  # ARCH_FLAGS は複数の引数に分けて渡す
swift build -c release $ARCH_FLAGS
# shellcheck disable=SC2086
BIN="$(swift build -c release $ARCH_FLAGS --show-bin-path)"

APP="$OUT/WebcamTools.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT/bin"
cp -f "$BIN/WebcamTools" "$APP/Contents/MacOS/WebcamTools"
cp -f Resources/Info.plist "$APP/Contents/Info.plist"
# アイコンは scripts/make-icon.swift で作り直せる
cp -f Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -f "$BIN/camctl" "$OUT/bin/camctl"

if [[ -n "${VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "${BUILD_NUMBER:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

# 開発者IDなしのローカル署名。ログイン項目の登録などに必要。
codesign --force --sign - "$APP"

echo "OK: $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"), $(lipo -archs "$APP/Contents/MacOS/WebcamTools"))"
echo "OK: $OUT/bin/camctl"
