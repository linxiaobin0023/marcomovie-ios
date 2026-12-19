#!/usr/bin/env bash
# 下载 mpvkit/MPVKit（LGPL 版）预编译 XCFramework 集合并校验。
# 用法：scripts/fetch-mpv.sh [--device-only]
# 产物（不入库，.gitignore 已覆盖 Vendor/）：
#   Vendor/mpv/*.xcframework   libmpv + FFmpeg + 依赖（字幕/placebo/MoltenVK 等）
#   Vendor/mpv/Package.swift   本次钉版的清单（URL+sha256 来源）
#   Vendor/mpv/LICENSE         MPVKit LGPL-3.0 许可证文本
#
# 选型（2026-12-18 调研）：
# - mpvkit/MPVKit 1.1.0：mpv v0.42.0 + FFmpeg n9.1 + libplacebo v7.387.0
#   + MoltenVK v1.4.2，最低 iOS 15（本工程 iOS 16，满足）。
# - 只取 LGPL 产品线（Libmpv/Libav* 无 -GPL 后缀）；-GPL 变体（多 samba）
#   会使整包受 GPL-3.0 约束，自用虽无分发义务问题，仍不引入。
# - FFmpegKit（arthenica）已官方退休、二进制已下架，不用；
#   kingslay/FFmpegKit 是 MPVKit 的 fork 来源，无独立 mpv 包；
#   libmpv-ios/mpv-ios 无预编译包，需 Mac 自行交叉编译，仅作参考。
# - 工程实际链接走 project.yml 的 SPM 依赖（同版本 1.1.0，Xcode 自行
#   下载校验）；本脚本把同一批 XCFramework 落到 Vendor/mpv 供体积/切片/
#   头文件审计与离线兜底。失败时退出非零，调用方应剥离 project.yml
#   的 MPV ENGINE 块降级为 AVPlayer-only（占位 MPVPlayerEngine）。
set -euo pipefail
cd "$(dirname "$0")/.."

MPVKIT_VERSION="1.1.0"
PACKAGE_URL="https://raw.githubusercontent.com/mpvkit/MPVKit/${MPVKIT_VERSION}/Package.swift"
LICENSE_URL="https://raw.githubusercontent.com/mpvkit/MPVKit/${MPVKIT_VERSION}/LICENSE"
DEST="Vendor/mpv"

# LGPL 产品线传递闭包（与 Package.swift 中 _MPVKit/_FFmpeg 依赖一致；
# 排除 -GPL 变体、Libsmbclient（仅 GPL 线）、Libluajit（仅 macOS））。
LGPL_TARGETS="Libmpv Libuchardet Libbluray \
Libavcodec Libavdevice Libavfilter Libavformat Libavutil Libswresample Libswscale \
Libssl Libcrypto Libass Libfreetype Libfribidi Libharfbuzz MoltenVK \
Libshaderc_combined lcms2 Libplacebo Libdovi Libunibreak \
gmp nettle hogweed gnutls Libdav1d Libuavs3d"

mkdir -p "$DEST"
if [ ! -f "$DEST/Package.swift" ]; then
  echo "下载 $PACKAGE_URL"
  curl -fsSL -o "$DEST/Package.swift" "$PACKAGE_URL"
fi
if [ ! -f "$DEST/LICENSE" ]; then
  curl -fsSL -o "$DEST/LICENSE" "$LICENSE_URL" || echo "警告：LICENSE 下载失败（不阻塞）"
fi

# 从 Package.swift 解析每个 binaryTarget 的 url+checksum（钉版清单即真相源，
# 升级只改 MPVKIT_VERSION 并删 Vendor/mpv 重跑）。
python3 - "$DEST/Package.swift" $LGPL_TARGETS > "$DEST/.manifest.tsv" <<'PYEOF'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
targets = {}
for name, url, checksum in re.findall(
        r'\.binaryTarget\(\s*name:\s*"([^"]+)",\s*url:\s*"([^"]+)",\s*checksum:\s*"([0-9a-f]{64})"',
        src):
    targets[name] = (url, checksum)
missing = [t for t in sys.argv[2:] if t not in targets]
if missing:
    sys.exit(f"Package.swift 缺少目标: {missing}")
for name in sys.argv[2:]:
    url, checksum = targets[name]
    print(f"{name}\t{url}\t{checksum}")
PYEOF

while IFS=$'\t' read -r name url checksum; do
  if [ -d "$DEST/$name.xcframework" ]; then
    echo "已存在 $name.xcframework，跳过"
    continue
  fi
  zip="$DEST/$name.xcframework.zip"
  echo "下载 $name <- $url"
  curl -fsSL -o "$zip" "$url"
  echo "$checksum  $zip" | shasum -a 256 -c -
  unzip -oq "$zip" -d "$DEST"
  rm -f "$zip"
  test -d "$DEST/$name.xcframework"
done < "$DEST/.manifest.tsv"
rm -f "$DEST/.manifest.tsv"

if [ "${1:-}" = "--device-only" ]; then
  # 只打真机包时删模拟器切片省体积；删后 xcframework 的 Info.plist 仍
  # 引用该切片，模拟器构建会失败——要跑模拟器单测时不要加此参数，
  # 恢复办法是删 Vendor/mpv 重跑本脚本。
  find "$DEST" -maxdepth 2 -type d -name '*simulator*' -exec rm -rf {} +
fi

echo "完成（MPVKit $MPVKIT_VERSION LGPL，mpv v0.42.0 / FFmpeg n9.1）："
du -sh "$DEST"
ls "$DEST" | grep -c xcframework | xargs echo "XCFramework 个数:"
echo "Libmpv 切片:"
ls "$DEST/Libmpv.xcframework"
