#!/bin/bash
# ビルド済みのアプリと camctl を、配布用の zip にまとめる。
#
# 使い方: scripts/package.sh <version> [ビルドの出力先] [zipの出力先]
#   例: scripts/package.sh 1.2.3
#   → dist/WebcamTools-1.2.3.zip、dist/camctl-1.2.3.zip、dist/SHA256SUMS.txt ができる
#
# 先に scripts/build-app.sh を実行しておくこと。
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?usage: scripts/package.sh <version> [build-dir] [dist-dir]}"
OUT="${2:-build}"
DIST="${3:-dist}"

mkdir -p "$DIST"
# ditto は署名や拡張属性を保ったまま zip にする。zip コマンドだと署名が壊れることがある。
ditto -c -k --keepParent "$OUT/WebcamTools.app" "$DIST/WebcamTools-$VERSION.zip"
ditto -c -k "$OUT/bin" "$DIST/camctl-$VERSION.zip"
(cd "$DIST" && shasum -a 256 "WebcamTools-$VERSION.zip" "camctl-$VERSION.zip" > SHA256SUMS.txt)

echo "OK: $DIST/WebcamTools-$VERSION.zip"
echo "OK: $DIST/camctl-$VERSION.zip"
echo "OK: $DIST/SHA256SUMS.txt"
