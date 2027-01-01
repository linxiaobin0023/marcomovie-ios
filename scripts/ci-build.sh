#!/bin/bash
# MarcoMovie iOS CI 构建脚本：由 .github/workflows/build-ipa.yml 调用。
#
# 设计原则（2026-12-22 根因重构）：
# 1) 不用全局 set -e / ERR trap。set -e 会把 grep 无匹配、wait 非零、
#    simctl 清理失败等环境差异误判为构建失败；ERR trap 还会在 set +e
#    的 report-only 阶段把清理命令刷成 failure annotation，掩盖真因。
# 2) 只有关键步骤失败才让 CI fail：XcodeGen、包解析、真机 Release、
#    IPA 打包。其余（fetch 降级、模拟器构建、冒烟、单测、配置自测、
#    CSP 自测、清理）失败只记 annotation 并继续，IPA 照常产出。
# 3) 并发有上限。runner 只有数核，旧版 fetch×4 + 双构建(jobs4×2) +
#    单测 + 5 个配置模拟器全并行会把进程表打满（exit 128
#    Resource temporarily unavailable，连 upload-artifact 的 node
#    都起不来，UNITTEST annotation 也随之丢失）。
#    现在：构建串行、单测先行并立即发 annotation、配置自测默认
#    最多 2 路并行、每步有超时。
# 4) 每步打印 [STEP] name start/end rc elapsed，失败可定位到步。
# 5) 模拟器选择确定性：JSON 解析 + 机型偏好序 + create 逐个试，
#    失败回退主模拟器串行，不靠 grep 文本行序碰运气。
set -uo pipefail

CI_T0=$(date +%s)
STEP_T0=$CI_T0
OPTIONAL_FAILURES=""
CREATED_SIMS=""
CHILD_PIDS=""

esc() { printf '%s' "$1" | sed 's/%/%25/g; s/\r/%0D/g' | tr '\n' '|'; }
annotate() { # level title message
  echo "::$1 title=$2::$(esc "$3" | cut -c1-3000)"
}
step() {
  local now; now=$(date +%s)
  echo "[TIMING] step=$1 elapsed_total=$((now - CI_T0))s prev_step=$((now - STEP_T0))s"
  STEP_T0=$now
  echo "== $1 =="
}
note_optional_failure() { # name rc
  OPTIONAL_FAILURES="${OPTIONAL_FAILURES} $1(rc=$2)"
  echo "[STEP] $1 FAILED rc=$2 (optional, continue)"
}
# 关键步骤：失败发 annotation 并以原退出码退出。
run_critical() { # name logfile cmd...
  local name="$1" log="$2"; shift 2
  local t0 rc; t0=$(date +%s)
  echo "[STEP] $name start"
  if [ -n "$log" ]; then "$@" >"$log" 2>&1; rc=$?; else "$@"; rc=$?; fi
  echo "[STEP] $name end rc=$rc elapsed=$(( $(date +%s) - t0 ))s"
  if [ "$rc" -ne 0 ]; then
    local tail_msg=""
    if [ -n "$log" ] && [ -f "$log" ]; then
      tail -n 30 "$log" || true
      tail_msg=$(grep -E "error:" "$log" 2>/dev/null | head -n 20 || true)
      [ -z "$tail_msg" ] && tail_msg=$(tail -n 20 "$log" 2>/dev/null || true)
    fi
    annotate error CIERROR "critical step $name failed rc=$rc $tail_msg"
    exit "$rc"
  fi
  return 0
}
# 非关键步骤：失败记账继续，返回原退出码供调用方判读。
run_optional() { # name logfile cmd...
  local name="$1" log="$2"; shift 2
  local t0 rc; t0=$(date +%s)
  echo "[STEP] $name start"
  if [ -n "$log" ]; then "$@" >"$log" 2>&1; rc=$?; else "$@"; rc=$?; fi
  echo "[STEP] $name end rc=$rc elapsed=$(( $(date +%s) - t0 ))s"
  [ "$rc" -ne 0 ] && note_optional_failure "$name" "$rc"
  return "$rc"
}
# 带超时运行（macOS 无 GNU timeout）：perl alarm 到期发 SIGALRM，
# 无 watchdog 子进程残留；超时统一返回 124。仅用于外部命令。
run_with_timeout() { # seconds cmd...
  local secs="$1"; shift
  local rc=0
  perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$secs" "$@" || rc=$?
  if [ "$rc" -eq 142 ]; then
    echo "[TIMEOUT] cmd exceeded ${secs}s: $1"
    return 124
  fi
  return "$rc"
}
cleanup() {
  local pid sim
  for pid in $CHILD_PIDS; do kill "$pid" 2>/dev/null || true; done
  for sim in $CREATED_SIMS; do
    xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
    xcrun simctl delete "$sim" >/dev/null 2>&1 || true
  done
  return 0
}
trap cleanup EXIT
# snapshot 推送不带文件模式，脚本可执行位会丢；统一补齐并一律用 bash 调用。
chmod +x scripts/*.sh 2>/dev/null || true

MM_SERIAL="${MM_SERIAL:-0}"
NCPU=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
case "$NCPU" in ''|*[!0-9]*) NCPU=4 ;; esac
JOBS=$NCPU; [ "$JOBS" -gt 4 ] && JOBS=4; [ "$JOBS" -lt 1 ] && JOBS=1
CONFIG_PARALLEL="${MM_CONFIG_PARALLEL:-2}"
[ "$MM_SERIAL" = "1" ] && CONFIG_PARALLEL=1
case "$CONFIG_PARALLEL" in ''|*[!0-9]*|0) CONFIG_PARALLEL=1 ;; esac
echo "[CI] ncpu=$NCPU jobs=$JOBS serial=$MM_SERIAL config_parallel=$CONFIG_PARALLEL"

step "Xcode"
xcodebuild -version || annotate warning CIWARN "xcodebuild -version failed rc=$?"
ls /Applications 2>/dev/null | grep -i xcode || true

# XcodeGen 是关键依赖，先装好再并行 fetch，避免 brew 与编译抢资源。
step "Install XcodeGen"
if command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen already installed: $(xcodegen --version 2>/dev/null || echo unknown)"
else
  run_critical xcodegen-install "" brew install xcodegen
fi

# ---------- fetch 各引擎（失败降级剥离，不阻塞主构建） ----------
step "Fetch engines"
VENDOR_CACHE="${MM_VENDOR_CACHE:-$HOME/.cache/marcomovie/vendor}"
fetch_python() {
  if [ ! -d Vendor/Python.xcframework ] && [ -d "$VENDOR_CACHE/Python.xcframework" ] \
     && [ -d "$VENDOR_CACHE/python-packages/requests" ]; then
    echo "PYTHONFETCH cache hit: $VENDOR_CACHE"
    echo "::notice title=PYTHONFETCH::cache hit, skip download"
    mkdir -p Vendor || return 1
    cp -R "$VENDOR_CACHE/Python.xcframework" Vendor/ || return 1
    cp -R "$VENDOR_CACHE/python-packages" Vendor/ || return 1
    return 0
  fi
  echo "::notice title=PYTHONFETCH::cache miss, fetch-python.sh"
  bash scripts/fetch-python.sh || return 1
  mkdir -p "$VENDOR_CACHE" 2>/dev/null || true
  rm -rf "$VENDOR_CACHE/Python.xcframework" "$VENDOR_CACHE/python-packages" 2>/dev/null || true
  cp -R Vendor/Python.xcframework "$VENDOR_CACHE/" 2>/dev/null || true
  cp -R Vendor/python-packages "$VENDOR_CACHE/" 2>/dev/null || true
  return 0
}
fetch_csp() {
  if [ ! -d Vendor/OpenJDK/OpenJDK.xcframework ] && [ -d "$VENDOR_CACHE/OpenJDK" ]; then
    echo "CSPFETCH cache hit: $VENDOR_CACHE/OpenJDK"
    mkdir -p Vendor || return 1
    cp -R "$VENDOR_CACHE/OpenJDK" Vendor/ || return 1
  fi
  if [ ! -d Vendor/host-deps ] && [ -d "$VENDOR_CACHE/host-deps" ]; then
    mkdir -p Vendor || return 1
    cp -R "$VENDOR_CACHE/host-deps" Vendor/ || return 1
  fi
  bash scripts/fetch-openjdk.sh || return 1
  bash scripts/build-host-jar.sh || return 1
  test -f Vendor/OpenJDK/OpenJDK.xcframework/ios-arm64/libdevice.a || return 1
  test -f Vendor/OpenJDK/java_bundle-device/lib/modules || return 1
  test -f Vendor/OpenJDK/java_bundle-simulator/lib/modules || return 1
  test -s build/host.jar || return 1
  if [ ! -d "$VENDOR_CACHE/OpenJDK" ]; then
    mkdir -p "$VENDOR_CACHE" 2>/dev/null || true
    cp -R Vendor/OpenJDK "$VENDOR_CACHE/" 2>/dev/null || true
  fi
  if [ ! -d "$VENDOR_CACHE/host-deps" ]; then
    mkdir -p "$VENDOR_CACHE" 2>/dev/null || true
    cp -R Vendor/host-deps "$VENDOR_CACHE/" 2>/dev/null || true
  fi
  echo "CSPFETCH ok host.jar=$(du -h build/host.jar 2>/dev/null | cut -f1)"
  return 0
}

# fetch 并发上限：网络型（python/csp）并行。MM_SERIAL=1 时全串行。
FETCH_STATUS=0; FETCH_CSP_STATUS=0
if [ "$MM_SERIAL" = "1" ]; then
  fetch_python > fetch-python.log 2>&1 || FETCH_STATUS=$?
  fetch_csp > fetch-csp.log 2>&1 || FETCH_CSP_STATUS=$?
else
  fetch_python > fetch-python.log 2>&1 & FETCH_PID=$!
  fetch_csp > fetch-csp.log 2>&1 & FETCH_CSP_PID=$!
  CHILD_PIDS="$FETCH_PID $FETCH_CSP_PID"
  wait "$FETCH_PID" 2>/dev/null || FETCH_STATUS=$?
  wait "$FETCH_CSP_PID" 2>/dev/null || FETCH_CSP_STATUS=$?
  CHILD_PIDS=""
fi
echo "[STEP] fetch rc python=$FETCH_STATUS csp=$FETCH_CSP_STATUS"

# fetch 失败降级：剥离 project.yml 对应引擎块，其余功能照常构建。
strip_engine_block() { # marker label logfile
  local marker="$1" label="$2" log="$3"
  tail -n 30 "$log" 2>/dev/null || true
  local err; err=$(tail -n 15 "$log" 2>/dev/null || true)
  annotate warning "${label}FETCH" "fetch failed, degrade without $label. log tail: $err"
  python3 - "$marker" <<'PYEOF' || annotate warning CIWARN "strip $marker block failed rc=$?"
import re, sys
marker = sys.argv[1]
src = open('project.yml', encoding='utf-8').read()
src = re.sub(r'[^\n]*# BEGIN ' + re.escape(marker) + r'.*?[^\n]*# END ' + re.escape(marker) + r'\n', '', src, flags=re.S)
open('project.yml', 'w', encoding='utf-8').write(src)
print(f'project.yml {marker} block stripped')
PYEOF
}
[ "$FETCH_STATUS" -ne 0 ] && strip_engine_block "PYTHON ENGINE" PYTHON fetch-python.log
[ "$FETCH_STATUS" -eq 0 ] && { grep -E "PYTHONFETCH|完成" fetch-python.log 2>/dev/null || true; }
CSP_OK=1
if [ "$FETCH_CSP_STATUS" -ne 0 ]; then CSP_OK=0; strip_engine_block "CSP JVM" CSP fetch-csp.log;
else grep -E "CSPFETCH|HOSTJAR OK" fetch-csp.log 2>/dev/null || true; fi

step "Generate Xcode project"
run_critical xcodegen-generate "" xcodegen generate
if command -v swiftlint >/dev/null 2>&1; then
  run_optional swiftlint "" swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

# ---------- 选模拟器（确定性：JSON + 偏好序） ----------
MM_SIM_TESTS="${MM_SIM_TESTS:-1}"
SIM_UDID=""; SIM_RUNTIME=""; SIM_DEVTYPE=""
pick_simulator() {
  # 输出三行：udid / runtime / devicetype，任一可为空（调用方回退）。
  xcrun simctl list devices available -j 2>/dev/null > /tmp/mm-sim-devices.json || true
  xcrun simctl list runtimes -j 2>/dev/null > /tmp/mm-sim-runtimes.json || true
  xcrun simctl list devicetypes -j 2>/dev/null > /tmp/mm-sim-devicetypes.json || true
  python3 - <<'PYEOF' 2>/dev/null || printf '\n\n\n'
import json
def load(p):
    try: return json.load(open(p))
    except Exception: return {}
devices = load('/tmp/mm-sim-devices.json').get('devices', {})
runtimes = load('/tmp/mm-sim-runtimes.json').get('runtimes', [])
devtypes = load('/tmp/mm-sim-devicetypes.json').get('devicetypes', [])
# 最新 iOS runtime（按 version 数值序）
ios = [r for r in runtimes if r.get('platform') == 'iOS' and r.get('isAvailable', True)]
def vkey(r):
    try: return tuple(int(x) for x in str(r.get('version', '0')).split('.'))
    except Exception: return (0,)
ios.sort(key=vkey)
runtime = ios[-1]['identifier'] if ios else ''
# 机型偏好序：新到旧，须在 devicetypes 中存在
pref = ['iPhone 18 Pro', 'iPhone 17 Pro', 'iPhone 17', 'iPhone 16 Pro',
        'iPhone 16', 'iPhone 15 Pro', 'iPhone 15', 'iPhone 14']
by_name = {d.get('name'): d.get('identifier') for d in devtypes}
devtype = next((by_name[n] for n in pref if n in by_name), '')
if not devtype:
    devtype = next((d['identifier'] for d in devtypes
                    if str(d.get('name', '')).startswith('iPhone')), '')
# 主模拟器：最新 runtime 下偏好机型优先，其次任一可用 iPhone
udid = ''
for name in pref:
    for d in devices.get(runtime, []):
        if d.get('name') == name and d.get('isAvailable', True):
            udid = d['udid']; break
    if udid: break
if not udid:
    for rt in sorted(devices.keys(), reverse=True):
        for d in devices.get(rt, []):
            if str(d.get('name', '')).startswith('iPhone') and d.get('isAvailable', True):
                udid = d['udid']; break
        if udid: break
print(udid); print(runtime); print(devtype)
PYEOF
}
if [ "$MM_SIM_TESTS" = "1" ]; then
  { read -r SIM_UDID; read -r SIM_RUNTIME; read -r SIM_DEVTYPE; } <<EOF
$(pick_simulator)
EOF
else
  echo "SIMTEST disabled (MM_SIM_TESTS=0), device IPA only"
fi
echo "SIMTEST simulator=$SIM_UDID runtime=$SIM_RUNTIME devicetype=$SIM_DEVTYPE"
[ "$MM_SIM_TESTS" = "1" ] && [ -z "$SIM_UDID" ] && \
  annotate warning SIMTEST "no available iPhone simulator, skip simulator tests"

XCODE_ARGS=(-project MarcoMovie.xcodeproj -scheme MarcoMovie)
step "Resolve Swift packages"
XCODE_ARGS+=(-clonedSourcePackagesDirPath "$PWD/build/SourcePackages")
# 包解析失败后续构建必失败，属关键步骤（旧版吞掉错误导致误判）。
run_critical resolve-packages resolve.log \
  xcodebuild -resolvePackageDependencies "${XCODE_ARGS[@]}" -derivedDataPath build/DerivedData
tail -n 3 resolve.log 2>/dev/null || true
XCODE_ARGS+=(-disableAutomaticPackageResolution -skipPackageUpdates)

# ---------- 构建：真机 Release（关键）→ 模拟器 build-for-testing（非关键）串行 ----------
step "Build device Release"
run_critical build-device build.log \
  xcodebuild "${XCODE_ARGS[@]}" \
    -configuration Release -sdk iphoneos -destination generic/platform=iOS \
    -derivedDataPath build/DerivedData \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    COMPILER_INDEX_STORE_ENABLE=NO -jobs "$JOBS" build
tail -n 5 build.log 2>/dev/null || true

SIM_BUILD=1
if [ -n "$SIM_UDID" ]; then
  step "Build simulator for testing"
  run_optional build-simulator sim-build.log \
    xcodebuild build-for-testing "${XCODE_ARGS[@]}" \
      -configuration Debug -sdk iphonesimulator -destination "generic/platform=iOS Simulator" \
      -derivedDataPath build/SimDerivedData \
      CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO -jobs "$JOBS"
  SIM_BUILD=$?
  echo "SIMTEST simulator build exit: $SIM_BUILD"
  if [ "$SIM_BUILD" -ne 0 ] && [ -f sim-build.log ]; then
    grep -E "error:" sim-build.log 2>/dev/null | head -n 30 || true
    annotate warning SIMTEST "simulator build failed rc=$SIM_BUILD, skip simulator tests"
  fi
fi

step "Package IPA"
APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" 2>/dev/null | head -n 1 || true)
echo "App: $APP_PATH"
if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
  annotate error CIERROR "critical step package-ipa failed: no .app in Release-iphoneos"
  exit 1
fi
rm -rf build/Payload BingTV.ipa MarcoMovie.ipa
mkdir -p build/Payload || { annotate error CIERROR "mkdir build/Payload failed"; exit 1; }
cp -a "$APP_PATH" build/Payload/ || { annotate error CIERROR "copy .app to Payload failed rc=$?"; exit 1; }
# -y 保留相对软链（避免 lib/modules 被解引用打两份），-9 最大压缩
run_critical zip-ipa "" bash -c 'cd build && zip -qry -9 ../BingTV.ipa Payload'
# 同步一份 MarcoMovie.ipa 兼容 .github/workflows/build-ipa.yml 上传路径
cp -f BingTV.ipa MarcoMovie.ipa || { annotate error CIERROR "copy BingTV.ipa to MarcoMovie.ipa failed rc=$?"; exit 1; }
ls -lh BingTV.ipa MarcoMovie.ipa || true
annotate notice IPABUILD "BingTV.ipa / MarcoMovie.ipa packaged $(du -h BingTV.ipa 2>/dev/null | cut -f1)"

# ---------- 模拟器自测（全部 report-only） ----------
# 顺序：冒烟 → 单测（立即发 annotation）→ 配置自测（限并行）→ CSP。
# 旧版单测与 5 配置全并行且 annotation 最后才发，资源打满时全丢。
step "Simulator tests (report-only)"
if [ -z "$SIM_UDID" ] || [ "$SIM_BUILD" -ne 0 ]; then
  echo "SIMTEST skipped: simulator=$SIM_UDID sim_build_rc=$SIM_BUILD"
else
  SIM_APP=$(find build/SimDerivedData/Build/Products/Debug-iphonesimulator -maxdepth 1 -name "*.app" 2>/dev/null | head -n 1 || true)
  echo "SIMTEST sim app: $SIM_APP"
  if [ -z "$SIM_APP" ]; then
    annotate warning SIMTEST "simulator .app not found, skip simulator tests"
  else
    # 冒烟
    run_optional sim-boot "" xcrun simctl boot "$SIM_UDID" || true
    run_optional sim-bootstatus "" run_with_timeout 180 xcrun simctl bootstatus "$SIM_UDID" -b || true
    run_optional sim-install "" run_with_timeout 300 xcrun simctl install "$SIM_UDID" "$SIM_APP" || true
    run_optional sim-launch "" run_with_timeout 60 xcrun simctl launch "$SIM_UDID" app.marcomovie.ios || true
    for _ in 1 2 3 4 5; do
      if xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -qi marcomovie; then break; fi
      sleep 1
    done
    xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -i marcomovie || echo "SIMTEST process not listed"
    run_optional sim-screenshot "" xcrun simctl io "$SIM_UDID" screenshot sim-screenshot.png || true
    ls -lh sim-screenshot.png 2>/dev/null || true
    ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "SIMTEST no crash reports"
    xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios >/dev/null 2>&1 || true

    # 单测（串行先行，跑完立即发 annotation，不等配置自测）
    step "Unit tests (report-only)"
    UT_T0=$(date +%s)
    run_optional unit-tests sim-test.log \
      run_with_timeout "${MM_UNIT_TIMEOUT:-1800}" \
      xcodebuild test-without-building "${XCODE_ARGS[@]}" \
        -destination "id=$SIM_UDID" -derivedDataPath build/SimDerivedData \
        CODE_SIGNING_ALLOWED=NO
    UNIT_EXIT=$?
    UNIT_SECS=$(( $(date +%s) - UT_T0 ))
    echo "SIMTEST unit test exit: $UNIT_EXIT (${UNIT_SECS}s)"
    if [ "$UNIT_EXIT" -ne 0 ] && [ -f sim-test.log ]; then
      echo "=== SIMTEST failing cases & assertions ==="
      grep -E "Test Case .* failed|error: -\[|XCTAssert|failed \([0-9]+(\.[0-9]+)? seconds\)" sim-test.log 2>/dev/null | head -n 80 || true
    fi
    grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log 2>/dev/null | tail -n 30 || true
    UNIT_SUMMARY=$(grep -E "Executed [0-9]+ tests" sim-test.log 2>/dev/null | tail -n 5 | tr '\n' ' ' || true)
    [ -z "$UNIT_SUMMARY" ] && UNIT_SUMMARY=$(grep -E "error:" sim-test.log 2>/dev/null | tail -n 5 | tr '\n' ' ' || true)
    UNIT_FAILS=""
    if [ "$UNIT_EXIT" -ne 0 ] && [ -f sim-test.log ]; then
      UNIT_FAILS=$(grep -E "Test Case .* failed|error: -\[" sim-test.log 2>/dev/null | head -n 15 | tr '\n' '|' || true)
    fi
    annotate notice UNITTEST "exit=$UNIT_EXIT secs=$UNIT_SECS $UNIT_SUMMARY ${UNIT_FAILS:+| FAILS: $UNIT_FAILS}"

    # 配置自测：每份订阅独立模拟器，限并行（默认 2），总时限封顶。
    step "Config compatibility tests (report-only, parallel=$CONFIG_PARALLEL)"
    run_config() {
      local idx="$1" url="$2" udid="$3" log="$4"
      {
        echo "CONFIGTEST === #$idx $url (sim $udid) ==="
        xcrun simctl boot "$udid" >/dev/null 2>&1 || true
        run_with_timeout 180 xcrun simctl bootstatus "$udid" -b || echo "CONFIGTEST bootstatus rc=$?"
        run_with_timeout 300 xcrun simctl install "$udid" "$SIM_APP" || echo "CONFIGTEST install rc=$?"
        local container
        container=$(xcrun simctl get_app_container "$udid" app.marcomovie.ios data 2>/dev/null || true)
        echo "CONFIGTEST container: $container"
        if [ -z "$container" ]; then
          echo "CONFIGTEST no container (install failed?)"
          annotate warning CONFIGTEST "idx=$idx no container, install failed"
          return 0
        fi
        rm -f "$container/Documents/config-test.json" 2>/dev/null || true
        xcrun simctl terminate "$udid" app.marcomovie.ios >/dev/null 2>&1 || true
        local launch_out="" launch_rc=0 app_pid=""
        launch_config_app() {
          if [ -n "${MM_CONFIG_SITE:-}" ]; then
            xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp -MMConfigTestSite "$MM_CONFIG_SITE" 2>&1
          else
            xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp 2>&1
          fi
        }
        launch_out=$(launch_config_app) || launch_rc=$?
        echo "$launch_out"
        app_pid=$(printf '%s\n' "$launch_out" | awk -F': ' '/app\.marcomovie\.ios:/{print $2}' | tr -dc '0-9' | head -n 1 || true)
        echo "CONFIGTEST launch exit: $launch_rc pid=${app_pid:-unknown}"
        local deadline=$(( $(date +%s) + ${MM_CONFIG_TIMEOUT:-1200} ))
        local waited=0 relaunches=0
        while [ "$(date +%s)" -lt "$deadline" ]; do
          if [ -f "$container/Documents/config-test.json" ] && \
             grep -q '"done":true' "$container/Documents/config-test.json" 2>/dev/null; then
            break
          fi
          local alive=1
          if [ "$waited" -ge 15 ]; then
            if [ -n "$app_pid" ]; then
              kill -0 "$app_pid" 2>/dev/null || alive=0
            else
              xcrun simctl spawn "$udid" launchctl list 2>/dev/null | grep -qi marcomovie || alive=0
            fi
          fi
          if [ "$alive" -eq 0 ]; then
            echo "CONFIGTEST APP CRASHED after ${waited}s (process gone, report not done)"
            grep -o '"currentSite":"[^"]*"' "$container/Documents/config-test.json" 2>/dev/null || true
            tail -n 20 "$container/Documents/marcomovie.log" 2>/dev/null || true
            if [ "$relaunches" -lt 10 ]; then
              relaunches=$((relaunches + 1))
              echo "CONFIGTEST relaunch #$relaunches for resume"
              launch_out=$(launch_config_app) || true
              echo "$launch_out"
              app_pid=$(printf '%s\n' "$launch_out" | awk -F': ' '/app\.marcomovie\.ios:/{print $2}' | tr -dc '0-9' | head -n 1 || true)
              waited=0
              continue
            fi
            break
          fi
          sleep 3
          waited=$((waited + 3))
        done
        echo "CONFIGTEST waited ${waited}s relaunches=$relaunches"
        if [ -f "$container/Documents/config-test.json" ]; then
          python3 - "$idx" "$container/Documents/config-test.json" <<'PYEOF' || cat "$container/Documents/config-test.json" 2>/dev/null || true
import json, sys
idx, path = sys.argv[1], sys.argv[2]
try:
    r = json.load(open(path, encoding="utf-8"))
except Exception as e:
    print(f"CONFIGTEST report parse failed: {e}")
    print(f"::warning title=CONFIGTEST::idx={idx} report parse failed {e}")
    sys.exit(0)
def esc(t):
    return str(t).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
if r.get("importError"):
    print("CONFIGTEST import failed:", r["importError"])
print(f"CONFIGTEST summary total={r.get('totalSites')} tested={r.get('tested')} "
      f"ok={r.get('ok')} failed={r.get('failed')} skipped={r.get('skipped')} done={r.get('done')}")
for s in r.get("results", []):
    if s.get("status") == "skipped":
        continue
    line = f"CONFIGTEST [{s.get('status')}] {s.get('name')} engine={s.get('engine')}"
    if s.get("itemCount") is not None: line += f" items={s['itemCount']}"
    if s.get("elapsedMs") is not None: line += f" elapsed={s['elapsedMs']}ms"
    if s.get("message"): line += f" error={str(s['message'])[:300]}"
    if s.get("detailLines") is not None: line += f" detailLines={s['detailLines']} eps={s.get('detailEpisodes')}"
    if s.get("playURL"): line += f" play={str(s['playURL'])[:80]}"
    if s.get("probeMessage"): line += f" probe={str(s['probeMessage'])[:200]}"
    print(line)
from collections import Counter
parts = [f"idx={idx} total={r.get('totalSites')} tested={r.get('tested')} ok={r.get('ok')} "
         f"failed={r.get('failed')} skipped={r.get('skipped')} done={r.get('done')}"]
kinds = Counter(s.get("engine") for s in r.get("results", []))
if kinds:
    parts.append("kinds=" + ",".join(f"{k}:{v}" for k, v in kinds.most_common()))
skip_reasons = Counter(
    f"{s.get('engine')}/{str(s.get('message') or '')[:40]}"
    for s in r.get("results", []) if s.get("status") == "skipped")
if skip_reasons:
    parts.append("skipReasons=" + ",".join(f"{k}:{v}" for k, v in skip_reasons.most_common()))
if r.get("importError"):
    parts.append("importError=" + str(r["importError"])[:500])
for s in r.get("results", []):
    if s.get("status") in ("failed", "error", "timeout"):
        parts.append(f"FAIL {s.get('name')} [{s.get('engine')}] {str(s.get('message') or '')[:200]}")
    elif s.get("status") == "ok":
        parts.append(f"OK {s.get('name')} items={s.get('itemCount')}")
print("::notice title=CONFIGTEST::" + esc(" | ".join(parts)[:3000]))
PYEOF
        else
          echo "CONFIGTEST no report file (app crash or launch arg not received?)"
          annotate warning CONFIGTEST "idx=$idx no report file"
          tail -n 30 "$container/Documents/marcomovie.log" 2>/dev/null || true
        fi
        xcrun simctl terminate "$udid" app.marcomovie.ios >/dev/null 2>&1 || true
      } > "$log" 2>&1
      return 0
    }

    # 配置自测耗时 ~78 分钟（5 订阅模拟器巡检）：GitHub Actions 云端默认关闭，
    # 让云端 IPA + 全量单测稳定在 ~15 分钟内完成；需要时显式设 MM_CONFIG_TESTS=1
    # 或传入 MM_CONFIG_ONLY / MM_CONFIG_SITE 即可开启。本地 Mac 保持默认开启。
    if [ -n "${MM_CONFIG_TESTS:-}" ]; then
      RUN_CONFIG_TESTS="$MM_CONFIG_TESTS"
    elif [ -n "${MM_CONFIG_ONLY:-}" ] || [ -n "${MM_CONFIG_SITE:-}" ]; then
      RUN_CONFIG_TESTS=1
    elif [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      RUN_CONFIG_TESTS=0
    else
      RUN_CONFIG_TESTS=1
    fi
    if [ "$RUN_CONFIG_TESTS" != "1" ]; then
      echo "CONFIGTEST skipped (MM_CONFIG_TESTS=0; set MM_CONFIG_TESTS=1 to enable)"
    elif [ -f scripts/config-test-urls.txt ]; then
      rm -rf build/config-logs; mkdir -p build/config-logs || true
      CFG_T0=$(date +%s)
      # 先收集待测清单，再分批跑（批内并行 CONFIG_PARALLEL，批间清理模拟器）
      CFG_ENTRIES=""
      CFG_IDX=0
      while IFS= read -r CFG_URL || [ -n "$CFG_URL" ]; do
        case "$CFG_URL" in ''|'#'*) continue ;; esac
        if [ -n "${MM_CONFIG_ONLY:-}" ]; then
          case "$CFG_URL" in *"$MM_CONFIG_ONLY"*) ;; *) continue ;; esac
        fi
        CFG_IDX=$((CFG_IDX + 1))
        CFG_ENTRIES="${CFG_ENTRIES}${CFG_IDX}|${CFG_URL}
"
      done < scripts/config-test-urls.txt
      echo "CONFIGTEST entries=$CFG_IDX parallel=$CONFIG_PARALLEL runtime=$SIM_RUNTIME devicetype=$SIM_DEVTYPE"
      BATCH_PIDS=""; BATCH_SIMS=""; BATCH_COUNT=0
      flush_batch() {
        local pid sim
        for pid in $BATCH_PIDS; do wait "$pid" 2>/dev/null || true; done
        BATCH_PIDS=""; CHILD_PIDS=""
        for sim in $BATCH_SIMS; do
          xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
          xcrun simctl delete "$sim" >/dev/null 2>&1 || true
        done
        BATCH_SIMS=""; BATCH_COUNT=0
        CREATED_SIMS=""
      }
      # 用临时文件喂 while，避免管道子 shell 丢变量
      printf '%s' "$CFG_ENTRIES" > /tmp/mm-config-entries.txt
      while IFS='|' read -r e_idx e_url; do
        [ -z "$e_idx" ] && continue
        e_log="build/config-logs/config-$e_idx.log"
        if [ "$CONFIG_PARALLEL" -le 1 ]; then
          run_config "$e_idx" "$e_url" "$SIM_UDID" "$e_log"
          continue
        fi
        e_sim=""
        if [ -n "$SIM_RUNTIME" ] && [ -n "$SIM_DEVTYPE" ]; then
          e_sim=$(xcrun simctl create "MM-CFG-$e_idx" "$SIM_DEVTYPE" "$SIM_RUNTIME" 2>/dev/null || true)
        fi
        if [ -n "$e_sim" ]; then
          BATCH_SIMS="$BATCH_SIMS $e_sim"
          CREATED_SIMS="$CREATED_SIMS $e_sim"
          run_config "$e_idx" "$e_url" "$e_sim" "$e_log" &
          BATCH_PIDS="$BATCH_PIDS $!"
          CHILD_PIDS="$BATCH_PIDS"
          BATCH_COUNT=$((BATCH_COUNT + 1))
          if [ "$BATCH_COUNT" -ge "$CONFIG_PARALLEL" ]; then flush_batch; fi
        else
          echo "CONFIGTEST create simulator failed for #$e_idx, fallback main sim serial"
          flush_batch
          run_config "$e_idx" "$e_url" "$SIM_UDID" "$e_log"
        fi
      done < /tmp/mm-config-entries.txt
      flush_batch
      for log in $(ls build/config-logs/config-*.log 2>/dev/null | sort -t- -k3 -n || true); do
        cat "$log" 2>/dev/null || true
      done
      echo "[TIMING] config_tests_wall=$(( $(date +%s) - CFG_T0 ))s"
    else
      echo "CONFIGTEST skipped: no urls file"
    fi

    # CSP JVM 自测（report-only，串行，每 jar 超时封顶）
    step "CSP JVM test (report-only)"
    CSP_TEST_API="${MM_CSP_TEST_API:-csp_Douban}"
    CSP_JARS=""
    if [ -n "${MM_CSP_TEST_JAR:-}" ]; then
      CSP_JARS="$MM_CSP_TEST_JAR"
    else
      for _j in niuhu-spider.jar xiaosa-spider.jar; do
        [ -f "$PWD/Vendor/csp-samples/$_j" ] && CSP_JARS="$CSP_JARS $PWD/Vendor/csp-samples/$_j"
      done
    fi
    if [ "${MM_SKIP_CSPTEST:-0}" = "1" ]; then
      echo "CSPTEST skipped: MM_SKIP_CSPTEST=1"
    elif [ "$CSP_OK" != "1" ]; then
      echo "CSPTEST skipped: CSP JVM degraded build"
      annotate warning CSPTEST "skipped: CSP JVM degraded"
    elif [ -z "$CSP_JARS" ]; then
      echo "CSPTEST skipped: no test jar"
    else
      xcrun simctl boot "$SIM_UDID" >/dev/null 2>&1 || true
      run_with_timeout 180 xcrun simctl bootstatus "$SIM_UDID" -b || echo "CSPTEST bootstatus rc=$?"
      run_with_timeout 300 xcrun simctl install "$SIM_UDID" "$SIM_APP" || echo "CSPTEST install rc=$?"
      CSP_CONTAINER=$(xcrun simctl get_app_container "$SIM_UDID" app.marcomovie.ios data 2>/dev/null || true)
      if [ -z "$CSP_CONTAINER" ]; then
        annotate warning CSPTEST "no app container, skip"
      else
        for CSP_TEST_JAR in $CSP_JARS; do
          echo "CSPTEST jar=$CSP_TEST_JAR api=$CSP_TEST_API container=$CSP_CONTAINER"
          rm -f "$CSP_CONTAINER/Documents/csp-test.json" 2>/dev/null || true
          xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios >/dev/null 2>&1 || true
          run_with_timeout 60 xcrun simctl launch "$SIM_UDID" app.marcomovie.ios -MMCspTest "$CSP_TEST_JAR" "$CSP_TEST_API" || echo "CSPTEST launch rc=$?"
          CSP_DEADLINE=$(( $(date +%s) + ${MM_CSP_TEST_TIMEOUT:-600} ))
          CSP_WAITED=0
          while [ "$(date +%s)" -lt "$CSP_DEADLINE" ]; do
            if [ -f "$CSP_CONTAINER/Documents/csp-test.json" ] && \
               grep -q '"done":true' "$CSP_CONTAINER/Documents/csp-test.json" 2>/dev/null; then
              break
            fi
            sleep 5; CSP_WAITED=$((CSP_WAITED + 5))
          done
          echo "CSPTEST waited ${CSP_WAITED}s jar=$(basename "$CSP_TEST_JAR")"
          if [ -f "$CSP_CONTAINER/Documents/csp-test.json" ]; then
            python3 - "$CSP_CONTAINER/Documents/csp-test.json" <<'PYEOF' || cat "$CSP_CONTAINER/Documents/csp-test.json" 2>/dev/null || true
import json, sys
try:
    r = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as e:
    print(f"CSPTEST report parse failed: {e}")
    print(f"::warning title=CSPTEST::report parse failed {e}")
    sys.exit(0)
def esc(t):
    return str(t).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
parts = [f"jar={str(r.get('jar','')).rsplit('/',1)[-1]} ok={r.get('ok')} stage={r.get('stage')} ping={r.get('ping')} "
         f"convertMs={r.get('convertMs')} homeMs={r.get('homeMs')} "
         f"categories={r.get('categoryCount')} items={r.get('itemCount')} "
         f"detailLines={r.get('detailLines')} eps={r.get('detailEpisodes')} "
         f"play={str(r.get('playURL') or '')[:80]} elapsedMs={r.get('elapsedMs')}"]
if r.get("firstTitles"): parts.append("first=" + ",".join(r["firstTitles"]))
if r.get("probeMessage"): parts.append("probe=" + str(r["probeMessage"])[:300])
if r.get("convertStats"): parts.append("convertStats=" + str(r["convertStats"])[:300])
if r.get("error"): parts.append("error=" + str(r["error"])[:1500])
if r.get("missingClasses"): parts.append("missing=" + ";".join(r["missingClasses"])[:1000])
print("CSPTEST summary " + " | ".join(parts))
print("::notice title=CSPTEST::" + esc(" | ".join(parts)[:3000]))
PYEOF
          else
            echo "CSPTEST no report file"
            annotate warning CSPTEST "jar=$(basename "$CSP_TEST_JAR") no report file"
          fi
          grep "CSPTEST" "$CSP_CONTAINER/Documents/marcomovie.log" 2>/dev/null | tail -n 20 || true
          xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios >/dev/null 2>&1 || true
        done
      fi
    fi
    xcrun simctl shutdown "$SIM_UDID" >/dev/null 2>&1 || true
  fi
fi

step "Done"
TOTAL_SECS=$(( $(date +%s) - CI_T0 ))
echo "[TIMING] total=${TOTAL_SECS}s"
if [ -n "$OPTIONAL_FAILURES" ]; then
  annotate warning CISUMMARY "IPA ok, optional failures:$OPTIONAL_FAILURES total=${TOTAL_SECS}s"
else
  annotate notice CISUMMARY "IPA ok, all optional steps passed total=${TOTAL_SECS}s"
fi
# IPA 已产出即 CI 成功；自测失败只记 annotation（report-only 口径不变）。
exit 0
