#!/bin/bash
# MarcoMovie CSP host.jar 构建：javac --release 8 编译契约层/shim 源码，
# 三方库（Vendor/host-deps/*.jar）解包合并进单个 host.jar 随 App 打包。
# 用法: bash scripts/build-host-jar.sh
#   MM_HOST_JAR=/path/host.jar  指定输出（默认 build/host.jar）
#   JAVA_HOME=/path/to/jdk      指定 JDK（否则依次找 PATH、macOS java_home、
#                               ~/.local/jdk17 —— VM 无系统 JDK 时的本地安装）
# 依赖缺失时自动下载（Maven Central + dex2jar GitHub release）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
HOST_SRC="MarcoMovie/Engines/CSP/host/src"
DEPS_DIR="Vendor/host-deps"
OUT="${MM_HOST_JAR:-build/host.jar}"

# ---- 找 JDK ----
JAVAC=""
for cand in \
  ${JAVA_HOME:+"$JAVA_HOME/bin/javac"} \
  "$(command -v javac 2>/dev/null || true)" \
  "$HOME/.local/jdk17/bin/javac" \
  "$HOME/.local/jdk17/Contents/Home/bin/javac"; do
  # macOS /usr/bin/javac 无 JDK 时是 stub，必须验 -version 真能跑
  if [ -n "$cand" ] && [ -x "$cand" ] && "$cand" -version >/dev/null 2>&1; then
    JAVAC="$cand"
    break
  fi
done
if [ -z "$JAVAC" ] && [ -x /usr/libexec/java_home ] \
    && /usr/libexec/java_home >/dev/null 2>&1; then
  JAVAC="$(/usr/libexec/java_home)/bin/javac"
fi
if [ -z "$JAVAC" ]; then
  echo "HOSTJAR ERROR: 找不到 javac（装 JDK 17+ 或设 JAVA_HOME）" >&2
  exit 1
fi
JAR_TOOL="$(dirname "$JAVAC")/jar"
echo "HOSTJAR javac=$JAVAC ($("$JAVAC" -version 2>&1))"

# ---- 三方依赖（缺失自动下载）----
# Gson 钉 2.8.9（TVBox 时代版本）：2.11 的 TypeToken 直系子类校验会
# 拒绝 dex2jar 转换后的匿名子类（王二小真 jar 实测），旧版无此校验。
mkdir -p "$DEPS_DIR"
MAVEN="https://repo1.maven.org/maven2"
MAVEN_DEPS="
com/squareup/okhttp3/okhttp/4.12.0/okhttp-4.12.0.jar
com/squareup/okio/okio-jvm/3.9.0/okio-jvm-3.9.0.jar
org/jetbrains/kotlin/kotlin-stdlib/1.9.24/kotlin-stdlib-1.9.24.jar
org/jetbrains/annotations/13.0/annotations-13.0.jar
com/google/code/gson/gson/2.8.9/gson-2.8.9.jar
org/jsoup/jsoup/1.18.1/jsoup-1.18.1.jar
org/ow2/asm/asm/9.7.1/asm-9.7.1.jar
org/ow2/asm/asm-tree/9.7.1/asm-tree-9.7.1.jar
"
for path in $MAVEN_DEPS; do
  file="$DEPS_DIR/$(basename "$path")"
  if [ ! -s "$file" ]; then
    echo "HOSTJAR download $path"
    curl -fsSL -o "$file" "$MAVEN/$path"
  fi
done
# dex2jar 2.4 只保留内存转译实际用到的 4 个核心 jar（剔除未引用的 dex-tools/dex-writer/d2j-base-cmd）
DEX_JARS="dex-translator-v2.4.jar dex-reader-v2.4.jar dex-reader-api-v2.4.jar dex-ir-v2.4.jar"
NEED_DEX=0
for j in $DEX_JARS; do [ -s "$DEPS_DIR/$j" ] || NEED_DEX=1; done
if [ "$NEED_DEX" = "1" ]; then
  echo "HOSTJAR download dex-tools-v2.4.zip"
  # macOS mktemp 模板须以 XXXXXX 结尾，不能带 .zip 后缀
  TMP_ZIP="$(mktemp /tmp/dex-tools.XXXXXX).zip"
  curl -fsSL -o "$TMP_ZIP" \
    https://github.com/pxb1988/dex2jar/releases/download/v2.4/dex-tools-v2.4.zip
  python3 - "$TMP_ZIP" "$DEPS_DIR" $DEX_JARS <<'PYEOF'
import os, sys, zipfile
zip_path, dest, keep = sys.argv[1], sys.argv[2], set(sys.argv[3:])
z = zipfile.ZipFile(zip_path)
for name in z.namelist():
    base = os.path.basename(name)
    if base in keep:
        with open(os.path.join(dest, base), 'wb') as f:
            f.write(z.read(name))
        print('HOSTJAR extracted', base)
PYEOF
  rm -f "$TMP_ZIP"
fi

# ---- 编译 ----
WORK="$(mktemp -d /tmp/mm-hostjar.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/classes" "$(dirname "$OUT")"
find "$HOST_SRC" -name '*.java' > "$WORK/sources.txt"
echo "HOSTJAR sources=$(wc -l < "$WORK/sources.txt" | tr -d ' ')"
"$JAVAC" --release 8 -encoding UTF-8 \
  -cp "$DEPS_DIR/*" -d "$WORK/classes" @"$WORK/sources.txt"

# ---- 合并三方库（自有类优先，同名不覆盖；去签名/module-info）----
# 只合并清单内依赖：缓存目录可能残留旧版本 jar（如 gson-2.11），
# 全目录合并会按字母序让旧版先占位、新版被 dup 跳过。
KEEP_JARS=$(printf '%s\n' $MAVEN_DEPS $DEX_JARS | sed 's|.*/||')
python3 - "$WORK/classes" "$DEPS_DIR" $KEEP_JARS <<'PYEOF'
import os, sys, zipfile
classes, deps, keep = sys.argv[1], sys.argv[2], set(sys.argv[3:])
skip_suffixes = ('.SF', '.DSA', '.RSA')
merged = skipped = 0
for jar in sorted(os.listdir(deps)):
    if jar not in keep:
        continue
    z = zipfile.ZipFile(os.path.join(deps, jar))
    for name in z.namelist():
        if name.endswith('/') or name.endswith('module-info.class'):
            continue
        if name.startswith('META-INF/') and name.upper().endswith(skip_suffixes):
            continue
        dest = os.path.join(classes, name)
        if os.path.exists(dest):
            skipped += 1
            continue
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, 'wb') as f:
            f.write(z.read(name))
        merged += 1
print(f'HOSTJAR merged={merged} skipped_dup={skipped}')
PYEOF

# ---- 缺失模块补齐（iOS 镜像只有 java.base）----
# dex2jar 的 Dex2jar.to(Path) 内部走 zipfs FileSystem
# (FileSystems.newFileSystem jar:)，缺 jdk.zipfs 时 iOS 上
# convertDex 抛 IOException: cant find zipfs support；
# 只依赖 java.base，把构建 JDK 的 jdk.zipfs jmod 类提取合并
# 进 host.jar，另以 classpath services 注册 provider。
# jdk.unsupported 不走 jmod：构建 JDK 17 的 sun.misc.Unsafe
# 与 iOS JDK 27 快照内部字段错位（ARRAY_BOOLEAN_BASE_OFFSET
# 已移除，2026-12-19 模拟器 homeContent NoSuchFieldError），
# 改自有 shim 源码 host/src/sun/misc（反射委托
# jdk.internal.misc，版本无关），上方 javac 已编入。
# java.logging 不走 jmod：OkHttp TaskRunner 静态初始化要
# java/util/logging/Logger，缺失时 homeContent 抛
# NoClassDefFoundError（2026-12-19 模拟器实测）。shim 源码在
# host/src/java/util/logging，随 host.jar 分发（上方 javac 已
# 编入）；java.* 包不能由 app classloader 定义（Prohibited
# package name），-Xbootclasspath/a:logging.jar 又让 HotSpot
# 打开 bootstrap zip 崩溃（禁止再用），故 JvmBridge.c 点火后
# 经 JNI DefineClass(NULL loader) 定义到 bootstrap。
JDK_DIR="$(cd "$(dirname "$JAVAC")/.." && pwd)"
for mod in jdk.zipfs; do
  if [ ! -f "$JDK_DIR/jmods/$mod.jmod" ]; then
    echo "HOSTJAR ERROR: 缺 $JDK_DIR/jmods/$mod.jmod（需完整 JDK，非 JRE）" >&2
    exit 1
  fi
done
python3 - "$WORK/classes" "$JDK_DIR" <<'PYEOF2'
import os, sys, zipfile
classes, jdk = sys.argv[1], sys.argv[2]
for mod in ('jdk.zipfs',):
    z = zipfile.ZipFile(os.path.join(jdk, 'jmods', mod + '.jmod'))
    count = 0
    for name in z.namelist():
        if not name.startswith('classes/') or name.endswith('/'):
            continue
        rel = name[len('classes/'):]
        if rel == 'module-info.class':
            continue
        dest = os.path.join(classes, rel)
        if os.path.exists(dest):
            continue
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, 'wb') as f:
            f.write(z.read(name))
        count += 1
    print(f'HOSTJAR {mod} classes={count}')
svc = os.path.join(classes, 'META-INF/services/java.nio.file.spi.FileSystemProvider')
os.makedirs(os.path.dirname(svc), exist_ok=True)
existing = open(svc).read() if os.path.exists(svc) else ''
if 'jdk.nio.zipfs.ZipFileSystemProvider' not in existing:
    with open(svc, 'a') as f:
        f.write('jdk.nio.zipfs.ZipFileSystemProvider\n')
PYEOF2

# ---- java.home 运行时数据文件 staging（ios-tools java_bundle 无）----
# lib/tzdb.dat 缺失时 java.time 初始化抛 Error: FileNotFoundException
# (2026-12-18 模拟器 convertDex 114s 后实测)；lib/security/cacerts
# 缺失时 HTTPS 信任库为空。两者从构建 JDK 拷贝到 build/，
# scripts/csp-xcode-postbuild.sh 装入 bundle lib/ 对应位置。
mkdir -p build
cp "$JDK_DIR/lib/tzdb.dat" build/tzdb.dat
cp "$JDK_DIR/lib/security/cacerts" build/cacerts
echo "HOSTJAR staged build/tzdb.dat build/cacerts"

# 使用 deflate-9 最高压缩打包 host.jar，比默认 jar cf 更紧凑
python3 - "$WORK/classes" "$OUT" <<'PYEOF3'
import os, sys, zipfile
root_dir, out_jar = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out_jar, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for cur, dirs, files in os.walk(root_dir):
        dirs.sort()
        for fn in sorted(files):
            full = os.path.join(cur, fn)
            rel = os.path.relpath(full, root_dir)
            zf.write(full, rel)
PYEOF3
# java.util.logging shim 必须在 host.jar 内（JvmBridge DefineClass 载体）
LOGGING_CLASSES=$("$JAR_TOOL" tf "$OUT" | grep -c '^java/util/logging/.*\.class$' || true)
if [ "$LOGGING_CLASSES" -lt 10 ]; then
  echo "HOSTJAR ERROR: host.jar 内 java/util/logging shim 类不足: $LOGGING_CLASSES" >&2
  exit 1
fi
echo "HOSTJAR OK $OUT $(du -h "$OUT" | cut -f1) classes=$("$JAR_TOOL" tf "$OUT" | grep -c '\.class$') logging_shim=$LOGGING_CLASSES"
