#!/usr/bin/env bash
# 拉取预编译 FSPlayer.xcframework（1.1.5，LGPL-2.1，FFmpeg 8.1.2 + Metal + VT 硬解）到 Vendor/。
#
# - 官方发布包仅含 iOS 双切片（ios-arm64 + ios-arm64_x86_64-simulator），约 37.55 MB；
# - 产物缓存到 $MM_VENDOR_CACHE（默认 ~/.cache/marcomovie/vendor），同机后续构建直接复用；
# - 拉取失败时调用方（ci-build.sh）可整块剥离 project.yml 的 FS ENGINE 块降级。
set -euo pipefail
cd "$(dirname "$0")/.."

FS_VERSION="${MM_FSPLAYER_VERSION:-1.1.5}"
FS_URL="https://github.com/debugly/fsplayer/releases/download/${FS_VERSION}/FSPlayer-iOS.zip"
DEST="Vendor/FSPlayer.xcframework"
VENDOR_CACHE="${MM_VENDOR_CACHE:-$HOME/.cache/marcomovie/vendor}"
CACHE_DEST="$VENDOR_CACHE/FSPlayer-${FS_VERSION}.xcframework"

if [ -d "$DEST/ios-arm64/FSPlayer.framework" ] && [ -d "$DEST/ios-arm64_x86_64-simulator/FSPlayer.framework" ]; then
  echo "FSFETCH exists: $DEST ($(du -sh "$DEST" | cut -f1))"
  exit 0
fi

if [ -d "$CACHE_DEST/ios-arm64/FSPlayer.framework" ] && [ -d "$CACHE_DEST/ios-arm64_x86_64-simulator/FSPlayer.framework" ]; then
  echo "FSFETCH cache hit: $CACHE_DEST"
  mkdir -p Vendor
  python3 - "$DEST" <<'PY'
import shutil, sys, os
if os.path.exists(sys.argv[1]):
    shutil.rmtree(sys.argv[1])
PY
  cp -R "$CACHE_DEST" "$DEST"
  echo "FSFETCH ok (cached): $DEST ($(du -sh "$DEST" | cut -f1))"
  exit 0
fi

TMP_DIR="/tmp/mm-fsplayer-fetch-$$"
mkdir -p "$TMP_DIR" Vendor "$VENDOR_CACHE"
cleanup() {
  python3 - "$TMP_DIR" <<'PY'
import shutil, sys, os
if os.path.exists(sys.argv[1]):
    shutil.rmtree(sys.argv[1])
PY
}
trap cleanup EXIT

ZIP_PATH="$TMP_DIR/FSPlayer-iOS.zip"
echo "FSFETCH downloading $FS_URL"
curl -fsSL --retry 3 --retry-delay 2 -o "$ZIP_PATH" "$FS_URL"

EXTRACT_DIR="$TMP_DIR/extracted"
mkdir -p "$EXTRACT_DIR"
unzip -oq "$ZIP_PATH" -d "$EXTRACT_DIR"

FOUND_XC="$(find "$EXTRACT_DIR" -maxdepth 3 -type d -name 'FSPlayer.xcframework' | head -n 1)"
if [ -z "$FOUND_XC" ] || [ ! -d "$FOUND_XC/ios-arm64/FSPlayer.framework" ]; then
  echo "FSFETCH error: FSPlayer.xcframework (ios-arm64) not found in zip" >&2
  exit 1
fi

python3 - "$DEST" "$CACHE_DEST" <<'PY'
import shutil, sys, os
for p in sys.argv[1:]:
    if os.path.exists(p):
        shutil.rmtree(p)
PY

cp -R "$FOUND_XC" "$DEST"
cp -R "$FOUND_XC" "$CACHE_DEST"
echo "FSFETCH ok: $DEST ($(du -sh "$DEST" | cut -f1)) arm64=$(du -sh "$DEST/ios-arm64/FSPlayer.framework/FSPlayer" | cut -f1)"
