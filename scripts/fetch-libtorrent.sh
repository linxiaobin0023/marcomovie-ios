#!/usr/bin/env bash
# 构建 LibTorrent.xcframework（BT/磁力引擎）到 Vendor/。
#
# 选型（2026-12-19 调研）：
# - XITRIX/LibTorrent-Swift：iTorrent 同款 ObjC++/Swift 封装，内含
#   arvidn/libtorrent 子模块；无 SPM 清单、无预编译包，须源码构建。
# - 本脚本钉版克隆 → cmake 生成 libtorrent Xcode 工程（仅
#   iphoneos/iphonesimulator、arm64、iOS 16）→ xcodebuild 构建
#   LibTorrent.framework 双切片 → 合成 XCFramework。
# - 依赖：Boost 头文件（libtorrent CMake 必需，下载官方 tarball 只解
#   boost/ 目录）、cmake（系统无则下 Kitware 官方 macOS 包）、
#   OpenSSL 由 LibTorrent 工程的 SPM 依赖（krzyzanowskim/OpenSSL）
#   在 xcodebuild 时自动拉取。
# - 产物缓存到 $MM_VENDOR_CACHE（默认 ~/.cache/marcomovie/vendor），
#   同机后续构建直接复用；失败时调用方剥离 project.yml BT 块降级。
# - 构建限并发 -jobs 4，避免拖卡 Mac；全程串行。
set -euo pipefail
cd "$(dirname "$0")/.."

LIBTORRENT_SWIFT_REPO="https://github.com/XITRIX/LibTorrent-Swift.git"
LIBTORRENT_SWIFT_SHA="3fb5883196f02108d3ae4bc712cc8b1dba620504"
BOOST_VERSION="1.86.0"
BOOST_DIR_NAME="boost_1_86_0"
CMAKE_VERSION="3.31.6"
DEST="Vendor/LibTorrent.xcframework"
# LibTorrent 动态链接 OpenSSL.framework（SPM 依赖），必须一并嵌入，
# 否则 App 启动 dyld 崩溃（2026-12-19 模拟器实测）。
OPENSSL_DEST="Vendor/OpenSSL.xcframework"
WORK="Vendor/.libtorrent-build"
VENDOR_CACHE="${MM_VENDOR_CACHE:-$HOME/.cache/marcomovie/vendor}"
JOBS="${MM_BT_JOBS:-4}"

if [ -d "$DEST" ] && [ -d "$OPENSSL_DEST" ]; then
  echo "BTFETCH exists: $DEST + $OPENSSL_DEST"
  exit 0
fi
if [ -d "$VENDOR_CACHE/LibTorrent.xcframework" ] && [ -d "$VENDOR_CACHE/OpenSSL.xcframework" ]; then
  echo "BTFETCH cache hit: $VENDOR_CACHE/LibTorrent.xcframework"
  mkdir -p Vendor
  cp -R "$VENDOR_CACHE/LibTorrent.xcframework" Vendor/
  cp -R "$VENDOR_CACHE/OpenSSL.xcframework" Vendor/
  exit 0
fi

mkdir -p "$WORK" Vendor
WORK_ABS="$(cd "$WORK" && pwd)"

# ---------- cmake ----------
CMAKE_BIN="$(command -v cmake || true)"
if [ -z "$CMAKE_BIN" ]; then
  if [ ! -x "$WORK_ABS/cmake-$CMAKE_VERSION-macos-universal/CMake.app/Contents/bin/cmake" ]; then
    echo "BTFETCH downloading cmake $CMAKE_VERSION"
    curl -fsSL -o "$WORK/cmake.tar.gz" \
      "https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz"
    tar -xzf "$WORK/cmake.tar.gz" -C "$WORK"
    rm -f "$WORK/cmake.tar.gz"
  fi
  CMAKE_BIN="$WORK_ABS/cmake-$CMAKE_VERSION-macos-universal/CMake.app/Contents/bin/cmake"
fi
"$CMAKE_BIN" --version | head -1

# ---------- Boost 头文件 ----------
if [ ! -f "$WORK/$BOOST_DIR_NAME/boost/version.hpp" ]; then
  echo "BTFETCH downloading boost $BOOST_VERSION headers"
  curl -fsSL -o "$WORK/boost.tar.gz" \
    "https://archives.boost.io/release/$BOOST_VERSION/source/$BOOST_DIR_NAME.tar.gz"
  mkdir -p "$WORK/$BOOST_DIR_NAME"
  tar -xzf "$WORK/boost.tar.gz" -C "$WORK" "$BOOST_DIR_NAME/boost"
  rm -f "$WORK/boost.tar.gz"
fi
BOOST_ROOT="$WORK_ABS/$BOOST_DIR_NAME"

# ---------- LibTorrent-Swift 源码（钉版） ----------
SRC="$WORK/LibTorrent-Swift"
if [ ! -d "$SRC/.git" ]; then
  echo "BTFETCH cloning LibTorrent-Swift @ $LIBTORRENT_SWIFT_SHA"
  rm -rf "$SRC"
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$LIBTORRENT_SWIFT_REPO"
  git -C "$SRC" fetch -q --depth 1 origin "$LIBTORRENT_SWIFT_SHA"
  git -C "$SRC" checkout -q FETCH_HEAD
  git -C "$SRC" submodule update --init --depth 1 Thirdparty/libtorrent
fi
# libtorrent 自身还有 deps/try_signal 等子模块，缺了 cmake 报 No SOURCES。
if [ ! -f "$SRC/Thirdparty/libtorrent/deps/try_signal/CMakeLists.txt" ]; then
  git -C "$SRC/Thirdparty/libtorrent" submodule update --init --depth 1
fi
echo "BTFETCH libtorrent submodule: $(git -C "$SRC/Thirdparty/libtorrent" rev-parse --short HEAD)"

# ---------- cmake 生成 libtorrent Xcode 工程 ----------
# 相对上游 make.sh 收窄：仅 iphoneos/iphonesimulator、部署目标 iOS 16
# （与主工程一致）、关 mmap（iOS 沙盒/模拟器兼容，上游同款）。
if [ ! -d "$SRC/libtorrent-build/libtorrent.xcodeproj" ]; then
  echo "BTFETCH cmake generate libtorrent.xcodeproj"
  "$CMAKE_BIN" "$SRC/Thirdparty/libtorrent" \
    -B"$SRC/libtorrent-build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_STANDARD=17 \
    -G Xcode \
    -DCMAKE_XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET=16.0 \
    -DCMAKE_CXX_FLAGS="-DTORRENT_HAVE_MMAP=0 -DNDEBUG" \
    -Ddeprecated-functions=OFF \
    -Dwebtorrent=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DBOOST_ROOT="$BOOST_ROOT" \
    -DBoost_INCLUDE_DIR="$BOOST_ROOT" \
    -DCMAKE_XCODE_ATTRIBUTE_ARCHS="arm64" \
    -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS="iphonesimulator iphoneos"
fi

# ---------- 构建双切片 framework ----------
build_slice() {
  local sdk="$1" dest="$2"
  echo "BTFETCH xcodebuild LibTorrent sdk=$sdk jobs=$JOBS"
  xcodebuild -project "$SRC/libtorrent-build/../LibTorrent.xcodeproj" \
    -scheme LibTorrent \
    -configuration Release \
    -sdk "$sdk" \
    -destination "generic/platform=$([ "$sdk" = iphoneos ] && echo iOS || echo 'iOS Simulator')" \
    -derivedDataPath "$WORK_ABS/DerivedData-$sdk" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    COMPILER_INDEX_STORE_ENABLE=NO \
    OTHER_CPLUSPLUSFLAGS="\$(inherited) -I$BOOST_ROOT" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO IPHONEOS_DEPLOYMENT_TARGET=16.0 \
    BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
    -jobs "$JOBS" \
    build
  local fw
  fw="$(find "$WORK_ABS/DerivedData-$sdk/Build/Products" -maxdepth 2 -name 'LibTorrent.framework' | head -n 1)"
  test -n "$fw"
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  cp -R "$fw" "$dest"
  echo "BTFETCH slice ok: $dest ($(du -sh "$dest" | cut -f1))"
}

# LibTorrent 工程引用 libtorrent-build/libtorrent.xcodeproj 的
# libtorrent-rasterbar.a 产品，xcodebuild 会按依赖顺序先建它。
# 切片目录名必须保持 LibTorrent.framework（create-xcframework 按目录名找二进制）
build_slice iphoneos "$WORK_ABS/slice-iphoneos/LibTorrent.framework"
build_slice iphonesimulator "$WORK_ABS/slice-iphonesimulator/LibTorrent.framework"

rm -rf "$DEST"
xcodebuild -create-xcframework \
  -framework "$WORK_ABS/slice-iphoneos/LibTorrent.framework" \
  -framework "$WORK_ABS/slice-iphonesimulator/LibTorrent.framework" \
  -output "$DEST"
echo "BTFETCH ok: $DEST ($(du -sh "$DEST" | cut -f1))"

# OpenSSL.xcframework 从 SPM checkout 拷出（与 LibTorrent 链接的同一份）
OPENSSL_SRC="$(find "$WORK_ABS/DerivedData-iphoneos/SourcePackages/checkouts/OpenSSL/Frameworks" -maxdepth 1 -name 'OpenSSL.xcframework' | head -n 1)"
test -n "$OPENSSL_SRC"
rm -rf "$OPENSSL_DEST"
cp -R "$OPENSSL_SRC" "$OPENSSL_DEST"
echo "BTFETCH ok: $OPENSSL_DEST ($(du -sh "$OPENSSL_DEST" | cut -f1))"

mkdir -p "$VENDOR_CACHE"
rm -rf "$VENDOR_CACHE/LibTorrent.xcframework" "$VENDOR_CACHE/OpenSSL.xcframework"
cp -R "$DEST" "$OPENSSL_DEST" "$VENDOR_CACHE/"
echo "BTFETCH cached: $VENDOR_CACHE/LibTorrent.xcframework + OpenSSL.xcframework"
