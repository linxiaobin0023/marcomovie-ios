#!/bin/bash
# Xcode Run Script 构建阶段：把 CSP JVM 资源装进 .app。
# 在 project.yml 里以 postBuildScripts 挂载（CSP JVM 块），须在
# Copy Bundle Resources 之后、签名之前执行；target 需
# ENABLE_USER_SCRIPT_SANDBOXING=NO。
#
# 资源布局（NativeJvmRuntime.ensureStarted 按此取，java.home = App 根）：
#   <App>.app/lib/lib/modules（+ lib/modules 硬链接）+ <App>.app/release
#       ← Vendor/OpenJDK/java_bundle-<device|simulator>（按平台二选一，
#         避免两个 30MB 都进包）。HotSpot boot path 按可执行文件相对
#         路径探测：java.home/lib/modules 子目录与单独 lib/modules 均
#         "Failed setting boot class path"，lib/lib/modules 才过
#         （2026-12-18 模拟器实测，上游示例同此放法）。lib/modules
#         硬链接供 java.home=<App 根> 的 Java 侧路径使用。
#   <App>.app/host.jar
#       ← build/host.jar（scripts/build-host-jar.sh 产物，ci-build 先行构建）
#   （java.util.logging shim 在 host.jar 内，JvmBridge 点火后以
#     JNI DefineClass(NULL) 定义到 bootstrap；禁止
#     -Xbootclasspath/a:logging.jar，HotSpot 打开 bootstrap
#     zip 崩溃，2026-12-19 模拟器实测）
#   <App>.app/lib/tzdb.dat + lib/security/cacerts
#       ← build/tzdb.dat + build/cacerts（build-host-jar.sh 从构建
#         JDK staging；java_bundle 无，缺 tzdb 时 java.time 初始化
#         抛 Error，缺 cacerts 时 HTTPS 无信任根）
#   <App>.app/conf/security/java.security
#       ← scripts/csp-java.security（java_bundle 无 conf/，缺此文件
#         sun.security.jca.Providers 初始化抛 InternalError，
#         2026-12-18 模拟器实测 convertDex 阶段失败）
set -euo pipefail

case "${PLATFORM_NAME:-}" in
  iphonesimulator) BUNDLE_KIND="simulator" ;;
  iphoneos)        BUNDLE_KIND="device" ;;
  *)
    case "${SDKROOT:-}" in
      *iphonesimulator*) BUNDLE_KIND="simulator" ;;
      *)                 BUNDLE_KIND="device" ;;
    esac
    ;;
esac

SRC_BUNDLE="$PROJECT_DIR/Vendor/OpenJDK/java_bundle-$BUNDLE_KIND"
HOST_JAR="$PROJECT_DIR/build/host.jar"
DEST="${CODESIGNING_FOLDER_PATH:-$TARGET_BUILD_DIR/$WRAPPER_NAME}"

if [ ! -f "$SRC_BUNDLE/lib/modules" ]; then
  echo "error: 缺 $SRC_BUNDLE/lib/modules，先跑 scripts/fetch-openjdk.sh" >&2
  exit 1
fi
if [ ! -s "$HOST_JAR" ]; then
  echo "error: 缺 $HOST_JAR，先跑 scripts/build-host-jar.sh（需 JDK 17）" >&2
  exit 1
fi
if [ ! -d "$DEST" ]; then
  echo "error: 缺 $DEST（CSPRuntime.framework 尚未生成？）" >&2
  exit 1
fi

# OpenJDK Zero 的 os::jvm_path() 经 dladdr 定位 CSPRuntime.framework/CSPRuntime 后，
# 按相对路径探测 <CSPRuntime.framework>/lib/lib/modules；全部资源直接装入 CSPRuntime.framework
# 自身构建产物（随后由主 target Embed Frameworks 原样带入 .app 并封签），
# 同时兼容真机、模拟器、LiveContainer 与 xcodebuild test 的 DYLD_FRAMEWORK_PATH。
rm -rf "$DEST/java.home" "$DEST/lib" "$DEST/conf" "$DEST/release" "$DEST/host.jar"
mkdir -p "$DEST/lib/lib"
cp "$SRC_BUNDLE/lib/modules" "$DEST/lib/lib/modules"
# 用相对软链代替硬链接：zip/IPA 不支持硬链接，硬链接会让 30MB 的 modules 被打包两份白占 9.3MB IPA。
# 配合 ci-build.sh 的 `cp -a` 与 `zip -y`，IPA 与安装后的 APFS 均仅存一份实体文件。
ln -sf "lib/modules" "$DEST/lib/modules"
[ -f "$SRC_BUNDLE/release" ] && cp "$SRC_BUNDLE/release" "$DEST/release"
cp "$HOST_JAR" "$DEST/host.jar"
for f in tzdb.dat cacerts; do
  if [ ! -s "$PROJECT_DIR/build/$f" ]; then
    echo "error: 缺 build/$f，先跑 scripts/build-host-jar.sh" >&2
    exit 1
  fi
done
cp "$PROJECT_DIR/build/tzdb.dat" "$DEST/lib/tzdb.dat"
mkdir -p "$DEST/lib/security"
cp "$PROJECT_DIR/build/cacerts" "$DEST/lib/security/cacerts"
mkdir -p "$DEST/conf/security/policy/unlimited"
cp "$PROJECT_DIR/scripts/csp-java.security" "$DEST/conf/security/java.security"
# crypto.policy=unlimited 的策略文件（缺失时 JCE 初始化抛
# SecurityException: Can't read cryptographic policy directory）
cp "$PROJECT_DIR/scripts/csp-crypto-policy/unlimited/"*.policy \
  "$DEST/conf/security/policy/unlimited/"

echo "CSP JVM 资源已装入 ${DEST}（java_bundle-${BUNDLE_KIND} + host.jar $(du -h "$HOST_JAR" | cut -f1)）"
