#!/bin/bash
# MarcoMovie CSP host 桌面 JVM 验证：合成 spider（home/category/detail/
# search/play）+ 缺失类统计；若 build/dx-30.0.2.jar 存在，额外跑
# dx 生成 dex -> SpiderHost.convertDex -> 加载 converted.jar 全管线。
# 用法: bash scripts/test-host-jar.sh
set -euo pipefail
cd "$(dirname "$0")/.."

JDK_BIN=""
for cand in \
  ${JAVA_HOME:+"$JAVA_HOME/bin/javac"} \
  "$(command -v javac 2>/dev/null || true)" \
  "$HOME/.local/jdk17/bin/javac" \
  "$HOME/.local/jdk17/Contents/Home/bin/javac"; do
  if [ -n "$cand" ] && [ -x "$cand" ] && "$cand" -version >/dev/null 2>&1; then
    JDK_BIN="$(dirname "$cand")"
    break
  fi
done
if [ -z "$JDK_BIN" ]; then
  echo "HOSTTEST ERROR: 找不到 javac" >&2; exit 1
fi

bash scripts/build-host-jar.sh

WORK="$(mktemp -d /tmp/mm-hosttest.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
TEST_SRC="MarcoMovie/Engines/CSP/host/test"
mkdir -p "$WORK/spider-classes" "$WORK/test-classes" "$WORK/csp-work"

# 合成 spider 单独打 jar（模拟插件 converted.jar，父 loader 看 host）
"$JDK_BIN/javac" --release 8 -encoding UTF-8 -cp build/host.jar \
  -d "$WORK/spider-classes" \
  "$TEST_SRC/com/github/catvod/spider/Synthetic.java"
"$JDK_BIN/jar" cf "$WORK/synthetic-spider.jar" -C "$WORK/spider-classes" .

"$JDK_BIN/javac" --release 8 -encoding UTF-8 -cp build/host.jar \
  -d "$WORK/test-classes" \
  "$TEST_SRC/com/marcomovie/host/test/TestMain.java"

echo "== 合成 spider 直连验证 =="
"$JDK_BIN/java" -cp "build/host.jar:$WORK/test-classes" \
  com.marcomovie.host.test.TestMain \
  "$WORK/synthetic-spider.jar" "$WORK/csp-work"

DX_JAR="${MM_DX_JAR:-build/dx-30.0.2.jar}"
if [ -s "$DX_JAR" ]; then
  echo "== dex 管线验证（dx 生成 dex -> convertDex -> 加载）=="
  mkdir -p "$WORK/dex-jar"
  "$JDK_BIN/java" -cp "$DX_JAR" com.android.dx.command.Main \
    --dex --output="$WORK/dex-jar/classes.dex" "$WORK/synthetic-spider.jar"
  "$JDK_BIN/jar" cf "$WORK/synthetic-dex.jar" -C "$WORK/dex-jar" classes.dex
  "$JDK_BIN/java" -cp "build/host.jar:$WORK/test-classes" \
    com.marcomovie.host.test.TestMain \
    "$WORK/synthetic-dex.jar" "$WORK/csp-work-dex" "$WORK/converted.jar"
else
  echo "HOSTTEST SKIP dex 管线（无 ${DX_JAR}；从 dex-tools-v2.4.zip 的 lib/dx-30.0.2.jar 取）"
fi
echo "HOSTTEST OK"
