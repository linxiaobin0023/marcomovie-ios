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
#   <App>.app/lib/csp-modules/（java.logging 与 jdk.unsupported 的 bootstrap 类目录）
#       使用展开目录，避免 ios-tools 的 bootstrap ZIP 加载崩溃。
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
  echo "error: 缺 ${HOST_JAR}，先跑 scripts/build-host-jar.sh（需 JDK 17）" >&2
  exit 1
fi

rm -rf "$DEST/java.home" "$DEST/lib"
mkdir -p "$DEST/lib/lib"
cp "$SRC_BUNDLE/lib/modules" "$DEST/lib/lib/modules"
cp -al "$DEST/lib/lib/modules" "$DEST/lib/modules" 2>/dev/null \
  || cp "$SRC_BUNDLE/lib/modules" "$DEST/lib/modules"
[ -f "$SRC_BUNDLE/release" ] && cp "$SRC_BUNDLE/release" "$DEST/release"
cp "$HOST_JAR" "$DEST/host.jar"
for f in tzdb.dat cacerts blocked.certs public_suffix_list.dat default_local.policy default_US_export.policy; do
  if [ ! -s "$PROJECT_DIR/build/$f" ]; then
    echo "error: 缺 build/${f}，先跑 scripts/build-host-jar.sh" >&2
    exit 1
  fi
done
cp "$PROJECT_DIR/build/tzdb.dat" "$DEST/lib/tzdb.dat"
rm -f "$DEST/logging.jar"
python3 - "$PROJECT_DIR/Vendor/OpenJDK" "$DEST/lib/csp-modules" <<'PYEOF'
import sys, zipfile
from pathlib import Path
for name in ('java.logging', 'jdk.unsupported'):
    with zipfile.ZipFile(Path(sys.argv[1]) / (name + '.jmod')) as module:
        for entry in module.namelist():
            if not entry.startswith(('classes/java/', 'classes/sun/')) or entry.endswith('/'):
                continue
            target = Path(sys.argv[2]) / entry[len('classes/'):]
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(module.read(entry))
PYEOF
test -s "$DEST/lib/csp-modules/java/util/logging/Logger.class"
test -s "$DEST/lib/csp-modules/sun/misc/Unsafe.class"
mkdir -p "$DEST/lib/security"
cp "$PROJECT_DIR/build/"{cacerts,public_suffix_list.dat,blocked.certs} "$DEST/lib/security/"
mkdir -p "$DEST/conf/security/policy/unlimited"
cp "$PROJECT_DIR/build/"{default_US_export,default_local}.policy "$DEST/conf/security/policy/unlimited/"
cp "$PROJECT_DIR/scripts/csp-java.security" "$DEST/conf/security/java.security"

echo "CSP JVM 资源已装入 ${DEST}（java_bundle-$BUNDLE_KIND + host.jar $(du -h "$HOST_JAR" | cut -f1)）"
