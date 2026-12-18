#!/usr/bin/env bash
# 下载 Gluon/openjdk-mobile ios-tools 的 OpenJDK iOS 预构建产物（CSP 线）。
# 用法：scripts/fetch-openjdk.sh [--device-only] [--with-exploded]
# 产物（均不入库，.gitignore 已排除 Vendor/）：
#   Vendor/OpenJDK/OpenJDK.xcframework/   静态库 XCFramework
#       ios-arm64/libdevice.a             真机 arm64（26.8MB，957 个 .o）
#       ios-arm64_x86_64-simulator/libsim.a
#                                         模拟器 fat：arm64 切片为完整 JVM，
#                                         x86_64 切片只有 libffi 空壳（不可用）
#       */Headers/jni.h 等                JNI 头文件（两切片相同）
#   Vendor/OpenJDK/java_bundle-device/    java.home 形态：release + lib/modules
#   Vendor/OpenJDK/java_bundle-simulator/   （jimage，仅 java.base 一个模块）
#   Vendor/OpenJDK/{java.logging,jdk.unsupported}.jmod  OkHttp / Gson 所需的 JDK 27 类
#   Vendor/OpenJDK/java.base-{device,simulator}/java.base/
#                                         仅 --with-exploded 时下载的展开式
#                                         java.base（7666 文件，见下方警告）
#   Vendor/OpenJDK/.downloads/*.zip       下载缓存（sha256 校验后复用）
#
# 版本钉死说明（2026-12-18 核实）：
# ios-tools 只有滚动的 snapshot 预发布（每日 cron 构建 openjdk/mobile
# master），没有语义化版本。当前 snapshot 资产冻结于 2026-03-15
# （上游每日构建其后失败/停摆，最近一次 run 2026-09-23 失败），
# 内容为 OpenJDK 27-internal（class major 71，Zero 解释器）。
# 因此按资产 sha256 钉死：上游若恢复构建并覆盖 snapshot 资产，
# 本脚本会因校验失败而停下，届时人工核对新产物后更新下面三行哈希。
# XCFramework 与两个 java_bundle 是同一次构建（2026-03-15）的配对产物，
# 必须一起用；java.base-*.zip 是 2026-02-10 的旧构建残留（现 workflow
# 已不再上传展开式），与当前 XCFramework 不是同批，仅作对照/兜底，
# 默认不下载。
#
# 集成要点（详见 scripts/openjdk-接入说明.md）：
#   - project.yml: framework Vendor/OpenJDK/OpenJDK.xcframework
#     embed: false, link: true；sdk: libz.tbd；OTHER_LDFLAGS: -lc++
#     （未定义符号分析：CoreFoundation/libSystem 由系统自动链，
#       额外只需 libz + libc++；无 Foundation/Security 依赖）
#   - ENABLE_DEBUG_DYLIB: NO（上游示例工程如此设置）
#   - 起 JVM 前先调 loadfunctions()（symbol_keeper.o，强制保留
#     libjava/libnet/libnio/libzip/libjimage 的 JNI 注册符号），
#     再 JNI_CreateJavaVM；不需要 -ObjC
#   - java_bundle 按平台选 device/simulator，整目录作 bundle 资源，
#     启动传 -Djava.home=<bundle 内该目录>（含 lib/modules）
#   - 对象文件 minos：真机 17.5 / 模拟器 18.2（sdk 17.5），高于工程
#     部署目标 16.0，链接时 ld 会警告；上游示例 deploymentTarget
#     15.0 照样链。真机 iOS < 17.5 能否跑需实测（见接入说明）
set -euo pipefail
cd "$(dirname "$0")/.."

BASE_URL="https://github.com/openjdk-mobile/ios-tools/releases/download/snapshot"
# 资产名:sha256（2026-03-15 snapshot，与 GitHub API digest 一致）
ASSETS=(
  "OpenJDK.xcframework.zip:ae8e22142e45e5c1e9e8e3541829f3cc00584658eb21eeeb0d3612e3fbaf7c9f"
  "java_bundle-device.zip:37387a48bdd7f1ce1d3a38e88356e61288673c91b42ef27cf1b71d27e05cc54a"
  "java_bundle-simulator.zip:b88598422fad02b0926267becfe9bd6b51e3e57d188ef524105223a4bf7cee90"
)
EXPLODED_ASSETS=(
  "java.base-device.zip:af099f41010c4ceffd21231ae7d40b7c292190ab44c19616077545ae609f8c8d"
  "java.base-simulator.zip:5b0e75dbd88dd4f35f3108b263969d311ed697c1397a3fd0a247505acf91e49a"
)

DEVICE_ONLY=0
WITH_EXPLODED=0
for arg in "$@"; do
  case "$arg" in
    --device-only) DEVICE_ONLY=1 ;;
    --with-exploded) WITH_EXPLODED=1 ;;
    *) echo "未知参数：${arg}（支持 --device-only / --with-exploded）" >&2; exit 2 ;;
  esac
done
if [ "$DEVICE_ONLY" = 1 ]; then
  # 只打真机包时跳过模拟器 java_bundle（XCFramework 本身含两切片，不拆）
  ASSETS=("${ASSETS[0]}" "${ASSETS[1]}")
  EXPLODED_ASSETS=("${EXPLODED_ASSETS[0]}")
fi
if [ "$WITH_EXPLODED" = 1 ]; then
  ASSETS+=("${EXPLODED_ASSETS[@]}")
fi

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

DEST="Vendor/OpenJDK"
mkdir -p "$DEST/.downloads"

for entry in "${ASSETS[@]}"; do
  file="${entry%%:*}"
  want="${entry##*:}"
  zip="$DEST/.downloads/$file"
  if [ -f "$zip" ] && [ "$(sha256_of "$zip")" = "$want" ]; then
    echo "缓存命中 $file"
  else
    echo "下载 $BASE_URL/$file"
    curl -fsSL --retry 3 -o "$zip.tmp" "$BASE_URL/$file"
    got="$(sha256_of "$zip.tmp")"
    if [ "$got" != "$want" ]; then
      echo "错误：$file sha256 不符" >&2
      echo "  期望 $want" >&2
      echo "  实际 $got" >&2
      echo "上游 snapshot 可能已被新构建覆盖；人工核对产物后更新本脚本哈希再重试。" >&2
      rm -f "$zip.tmp"
      exit 1
    fi
    mv "$zip.tmp" "$zip"
  fi

  # 解包（幂等：目标已存在且完整则跳过；zip 内顶层目录名固定）
  case "$file" in
    OpenJDK.xcframework.zip)   out="$DEST/OpenJDK.xcframework";   probe="$out/ios-arm64/libdevice.a" ;;
    java_bundle-device.zip)    out="$DEST/java_bundle-device";    probe="$out/lib/modules" ;;
    java_bundle-simulator.zip) out="$DEST/java_bundle-simulator"; probe="$out/lib/modules" ;;
    java.base-device.zip)      out="$DEST/java.base-device";      probe="$out/java.base/module-info.class" ;;
    java.base-simulator.zip)   out="$DEST/java.base-simulator";   probe="$out/java.base/module-info.class" ;;
  esac
  if [ -f "$probe" ]; then
    echo "已解包 ${out}，跳过"
  else
    echo "解包 $file -> $out"
    mkdir -p "$out"
    # xcframework/bundle 的 zip 含顶层目录，解到 $DEST；展开式 java.base
    # 的 zip 顶层是 java.base/，解到 $out/ 下以区分 device/simulator
    case "$file" in
      java.base-*.zip) unzip -q -o "$zip" -d "$out" ;;
      *)               unzip -q -o "$zip" -d "$DEST" ;;
    esac
  fi
done

# 本机编译 host 的 JDK 17 日志类依赖已移除的 SharedSecrets.getJavaAWTAccess。
# iOS java.base 为 27。仅提取与其内部 API 匹配的日志和反射类，校验后缓存。
LOGGING_SHA=991e30a3b4093befa52f976658387e7c7b0b771488330ff92669e813949c1276
UNSUPPORTED_SHA=1b28d90d1ec1d97249632ae6285c9176a792040fbf8a33dc4a42cea46b8cd7af
modules_match() {
  [ -f "$1/java.logging.jmod" ] && [ "$(sha256_of "$1/java.logging.jmod")" = "$LOGGING_SHA" ] &&
    [ -f "$1/jdk.unsupported.jmod" ] && [ "$(sha256_of "$1/jdk.unsupported.jmod")" = "$UNSUPPORTED_SHA" ]
}
if ! modules_match "$DEST"; then
  TMP_DIR="$(mktemp -d "$DEST/.downloads/modules.XXXXXX")"
  trap 'rm -rf "$TMP_DIR"' EXIT
  echo "提取 OpenJDK 27.0.1.1 的 java.logging 和 jdk.unsupported 模块"
  curl -fsSL --retry 2 -o "$TMP_DIR/jdk.tar.gz" \
    https://download.java.net/java/GA/jdk27.0.1.1/c3a705caf5044be8aa0b09e62be69b20/4/GPL/openjdk-27.0.1.1_macos-aarch64_bin.tar.gz
  if [ "$(sha256_of "$TMP_DIR/jdk.tar.gz")" != ba98a8271a715587b25048096380d6d8ccfb38fb2edcd005cd40feb7e60189cc ]; then
    echo "OpenJDK 27 archive sha256 校验失败" >&2
    exit 1
  fi
  tar -xzf "$TMP_DIR/jdk.tar.gz" -C "$TMP_DIR" ./jdk-27.0.1.1.jdk/Contents/Home/jmods/{java.logging,jdk.unsupported}.jmod
  JMOD_DIR="$TMP_DIR/jdk-27.0.1.1.jdk/Contents/Home/jmods"
  modules_match "$JMOD_DIR" || { echo "OpenJDK jmod 校验失败" >&2; exit 1; }
  mv "$JMOD_DIR/"*.jmod "$DEST/"
fi

echo "完成："
du -sh "$DEST/OpenJDK.xcframework" "$DEST"/java_bundle-* 2>/dev/null || true
if [ "$WITH_EXPLODED" = 1 ]; then
  du -sh "$DEST"/java.base-* 2>/dev/null || true
fi
