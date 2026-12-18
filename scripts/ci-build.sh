#!/bin/bash
# MarcoMovie iOS CI 构建脚本：由 .github/workflows/build-ipa.yml 调用。
# 构建逻辑全部放这里，Muse 可直接修改；workflow 文件保持极简外壳不再变动。
#
# 提速要点（2026-12-18）：
# 1) fetch-python 与 XcodeGen 安装并行；Vendor 缓存到 $HOME/.cache 复用
#    （注意：GitHub runner 是临时机，跨 run 命中需 workflow 里加 actions/cache，
#     本脚本只保证同机复用与缓存目录就绪）。
# 2) 真机 Release 构建与模拟器 build-for-testing 并行（不同 DerivedData）；
#    单测改 test-without-building 复用产物，不再第三次编译。
# 3) 五份配置自测各开一个克隆模拟器并行跑；单测与配置自测并行。
# 4) 每步打印 [TIMING] 耗时，下轮可直接定位瓶颈。
set -euo pipefail

# 任何 set -e 早退都发 CIERROR annotation（行号+命令+各日志尾部），
# 免得像 run #24 那样 6 秒失败却无 BUILDERROR 可读。
trap 'rc=$?; echo "::error title=CIERROR::exit=$rc line=$LINENO cmd=$BASH_COMMAND"; for f in fetch-python.log build.log sim-build.log; do if [ -f "$f" ]; then echo "--- tail $f ---"; tail -n 15 "$f"; fi; done' ERR
# snapshot 推送不带文件模式，脚本可执行位会丢；统一补齐并一律用 bash 调用。
chmod +x scripts/*.sh 2>/dev/null || true

CI_T0=$(date +%s)
STEP_T0=$CI_T0
step() {
  local now; now=$(date +%s)
  echo "[TIMING] step=$1 elapsed_total=$((now - CI_T0))s prev_step=$((now - STEP_T0))s"
  STEP_T0=$now
  echo "== $1 =="
}

step "Xcode"
xcodebuild -version
ls /Applications | grep -i xcode || true

# ---------- fetch-python（后台）与 XcodeGen 安装并行 ----------
step "Fetch Python runtime + Install XcodeGen (parallel)"
VENDOR_CACHE="${MM_VENDOR_CACHE:-$HOME/.cache/marcomovie/vendor}"
fetch_python() {
  # 缓存命中：直接拷回 Vendor，跳过下载/解包/pip
  if [ ! -d Vendor/Python.xcframework ] && [ -d "$VENDOR_CACHE/Python.xcframework" ] \
     && [ -d "$VENDOR_CACHE/python-packages/requests" ]; then
    echo "PYTHONFETCH cache hit: $VENDOR_CACHE"
    echo "::notice title=PYTHONFETCH::cache hit ($VENDOR_CACHE)，跳过下载"
    mkdir -p Vendor
    cp -R "$VENDOR_CACHE/Python.xcframework" Vendor/
    cp -R "$VENDOR_CACHE/python-packages" Vendor/
    return 0
  fi
  echo "::notice title=PYTHONFETCH::cache miss，执行 fetch-python.sh（产物将写入 $VENDOR_CACHE）"
  if bash scripts/fetch-python.sh; then
    # 回填缓存（同机后续 run/重跑复用；跨 run 需 workflow actions/cache 持久化该目录）
    mkdir -p "$VENDOR_CACHE"
    rm -rf "$VENDOR_CACHE/Python.xcframework" "$VENDOR_CACHE/python-packages"
    cp -R Vendor/Python.xcframework "$VENDOR_CACHE/" 2>/dev/null || true
    cp -R Vendor/python-packages "$VENDOR_CACHE/" 2>/dev/null || true
    return 0
  fi
  return 1
}
set +e
fetch_python > fetch-python.log 2>&1 &
FETCH_PID=$!
if command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen already installed: $(xcodegen --version)"
else
  brew install xcodegen
fi
wait $FETCH_PID
FETCH_STATUS=$?
set -e
# 拉取失败不阻塞主构建：剥离 project.yml 的 PYTHON ENGINE 块
# （去掉 XCFramework 依赖/postbuild/MM_PYTHON_ENGINE 条件），
# Python 源降级为占位引擎，其余功能照常构建。
if [ "$FETCH_STATUS" -ne 0 ]; then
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
else
  grep -E "PYTHONFETCH|完成" fetch-python.log || true
fi

step "Generate Xcode project"
xcodegen generate

if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

# ---------- 选模拟器（单测/冒烟用主模拟器） ----------
SIM_UDID=$(xcrun simctl list devices available | grep -E "iPhone" | head -n 1 | grep -oE "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}" || true)
echo "SIMTEST simulator: $SIM_UDID"

# ---------- 真机 Release 与模拟器 build-for-testing 并行 ----------
step "Build device Release + simulator build-for-testing (parallel)"
set +e
xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  build > build.log 2>&1 &
DEVICE_PID=$!
SIM_BUILD=1
if [ -n "$SIM_UDID" ]; then
  xcodebuild build-for-testing -project MarcoMovie.xcodeproj -scheme MarcoMovie \
    -configuration Debug -sdk iphonesimulator -destination "id=$SIM_UDID" \
    -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO \
    > sim-build.log 2>&1 &
  SIM_PID=$!
  wait $SIM_PID; SIM_BUILD=$?
fi
wait $DEVICE_PID; BUILD_STATUS=$?
set -e
tail -n 5 build.log || true
echo "SIMTEST simulator build exit: $SIM_BUILD"
if [ "$SIM_BUILD" -ne 0 ] && [ -f sim-build.log ]; then grep -E "error:" sim-build.log | head -n 30 || true; fi
if [ "$BUILD_STATUS" -ne 0 ]; then
  echo "BUILD FAILED (exit $BUILD_STATUS). Last errors:"
  grep -E "error:" build.log | head -n 50 || true
  ERRORS=$(grep -E "error:" build.log | head -n 20 | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-3000)
  if [ -z "$ERRORS" ]; then ERRORS="no error: lines; build.log tail: $(tail -n 20 build.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2500)"; fi
  echo "::error title=BUILDERROR::$ERRORS"
  exit "$BUILD_STATUS"
fi

step "Package IPA"
APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
echo "App: $APP_PATH"
test -n "$APP_PATH"
rm -rf build/Payload MarcoMovie.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
# -1 快速压缩：IPA 略大但打包明显更快，artifact 上传差可忽略
(cd build && zip -qr -1 ../MarcoMovie.ipa Payload)
ls -lh MarcoMovie.ipa

# ---------- 模拟器冒烟 + 单测 + 配置自测 ----------
# 全部 report-only，不阻塞 IPA 产出。单测在主模拟器跑，
# 配置自测每份一个新建模拟器并行跑，两者互不干扰。
step "Simulator smoke + unit tests + config tests (parallel, report-only)"
set +e
if [ -n "$SIM_UDID" ] && [ "$SIM_BUILD" -eq 0 ]; then
  SIM_APP=$(find build/SimDerivedData/Build/Products/Debug-iphonesimulator -maxdepth 1 -name "*.app" | head -n 1)
  echo "SIMTEST sim app: $SIM_APP"
  xcrun simctl boot "$SIM_UDID" 2>/dev/null
  xcrun simctl bootstatus "$SIM_UDID" -b
  xcrun simctl install "$SIM_UDID" "$SIM_APP"
  echo "SIMTEST install exit: $?"
  xcrun simctl launch "$SIM_UDID" app.marcomovie.ios
  echo "SIMTEST launch exit: $?"
  # 轮询进程存活（最多 5 秒），不再固定 sleep 5
  for _ in 1 2 3 4 5; do
    if xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -qi marcomovie; then break; fi
    sleep 1
  done
  xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -i marcomovie
  echo "SIMTEST process check done"
  xcrun simctl io "$SIM_UDID" screenshot sim-screenshot.png && ls -lh sim-screenshot.png
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "SIMTEST no crash reports"
  xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null

  # 单测后台跑（test-without-building 复用 build-for-testing 产物）
  (
    UT_T0=$(date +%s)
    xcodebuild test-without-building -project MarcoMovie.xcodeproj -scheme MarcoMovie \
      -destination "id=$SIM_UDID" -derivedDataPath build/SimDerivedData \
      CODE_SIGNING_ALLOWED=NO > sim-test.log 2>&1
    echo "$? $(( $(date +%s) - UT_T0 ))" > sim-test.exit
  ) &
  UNIT_PID=$!

  # 配置自测：每份订阅一个独立模拟器并行
  echo "== Config compatibility test (parallel, report-only) =="
  CFG_T0=$(date +%s)
  # 解析可创建的 runtime 与 device type
  SIM_RUNTIME=$(xcrun simctl list runtimes | grep -iE "^iOS" | tail -n 1 | grep -oE "com\.apple\.CoreSimulator\.SimRuntime\.[A-Za-z0-9.-]+" | head -n 1)
  SIM_DEVTYPE=$(xcrun simctl list devicetypes | grep -E "^iPhone" | tail -n 1 | grep -oE "com\.apple\.CoreSimulator\.SimDeviceType\.[A-Za-z0-9.-]+" | head -n 1)
  echo "CONFIGTEST runtime=$SIM_RUNTIME devicetype=$SIM_DEVTYPE"

  # 单份配置在指定模拟器上跑，结果（含 annotation）写到独立日志，汇总时按序输出
  run_config() {
    local idx="$1" url="$2" udid="$3" log="$4"
    {
      echo "CONFIGTEST === $url (sim $udid) ==="
      xcrun simctl boot "$udid" 2>/dev/null
      xcrun simctl bootstatus "$udid" -b
      xcrun simctl install "$udid" "$SIM_APP"
      local container
      container=$(xcrun simctl get_app_container "$udid" app.marcomovie.ios data)
      echo "CONFIGTEST container: $container"
      if [ -z "$container" ]; then
        echo "CONFIGTEST no container (install failed?)"
        return 0
      fi
      rm -f "$container/Documents/config-test.json"
      xcrun simctl terminate "$udid" app.marcomovie.ios 2>/dev/null
      xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url"
      echo "CONFIGTEST launch exit: $?"
      local waited=0
      while [ "$waited" -lt 600 ]; do
        if [ -f "$container/Documents/config-test.json" ] && \
           grep -q '"done":true' "$container/Documents/config-test.json"; then
          break
        fi
        sleep 3
        waited=$((waited + 3))
      done
      echo "CONFIGTEST waited ${waited}s"
      if [ -f "$container/Documents/config-test.json" ]; then
        python3 - "$container/Documents/config-test.json" <<'PYEOF' || cat "$container/Documents/config-test.json"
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
        tail -n 30 "$container/Documents/marcomovie.log" 2>/dev/null || true
      fi
      xcrun simctl terminate "$udid" app.marcomovie.ios 2>/dev/null
    } > "$log" 2>&1
  }

  if [ -f scripts/config-test-urls.txt ]; then
    mkdir -p build/config-logs
    CFG_IDX=0
    CFG_PIDS=""
    CREATED_SIMS=""
    FALLBACK_LIST=""
    while IFS= read -r CFG_URL || [ -n "$CFG_URL" ]; do
      case "$CFG_URL" in ''|'#'*) continue ;; esac
      CFG_IDX=$((CFG_IDX + 1))
      CFG_LOG="build/config-logs/config-$CFG_IDX.log"
      CFG_SIM=""
      if [ -n "$SIM_RUNTIME" ] && [ -n "$SIM_DEVTYPE" ]; then
        CFG_SIM=$(xcrun simctl create "MM-CFG-$CFG_IDX" "$SIM_DEVTYPE" "$SIM_RUNTIME" 2>/dev/null)
      fi
      if [ -n "$CFG_SIM" ]; then
        CREATED_SIMS="$CREATED_SIMS $CFG_SIM"
        run_config "$CFG_IDX" "$CFG_URL" "$CFG_SIM" "$CFG_LOG" &
        CFG_PIDS="$CFG_PIDS $!"
      else
        # 建模拟器失败：退回主模拟器串行（等单测跑完后执行，避免抢 App 进程）
        echo "CONFIGTEST create simulator failed for #$CFG_IDX, fallback to main sim (serial)"
        FALLBACK_LIST="$FALLBACK_LIST $CFG_IDX|$CFG_URL"
      fi
    done < scripts/config-test-urls.txt
    # 等全部并行配置完成
    for pid in $CFG_PIDS; do wait "$pid" 2>/dev/null; done
    # 串行兜底（主模拟器，需先等单测结束）
    if [ -n "$FALLBACK_LIST" ]; then
      wait $UNIT_PID 2>/dev/null
      for entry in $FALLBACK_LIST; do
        fb_idx="${entry%%|*}"; fb_url="${entry#*|}"
        run_config "$fb_idx" "$fb_url" "$SIM_UDID" "build/config-logs/config-$fb_idx.log"
      done
    fi
    # 按订阅顺序汇总输出（annotation 在此统一发出，格式不变）
    for log in $(ls build/config-logs/config-*.log 2>/dev/null | sort -t- -k3 -n); do
      cat "$log"
    done
    # 清理新建模拟器
    for sim in $CREATED_SIMS; do
      xcrun simctl shutdown "$sim" 2>/dev/null
      xcrun simctl delete "$sim" 2>/dev/null
    done
  else
    echo "CONFIGTEST skipped: no urls file"
  fi
  echo "[TIMING] config_tests_wall=$(( $(date +%s) - CFG_T0 ))s"

  # 收单测结果
  wait $UNIT_PID 2>/dev/null
  UNIT_EXIT=1; UNIT_SECS=0
  if [ -f sim-test.exit ]; then read -r UNIT_EXIT UNIT_SECS < sim-test.exit; fi
  echo "SIMTEST unit test exit: $UNIT_EXIT (${UNIT_SECS}s, ran parallel with config tests)"
  grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log 2>/dev/null | tail -n 30
  UNIT_SUMMARY=$(grep -E "Executed [0-9]+ tests|error:" sim-test.log 2>/dev/null | tail -n 5 | tr '\n' ' ' | sed 's/%/%25/g')
  echo "::notice title=UNITTEST::exit=$UNIT_EXIT $UNIT_SUMMARY"
  xcrun simctl shutdown "$SIM_UDID" 2>/dev/null
else
  echo "SIMTEST no simulator available or simulator build failed (exit $SIM_BUILD)"
fi
set -e
step "Done"
echo "[TIMING] total=$(( $(date +%s) - CI_T0 ))s"
