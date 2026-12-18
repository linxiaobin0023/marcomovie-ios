#!/bin/bash
# MarcoMovie iOS CI 构建脚本：由 .github/workflows/build-ipa.yml 调用。
# 构建逻辑全部放这里，Muse 可直接修改；workflow 文件保持极简外壳不再变动。
set -euo pipefail

echo "== Xcode =="
xcodebuild -version
ls /Applications | grep -i xcode || true

echo "== Install XcodeGen =="
brew install xcodegen

echo "== Fetch Python runtime (BeeWare XCFramework) =="
# 拉取失败不阻塞主构建：剥离 project.yml 的 PYTHON ENGINE 块
# （去掉 XCFramework 依赖/postbuild/MM_PYTHON_ENGINE 条件），
# Python 源降级为占位引擎，其余功能照常构建。
if ! scripts/fetch-python.sh > fetch-python.log 2>&1; then
  tail -n 30 fetch-python.log || true
  FETCH_ERR=$(tail -n 15 fetch-python.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2000)
  echo "::warning title=PYTHONFETCH::fetch-python 失败，降级为无 Python 引擎构建。日志尾部: $FETCH_ERR"
  python3 - <<'PYEOF'
import re
src = open('project.yml', encoding='utf-8').read()
src = re.sub(r'[^\n]*# BEGIN PYTHON ENGINE.*?[^\n]*# END PYTHON ENGINE\n', '', src, flags=re.S)
open('project.yml', 'w', encoding='utf-8').write(src)
print('project.yml PYTHON ENGINE 块已剥离')
PYEOF
fi

echo "== Generate Xcode project =="
xcodegen generate

echo "== SwiftLint (optional) =="
if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

echo "== Build (unsigned) =="
set +e
xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build 2>&1 | tee build.log
BUILD_STATUS=${PIPESTATUS[0]}
set -e
if [ "$BUILD_STATUS" -ne 0 ]; then
  echo "BUILD FAILED (exit $BUILD_STATUS). Last errors:"
  grep -E "error:" build.log | head -n 50 || true
  ERRORS=$(grep -E "error:" build.log | head -n 20 | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-3000)
  echo "::error title=BUILDERROR::$ERRORS"
  exit "$BUILD_STATUS"
fi

echo "== Package IPA =="
APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
echo "App: $APP_PATH"
test -n "$APP_PATH"
rm -rf build/Payload MarcoMovie.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -qry ../MarcoMovie.ipa Payload)
ls -lh MarcoMovie.ipa

echo "== Simulator smoke test (report-only) =="
# 用云端 Mac 自带的 iOS 模拟器做自动冒烟：装 App、启动、查存活、跑单元测试。
# 结果以 SIMTEST 标记输出到日志；不阻塞 IPA 产出。
set +e
SIM_UDID=$(xcrun simctl list devices available | grep -E "iPhone" | head -n 1 | grep -oE "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}")
echo "SIMTEST simulator: $SIM_UDID"
if [ -n "$SIM_UDID" ]; then
  xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
    -configuration Debug -sdk iphonesimulator -destination "id=$SIM_UDID" \
    -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO build > sim-build.log 2>&1
  SIM_BUILD=$?
  echo "SIMTEST simulator build exit: $SIM_BUILD"
  if [ "$SIM_BUILD" -ne 0 ]; then grep -E "error:" sim-build.log | head -n 30; fi
  SIM_APP=$(find build/SimDerivedData/Build/Products/Debug-iphonesimulator -maxdepth 1 -name "*.app" | head -n 1)
  echo "SIMTEST sim app: $SIM_APP"
  xcrun simctl boot "$SIM_UDID" 2>/dev/null
  xcrun simctl bootstatus "$SIM_UDID" -b
  xcrun simctl install "$SIM_UDID" "$SIM_APP"
  echo "SIMTEST install exit: $?"
  xcrun simctl launch "$SIM_UDID" app.marcomovie.ios
  echo "SIMTEST launch exit: $?"
  sleep 5
  xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -i marcomovie
  echo "SIMTEST process check done"
  xcrun simctl io "$SIM_UDID" screenshot sim-screenshot.png && ls -lh sim-screenshot.png
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "SIMTEST no crash reports"
  echo "== Unit tests =="
  xcodebuild test -project MarcoMovie.xcodeproj -scheme MarcoMovie \
    -destination "id=$SIM_UDID" -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO > sim-test.log 2>&1
  UNIT_EXIT=$?
  echo "SIMTEST unit test exit: $UNIT_EXIT"
  grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log | tail -n 30
  UNIT_SUMMARY=$(grep -E "Executed [0-9]+ tests|error:" sim-test.log | tail -n 5 | tr '\n' ' ' | sed 's/%/%25/g')
  echo "::notice title=UNITTEST::exit=$UNIT_EXIT $UNIT_SUMMARY"
  echo "== Config compatibility test (report-only) =="
  # 逐份订阅：带 -MMConfigTest 参数启动 App，App 自动导入并试跑站点，
  # 结果写容器 Documents/config-test.json；轮询 done=true（上限 10 分钟/份）。
  CONTAINER=$(xcrun simctl get_app_container "$SIM_UDID" app.marcomovie.ios data)
  echo "CONFIGTEST container: $CONTAINER"
  if [ -n "$CONTAINER" ] && [ -f scripts/config-test-urls.txt ]; then
    while IFS= read -r CFG_URL || [ -n "$CFG_URL" ]; do
      case "$CFG_URL" in ''|'#'*) continue ;; esac
      echo "CONFIGTEST === $CFG_URL ==="
      rm -f "$CONTAINER/Documents/config-test.json"
      xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null
      xcrun simctl launch "$SIM_UDID" app.marcomovie.ios -MMConfigTest "$CFG_URL"
      echo "CONFIGTEST launch exit: $?"
      WAITED=0
      while [ "$WAITED" -lt 600 ]; do
        if [ -f "$CONTAINER/Documents/config-test.json" ] && \
           grep -q '"done":true' "$CONTAINER/Documents/config-test.json"; then
          break
        fi
        sleep 10
        WAITED=$((WAITED + 10))
      done
      echo "CONFIGTEST waited ${WAITED}s"
      if [ -f "$CONTAINER/Documents/config-test.json" ]; then
        python3 - "$CONTAINER/Documents/config-test.json" <<'PYEOF' || cat "$CONTAINER/Documents/config-test.json"
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
if r.get("importError"):
    print("CONFIGTEST import failed:", r["importError"])
print(f"CONFIGTEST summary total={r['totalSites']} tested={r['tested']} "
      f"ok={r['ok']} failed={r['failed']} skipped={r['skipped']} done={r['done']}")
for s in r["results"]:
    if s["status"] == "skipped":
        continue
    line = f"CONFIGTEST [{s['status']}] {s['name']} engine={s['engine']}"
    if s.get("itemCount") is not None:
        line += f" items={s['itemCount']}"
    if s.get("elapsedMs") is not None:
        line += f" elapsed={s['elapsedMs']}ms"
    if s.get("message"):
        line += f" error={s['message'][:300]}"
    print(line)
# 同时发 GitHub annotation（公开 API 可读，无需登录看日志）
def esc(t):
    return str(t).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
parts = [f"total={r['totalSites']} tested={r['tested']} ok={r['ok']} failed={r['failed']} skipped={r['skipped']}"]
# 引擎分布 + skipped 原因分布：全 skipped 的配置靠这个判读（CSP/Python/XML 占比）。
from collections import Counter
kinds = Counter(s["engine"] for s in r["results"])
if kinds:
    parts.append("kinds=" + ",".join(f"{k}:{v}" for k, v in kinds.most_common()))
skip_reasons = Counter(
    f"{s['engine']}/{str(s.get('message') or '')[:40]}"
    for s in r["results"] if s["status"] == "skipped")
if skip_reasons:
    parts.append("skipReasons=" + ",".join(f"{k}:{v}" for k, v in skip_reasons.most_common()))
# 全 skipped 时附样本 api 判读形态；正常配置不占 annotation 长度。
skipped_sample = [s for s in r["results"] if s["status"] == "skipped"][:5] if r["tested"] == 0 else []
for s in skipped_sample:
    parts.append(f"SKIP {s['name']} [{s['engine']}] api={str(s.get('api') or '')[:120]}")
if r.get("importError"):
    parts.append("importError=" + str(r["importError"])[:500])
for s in r["results"]:
    if s["status"] in ("failed", "error", "timeout"):
        parts.append(f"FAIL {s['name']} [{s['engine']}] {str(s.get('message') or '')[:200]}")
    elif s["status"] == "ok":
        parts.append(f"OK {s['name']} items={s.get('itemCount')}")
print("::notice title=CONFIGTEST::" + esc(" | ".join(parts)[:3000]))
PYEOF
      else
        echo "CONFIGTEST no report file (app crash or launch arg not received?)"
        tail -n 30 "$CONTAINER/Documents/marcomovie.log" 2>/dev/null || true
      fi
      xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null
    done < scripts/config-test-urls.txt
  else
    echo "CONFIGTEST skipped: no container or urls file"
  fi
  xcrun simctl shutdown "$SIM_UDID" 2>/dev/null
else
  echo "SIMTEST no simulator available"
fi
set -e
echo "== Done =="
