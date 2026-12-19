#!/bin/bash
# MarcoMovie iOS CI 构建脚本：由 .github/workflows/build-ipa.yml 调用。
# 构建逻辑全部放这里，Muse 可直接修改；workflow 文件保持极简外壳不再变动。
#
# 提速要点（2026-12-18）：
# 1) fetch-python 与 XcodeGen 安装并行；Vendor 缓存到 $HOME/.cache 复用
#    （注意：GitHub runner 是临时机，跨 run 命中需 workflow 里加 actions/cache，
#     本脚本只保证同机复用与缓存目录就绪）。
# 2) SwiftPM 先统一解析，再并行编译真机与模拟器（不同 DerivedData）；
#    单测改 test-without-building 复用产物，不再第三次编译。
# 3) 五份配置自测各开一个克隆模拟器并行跑；单测与配置自测并行。
# 4) 每步打印 [TIMING] 耗时，下轮可直接定位瓶颈。
set -euo pipefail

# 任何 set -e 早退都发 CIERROR annotation（行号+命令+各日志尾部），
# 免得像 run #24 那样 6 秒失败却无 BUILDERROR 可读。
trap 'rc=$?; echo "::error title=CIERROR::exit=$rc line=$LINENO cmd=$BASH_COMMAND"; for f in fetch-python.log fetch-csp.log build.log sim-build.log; do if [ -f "$f" ]; then echo "--- tail $f ---"; tail -n 15 "$f"; fi; done' ERR
mkdir -p build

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

# ---------- 运行时准备与 XcodeGen 安装并行 ----------
step "Fetch Python + OpenJDK/host.jar + Install XcodeGen (parallel)"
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
  echo "::notice title=PYTHONFETCH::cache miss，执行 fetch-python.sh（产物将写入 ${VENDOR_CACHE}）"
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
fetch_csp() {
  if [ "${MM_DISABLE_CSP:-0}" = 1 ]; then
    echo "CSPFETCH disabled (MM_DISABLE_CSP=1)"
    return 1
  fi
  bash scripts/fetch-openjdk.sh || return 1
  bash scripts/build-host-jar.sh || return 1
  test -s Vendor/OpenJDK/OpenJDK.xcframework/ios-arm64/libdevice.a || return 1
  test -s Vendor/OpenJDK/OpenJDK.xcframework/ios-arm64_x86_64-simulator/libsim.a || return 1
  test -s Vendor/OpenJDK/java_bundle-device/lib/modules || return 1
  test -s Vendor/OpenJDK/java_bundle-simulator/lib/modules || return 1
  test -s build/host.jar || return 1
  echo "CSPFETCH ok host.jar=$(du -h build/host.jar | cut -f1)"
}
fetch_python > fetch-python.log 2>&1 &
FETCH_PID=$!
fetch_csp > fetch-csp.log 2>&1 &
FETCH_CSP_PID=$!
if command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen already installed: $(xcodegen --version)"
else
  brew install xcodegen
fi
DISABLED=()
if ! wait "$FETCH_PID"; then
  tail -n 30 fetch-python.log || true
  FETCH_ERR=$(tail -n 15 fetch-python.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2000)
  echo "::warning title=PYTHONFETCH::fetch-python 失败，降级为无 Python 引擎构建。日志尾部: $FETCH_ERR"
  DISABLED+=("PYTHON ENGINE")
else
  grep -E "PYTHONFETCH|完成" fetch-python.log || true
fi
CSP_OK=1
if ! wait "$FETCH_CSP_PID"; then
  tail -n 30 fetch-csp.log || true
  echo "::warning title=CSPFETCH::降级为无 CSP JVM 构建，详见 fetch-csp.log"
  DISABLED+=("CSP JVM")
  CSP_OK=0
else
  grep -E 'CSPFETCH|HOSTJAR OK' fetch-csp.log || true
fi

step "Generate Xcode project"
# 降级只改临时 spec，且隔离 DerivedData，防止沿用上轮 postbuild 的 JVM 资源。
BUILD_DIR=build
if [ "${#DISABLED[@]}" -gt 0 ]; then
  BUILD_DIR="build/without-$(IFS=-; echo "${DISABLED[*]}" | tr -d ' ')"
  mkdir -p "$BUILD_DIR"
  python3 - "$BUILD_DIR/project.yml" "${DISABLED[@]}" <<'PYEOF'
import re, sys
from pathlib import Path
src = Path('project.yml').read_text(encoding='utf-8')
for block in sys.argv[2:]:
    pattern = rf'^[ \t]*# BEGIN {block}.*?^[ \t]*# END {block}\n'
    src, count = re.subn(pattern, '', src, flags=re.S | re.M)
    if not count:
        sys.exit(f'project.yml 缺少 {block} 标记')
Path(sys.argv[1]).write_text(src, encoding='utf-8')
PYEOF
  xcodegen generate --spec "$BUILD_DIR/project.yml" --project-root "$PWD" --project "$PWD"
else
  xcodegen generate
fi

if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

# ---------- 选模拟器（单测/冒烟用主模拟器） ----------
SIM_UDID=""
if [ "${MM_SIM_TESTS:-1}" = 1 ]; then
  SIM_UDID="${MM_SIM_UDID:-}"
  if [ -z "$SIM_UDID" ]; then
    SIM_UDID=$(xcrun simctl list devices available | grep -E "iPhone" | head -n 1 | grep -oE "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}" || true)
  fi
fi
echo "SIMTEST simulator: $SIM_UDID"

# SwiftPM 的二进制下载缓存由两套 DerivedData 共享。冷启动时两个解析器
# 并发写同一批 XCFramework 会同时失败（exit 74）。先让一个解析器完成，
# 然后所有构建及测试复用同一份 checkout、二进制和 Package.resolved。
XCODE_ARGS=(-project MarcoMovie.xcodeproj -scheme MarcoMovie)
if [ -n "$SIM_UDID" ]; then
  step "Resolve Swift packages"
  XCODE_ARGS+=(-clonedSourcePackagesDirPath "$PWD/$BUILD_DIR/SourcePackages")
  xcodebuild -resolvePackageDependencies "${XCODE_ARGS[@]}" \
    -derivedDataPath "$BUILD_DIR/DerivedData" > build.log 2>&1
  tail -n 8 build.log
  XCODE_ARGS+=(-disableAutomaticPackageResolution -skipPackageUpdates)
fi

# ---------- 真机 Release 与模拟器 build-for-testing 并行 ----------
step "Build device Release + simulator build-for-testing (parallel)"
xcodebuild "${XCODE_ARGS[@]}" \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  build > build.log 2>&1 &
DEVICE_PID=$!
SIM_BUILD=1
if [ -n "$SIM_UDID" ]; then
  xcodebuild build-for-testing "${XCODE_ARGS[@]}" \
    -configuration Debug -sdk iphonesimulator -destination "id=$SIM_UDID" \
    -derivedDataPath "$BUILD_DIR/SimDerivedData" \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO \
    > sim-build.log 2>&1 &
  SIM_PID=$!
  SIM_BUILD=0
  wait "$SIM_PID" || SIM_BUILD=$?
fi
BUILD_STATUS=0
wait "$DEVICE_PID" || BUILD_STATUS=$?
tail -n 5 build.log || true
if [ -n "$SIM_UDID" ]; then
  echo "SIMTEST simulator build exit: $SIM_BUILD"
  if [ "$SIM_BUILD" -ne 0 ]; then grep -E "error:" sim-build.log | head -n 30 || true; fi
fi
if [ "$BUILD_STATUS" -ne 0 ]; then
  echo "BUILD FAILED (exit $BUILD_STATUS). Last errors:"
  grep -E "error:" build.log | head -n 50 || true
  ERRORS=$(grep -m 20 -E "error:" build.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-3000 || true)
  if [ -z "$ERRORS" ]; then ERRORS="no error: lines; build.log tail: $(tail -n 20 build.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2500)"; fi
  echo "::error title=BUILDERROR::$ERRORS"
  exit "$BUILD_STATUS"
fi

step "Package IPA"
APP_PATH=$(find "$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos" -maxdepth 1 -name "*.app" | head -n 1)
echo "App: $APP_PATH"
test -n "$APP_PATH"
rm -rf build/Payload MarcoMovie.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
# -1 快速压缩：IPA 略大但打包明显更快，artifact 上传差可忽略
(cd build && zip -qr -1 ../MarcoMovie.ipa Payload)
ls -lh MarcoMovie.ipa
if [ "${MM_SIM_TESTS:-1}" != 1 ]; then
  step "Done (device IPA only)"
  exit 0
fi

# ---------- 模拟器冒烟 + 单测 + 配置自测 ----------
# 全部 report-only，不阻塞 IPA 产出。单测在主模拟器跑，
# 配置自测每份一个新建模拟器并行跑，两者互不干扰。
run_sim_report() {
  local udid="$1" file="$2" output="$3" attempt
  # 其他构建可能在自测期间关停模拟器。只重试启动失败或进程中途退出，
  # 插件返回错误、导入失败和整轮超时都保留原结果。
  for attempt in 1 2; do
    rm -f "$output" || return 1
    if [ "$attempt" -gt 1 ]; then
      echo "$file interrupted, restarting simulator and retrying once"
    fi
    xcrun simctl bootstatus "$udid" -b || continue
    xcrun simctl install "$udid" "$SIM_APP" || continue
    if collect_sim_report "$@"; then
      return 0
    elif [ "$?" -ne 2 ]; then
      break
    fi
  done
  echo "::warning title=SIMTEST::$file incomplete on $udid"
  return 1
}

collect_sim_report() {
  local udid="$1" file="$2" output="$3" timeout="$4"
  shift 4
  local container report launch pid start jar
  container=$(xcrun simctl get_app_container "$udid" app.marcomovie.ios data) || return 2
  [ -n "$container" ] || return 2
  report="$container/Documents/$file"
  xcrun simctl terminate "$udid" app.marcomovie.ios 2>/dev/null
  rm -f "$report" || return 1
  if [ "$1" = -MMCspTest ]; then
    jar="$2"
    if [[ "$jar" != http://* && "$jar" != https://* ]]; then
      # 模拟器 App 直接读取 Mac 的 Documents 可能触发 TCC，启动前复制到自身沙盒。
      cp "$jar" "$container/Documents/mm-csp-input.jar" || return 1
      set -- -MMCspTest "$container/Documents/mm-csp-input.jar" "$3" "$4"
    fi
  fi
  launch=$(xcrun simctl launch "$udid" app.marcomovie.ios "$@") || return 2
  pid="${launch##*: }"
  start=$SECONDS
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    if [ -f "$report" ]; then
      cp "$report" "$output" || break
      grep -Eq '"done"[[:space:]]*:[[:space:]]*true' "$output" && break
    fi
    if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
      echo "$file process exited early"
      return 2
    fi
    sleep 3
  done
  xcrun simctl terminate "$udid" app.marcomovie.ios 2>/dev/null
  [ -f "$report" ] && cp "$report" "$output"
  echo "$file waited $((SECONDS - start))s"
  [ -s "$output" ] && grep -Eq '"done"[[:space:]]*:[[:space:]]*true' "$output"
}

step "Simulator smoke + unit tests + config tests (parallel, report-only)"
set +e
trap - ERR
rm -f build/csp-test.json build/config-logs/config-[0-9]*.json build/config-logs/config-[0-9]*.log
if [ -n "$SIM_UDID" ] && [ "$SIM_BUILD" -eq 0 ]; then
  SIM_APP=$(find "$BUILD_DIR/SimDerivedData/Build/Products/Debug-iphonesimulator" -maxdepth 1 -name "*.app" | head -n 1)
  echo "SIMTEST sim app: $SIM_APP"
  if ! xcrun simctl bootstatus "$SIM_UDID" -b || ! xcrun simctl install "$SIM_UDID" "$SIM_APP"; then
    echo 'SIMTEST boot/install failed, skipping simulator tests'
    exit 0
  fi
  xcrun simctl launch "$SIM_UDID" app.marcomovie.ios
  echo "SIMTEST launch exit: $?"
  # 轮询进程存活（最多 5 秒），不再固定 sleep 5
  for _ in 1 2 3 4 5; do
    if xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -qi marcomovie; then break; fi
    sleep 1
  done
  xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -i marcomovie
  echo "SIMTEST process check done"
  xcrun simctl io "$SIM_UDID" screenshot build/sim-screenshot.png && ls -lh build/sim-screenshot.png
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "SIMTEST no crash reports"
  xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null

  # 单测后台跑（test-without-building 复用 build-for-testing 产物）
  rm -f build/sim-test.exit
  (
    UT_T0=$(date +%s)
    xcodebuild test-without-building "${XCODE_ARGS[@]}" \
      -destination "id=$SIM_UDID" -derivedDataPath "$BUILD_DIR/SimDerivedData" \
      CODE_SIGNING_ALLOWED=NO > sim-test.log 2>&1
    echo "$? $(( $(date +%s) - UT_T0 ))" > build/sim-test.exit
  ) &
  UNIT_PID=$!

  # 配置自测：每份订阅一个独立模拟器并行
  echo "== Config compatibility test (parallel, report-only) =="
  CFG_T0=$(date +%s)
  # 测试机与主模拟器使用同一机型和 iOS 版本，避免选到不兼容的旧机型。
  read -r SIM_RUNTIME SIM_DEVTYPE < <(xcrun simctl list devices available -j | python3 -c '
import json, sys
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for device in devices:
        if device["udid"] == sys.argv[1]:
            print(runtime, device["deviceTypeIdentifier"])
' "$SIM_UDID")
  echo "CONFIGTEST runtime=$SIM_RUNTIME devicetype=$SIM_DEVTYPE"

  # 单份配置在指定模拟器上跑，结果（含 annotation）写到独立日志，汇总时按序输出
  run_config() {
    local idx="$1" url="$2" udid="$3" log="$4" output="build/config-logs/config-$1.json"
    {
      echo "CONFIGTEST #$idx (sim $udid)"
      if run_sim_report "$udid" config-test.json "$output" "${MM_CONFIG_TEST_TIMEOUT:-1800}" -MMConfigTest "$url"; then
        python3 - "$output" <<'PYEOF'
import json, re, sys
from collections import Counter
def redact(value):
    return re.sub(r'https?://\S+', '[url]', str(value), flags=re.I)
r = json.load(open(sys.argv[1], encoding="utf-8"))
if r.get("importError"):
    print("CONFIGTEST import failed:", redact(r["importError"]))
print(f"CONFIGTEST summary total={r['totalSites']} tested={r['tested']} "
      f"ok={r['ok']} failed={r['failed']} skipped={r['skipped']} done={r['done']} "
      f"cspPrepareMs={r.get('cspPrepareMs')}")
for engine in sorted({s['engine'] for s in r['results']}):
    statuses = Counter(s['status'] for s in r['results'] if s['engine'] == engine)
    print(f"CONFIGTEST {engine} tested={statuses['ok'] + statuses['error']} "
          f"ok={statuses['ok']} failed={statuses['error']} skipped={statuses['skipped']}")
if 'missingClasses' in r:
    print("CONFIGTEST missing=", redact(r['missingClasses'][:10]))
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
    print(redact(line))
# 同时发 GitHub annotation（公开 API 可读，无需登录看日志）
def esc(t):
    return str(t).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
parts = [f"total={r['totalSites']} tested={r['tested']} ok={r['ok']} failed={r['failed']} skipped={r['skipped']}"]
# 引擎分布 + skipped 原因分布：全 skipped 的配置靠这个判读（CSP/Python/XML 占比）。
kinds = Counter(s["engine"] for s in r["results"])
if kinds:
    parts.append("kinds=" + ",".join(f"{k}:{v}" for k, v in kinds.most_common()))
skip_reasons = Counter(
    f"{s['engine']}/{str(s.get('message') or '')[:40]}"
    for s in r["results"] if s["status"] == "skipped")
if skip_reasons:
    parts.append("skipReasons=" + ",".join(f"{k}:{v}" for k, v in skip_reasons.most_common()))
parts.append(f"done={r['done']} importFailed={bool(r.get('importError'))}")
print("::notice title=CONFIGTEST::" + esc(" | ".join(parts)[:3000]))
PYEOF
      else
        echo "CONFIGTEST incomplete report for #$idx"
      fi
    } > "$log" 2>&1
  }

  CONFIG_URLS="${MM_CONFIG_TEST_URLS:-scripts/config-test-urls.txt}"
  if [ -f "$CONFIG_URLS" ]; then
    mkdir -p build/config-logs
    CFG_IDX=0
    CFG_PIDS=""
    CREATED_SIMS=""
    FALLBACK_LIST=()
    while IFS= read -r CFG_URL || [ -n "$CFG_URL" ]; do
      case "$CFG_URL" in ''|'#'*) continue ;; esac
      CFG_IDX=$((CFG_IDX + 1))
      CFG_LOG="build/config-logs/config-$CFG_IDX.log"
      CFG_SIM=""
      if [ "${MM_CONFIG_SERIAL:-0}" != 1 ] && [ -n "$SIM_RUNTIME" ] && [ -n "$SIM_DEVTYPE" ]; then
        CFG_SIM=$(xcrun simctl create "MM-CFG-$CFG_IDX" "$SIM_DEVTYPE" "$SIM_RUNTIME" 2>/dev/null)
      fi
      if [ -n "$CFG_SIM" ]; then
        CREATED_SIMS="$CREATED_SIMS $CFG_SIM"
        run_config "$CFG_IDX" "$CFG_URL" "$CFG_SIM" "$CFG_LOG" &
        CFG_PIDS="$CFG_PIDS $!"
      else
        # 显式串行或建模拟器失败：等单测完成，复用主模拟器。
        echo "CONFIGTEST #$CFG_IDX on main simulator (serial)"
        FALLBACK_LIST+=("$CFG_IDX|$CFG_URL")
      fi
    done < "$CONFIG_URLS"
    # 等全部并行配置完成
    for pid in $CFG_PIDS; do wait "$pid" 2>/dev/null; done
    # 串行兜底（主模拟器，需先等单测结束）
    if [ "${#FALLBACK_LIST[@]}" -gt 0 ]; then
      wait $UNIT_PID 2>/dev/null
      for entry in "${FALLBACK_LIST[@]}"; do
        fb_idx="${entry%%|*}"; fb_url="${entry#*|}"
        run_config "$fb_idx" "$fb_url" "$SIM_UDID" "build/config-logs/config-$fb_idx.log"
      done
    fi
    # 按订阅顺序汇总输出（annotation 在此统一发出，格式不变）
    for ((idx=1; idx<=CFG_IDX; idx++)); do
      cat "build/config-logs/config-$idx.log"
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
  if [ -f build/sim-test.exit ]; then read -r UNIT_EXIT UNIT_SECS < build/sim-test.exit; fi
  echo "SIMTEST unit test exit: $UNIT_EXIT (${UNIT_SECS}s, ran parallel with config tests)"
  grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log 2>/dev/null | tail -n 30
  UNIT_SUMMARY=$(grep -E "Executed [0-9]+ tests|error:" sim-test.log 2>/dev/null | tail -n 5 | tr '\n' ' ' | sed 's/%/%25/g')
  echo "::notice title=UNITTEST::exit=$UNIT_EXIT $UNIT_SUMMARY"

  # 单测与串行兜底结束后，复用主模拟器独立跑一次真实 jar。
  CSP_TEST_JAR="${MM_CSP_TEST_JAR:-$PWD/Vendor/csp-samples/niuhu-spider.jar}"
  # 默认样本的 Douban 类仅实现首页/分类，选含 detail/player 的纯 Java 类验收全链。
  CSP_TEST_API="${MM_CSP_TEST_API:-csp_Douban}"
  if [ -z "${MM_CSP_TEST_API:-}" ] && [ "${CSP_TEST_JAR##*/}" = niuhu-spider.jar ]; then
    CSP_TEST_API=csp_ShortHema
  fi
  if [ "$CSP_OK" != 1 ]; then
    echo 'CSPTEST skipped: 构建未包含 CSP JVM'
  elif [[ "$CSP_TEST_JAR" != http://* && "$CSP_TEST_JAR" != https://* && ! -f "$CSP_TEST_JAR" ]]; then
    echo 'CSPTEST skipped: 缺样本 jar（设 MM_CSP_TEST_JAR 或放 Vendor/csp-samples/niuhu-spider.jar）'
  else
    if run_sim_report "$SIM_UDID" csp-test.json build/csp-test.json "${MM_CSP_TEST_TIMEOUT:-900}" \
        -MMCspTest "$CSP_TEST_JAR" "$CSP_TEST_API" "${MM_CSP_TEST_EXT:-}"; then
      python3 - <<'PYEOF'
import json
with open('build/csp-test.json', encoding='utf-8') as f:
    r = json.load(f)
keys = ('done', 'ok', 'stage', 'ping', 'convertMs', 'homeMs', 'categoryCount',
        'itemSource', 'itemCount', 'episodes', 'playParse', 'playDirect', 'sniffFormat', 'elapsedMs')
print('CSPTEST summary', ' '.join(f'{k}={r[k]}' for k in keys if k in r))
PYEOF
    else
      echo 'CSPTEST incomplete report'
    fi
  fi
  xcrun simctl shutdown "$SIM_UDID" 2>/dev/null
else
  echo "SIMTEST no simulator available or simulator build failed (exit $SIM_BUILD)"
fi
set -e
step "Done"
echo "[TIMING] total=$(( $(date +%s) - CI_T0 ))s"
