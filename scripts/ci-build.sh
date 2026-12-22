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
trap 'rc=$?; echo "::error title=CIERROR::exit=$rc line=$LINENO cmd=$BASH_COMMAND"; for f in fetch-python.log fetch-csp.log build.log sim-build.log; do if [ -f "$f" ]; then echo "--- tail $f ---"; tail -n 15 "$f"; fi; done' ERR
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
# CSP JVM：fetch-openjdk（Vendor/OpenJDK）+ build-host-jar（build/host.jar，
# 需 JDK 17：PATH / JAVA_HOME / ~/.local/jdk17，见 build-host-jar.sh）。
# Vendor/host-deps 同样走 $VENDOR_CACHE 复用；host.jar 每轮重打（源码可能变）。
fetch_csp() {
  if [ ! -d Vendor/OpenJDK/OpenJDK.xcframework ] && [ -d "$VENDOR_CACHE/OpenJDK" ]; then
    echo "CSPFETCH cache hit: $VENDOR_CACHE/OpenJDK"
    mkdir -p Vendor
    cp -R "$VENDOR_CACHE/OpenJDK" Vendor/
  fi
  if [ ! -d Vendor/host-deps ] && [ -d "$VENDOR_CACHE/host-deps" ]; then
    mkdir -p Vendor
    cp -R "$VENDOR_CACHE/host-deps" Vendor/
  fi
  bash scripts/fetch-openjdk.sh || return 1
  bash scripts/build-host-jar.sh || return 1
  test -f Vendor/OpenJDK/OpenJDK.xcframework/ios-arm64/libdevice.a || return 1
  test -f Vendor/OpenJDK/java_bundle-device/lib/modules || return 1
  test -f Vendor/OpenJDK/java_bundle-simulator/lib/modules || return 1
  test -s build/host.jar || return 1
  if [ ! -d "$VENDOR_CACHE/OpenJDK" ]; then
    mkdir -p "$VENDOR_CACHE"
    cp -R Vendor/OpenJDK "$VENDOR_CACHE/" 2>/dev/null || true
  fi
  if [ ! -d "$VENDOR_CACHE/host-deps" ]; then
    mkdir -p "$VENDOR_CACHE"
    cp -R Vendor/host-deps "$VENDOR_CACHE/" 2>/dev/null || true
  fi
  echo "CSPFETCH ok host.jar=$(du -h build/host.jar | cut -f1)"
  return 0
}
# BT 引擎：fetch-libtorrent 构建 LibTorrent.xcframework（缓存命中秒过；
# 首次构建较久且限并发 -jobs 4，串行模式下顺序执行防拖卡 Mac）。
fetch_bt() {
  bash scripts/fetch-libtorrent.sh || return 1
  test -d Vendor/LibTorrent.xcframework || return 1
  echo "BTFETCH ok"
  return 0
}
# FS 播放引擎（实验验证）：拉取预编译 FSPlayer.xcframework（1.1.5，LGPL-2.1）。
fetch_fs() {
  bash scripts/fetch-fsplayer.sh || return 1
  test -d Vendor/FSPlayer.xcframework/ios-arm64/FSPlayer.framework || return 1
  echo "FSFETCH ok"
  return 0
}
MM_SERIAL="${MM_SERIAL:-0}"
set +e
if [ "$MM_SERIAL" = "1" ]; then
  fetch_python > fetch-python.log 2>&1; FETCH_STATUS=$?
  fetch_csp > fetch-csp.log 2>&1; FETCH_CSP_STATUS=$?
  fetch_bt > fetch-bt.log 2>&1; FETCH_BT_STATUS=$?
  fetch_fs > fetch-fs.log 2>&1; FETCH_FS_STATUS=$?
  FETCH_PID=""; FETCH_CSP_PID=""; FETCH_BT_PID=""; FETCH_FS_PID=""
else
fetch_python > fetch-python.log 2>&1 &
FETCH_PID=$!
fetch_csp > fetch-csp.log 2>&1 &
FETCH_CSP_PID=$!
fetch_bt > fetch-bt.log 2>&1 &
FETCH_BT_PID=$!
fetch_fs > fetch-fs.log 2>&1 &
FETCH_FS_PID=$!
fi
if command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen already installed: $(xcodegen --version)"
else
  brew install xcodegen
fi
if [ "$MM_SERIAL" != "1" ]; then
FETCH_STATUS=0
wait $FETCH_PID || FETCH_STATUS=$?
FETCH_CSP_STATUS=0
wait $FETCH_CSP_PID || FETCH_CSP_STATUS=$?
FETCH_BT_STATUS=0
wait $FETCH_BT_PID || FETCH_BT_STATUS=$?
FETCH_FS_STATUS=0
wait $FETCH_FS_PID || FETCH_FS_STATUS=$?
fi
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

# OpenJDK 拉取或 host.jar 构建失败同样不阻塞主构建：剥离 CSP JVM 块
# （去掉 XCFramework/libz/postbuild/MM_CSP_JVM 条件/bridging header），
# CSP 源降级为明确报错的占位行为，其余功能照常构建。
CSP_OK=1
if [ "$FETCH_CSP_STATUS" -ne 0 ]; then
  CSP_OK=0
  tail -n 30 fetch-csp.log || true
  CSP_ERR=$(tail -n 15 fetch-csp.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2000)
  echo "::warning title=CSPFETCH::fetch-openjdk/build-host-jar 失败，降级为无 CSP JVM 构建。日志尾部: $CSP_ERR"
  python3 - <<'PYEOF'
import re
src = open('project.yml', encoding='utf-8').read()
src = re.sub(r'[^\n]*# BEGIN CSP JVM.*?[^\n]*# END CSP JVM\n', '', src, flags=re.S)
open('project.yml', 'w', encoding='utf-8').write(src)
print('project.yml CSP JVM 块已剥离')
PYEOF
else
  grep -E "CSPFETCH|HOSTJAR OK" fetch-csp.log || true
fi

# libtorrent 构建失败同样不阻塞主构建：剥离 BT ENGINE 块，
# 磁力/BT 降级为明确报错，其余功能照常构建。
if [ "$FETCH_BT_STATUS" -ne 0 ]; then
  tail -n 30 fetch-bt.log || true
  BT_ERR=$(tail -n 15 fetch-bt.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2000)
  echo "::warning title=BTFETCH::fetch-libtorrent 失败，降级为无 BT 引擎构建。日志尾部: $BT_ERR"
  python3 - <<'PYEOF'
import re
src = open('project.yml', encoding='utf-8').read()
src = re.sub(r'[^\n]*# BEGIN BT ENGINE.*?[^\n]*# END BT ENGINE\n', '', src, flags=re.S)
open('project.yml', 'w', encoding='utf-8').write(src)
print('project.yml BT ENGINE 块已剥离')
PYEOF
else
  grep -E "BTFETCH" fetch-bt.log || true
fi

# FSPlayer 拉取失败不阻塞主构建：剥离 FS ENGINE 块降级为占位引擎。
if [ "$FETCH_FS_STATUS" -ne 0 ]; then
  tail -n 30 fetch-fs.log || true
  FS_ERR=$(tail -n 15 fetch-fs.log | sed 's/%/%25/g' | tr '\n' '|' | cut -c1-2000)
  echo "::warning title=FSFETCH::fetch-fsplayer 失败，降级为无 FSPlayer 构建。日志尾部: $FS_ERR"
  python3 - <<'PYEOF'
import re
src = open('project.yml', encoding='utf-8').read()
src = re.sub(r'[^\n]*# BEGIN FS ENGINE.*?[^\n]*# END FS ENGINE\n', '', src, flags=re.S)
open('project.yml', 'w', encoding='utf-8').write(src)
print('project.yml FS ENGINE 块已剥离')
PYEOF
else
  grep -E "FSFETCH" fetch-fs.log || true
fi

step "Generate Xcode project"
xcodegen generate

if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

# ---------- 选模拟器（单测/冒烟用主模拟器） ----------
# MM_SIM_TESTS=0 时跳过全部模拟器构建/单测/配置自测（本地 Mac 默认关，
# 避免模拟器弹窗打扰；云端 CI 不设此变量，默认开）。
MM_SIM_TESTS="${MM_SIM_TESTS:-1}"
SIM_UDID=""
if [ "$MM_SIM_TESTS" = "1" ]; then
  SIM_UDID=$(xcrun simctl list devices available | grep -E "iPhone" | head -n 1 | grep -oE "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}" || true)
else
  echo "SIMTEST disabled (MM_SIM_TESTS=0), device IPA only"
fi
echo "SIMTEST simulator: $SIM_UDID"

# SwiftPM 二进制缓存由两套 DerivedData 共享，冷启动双解析器并发写
# XCFramework 会 exit 74（Codex 269c299）。先统一 resolve 再并行编译。
XCODE_ARGS=(-project MarcoMovie.xcodeproj -scheme MarcoMovie)
step "Resolve Swift packages"
XCODE_ARGS+=(-clonedSourcePackagesDirPath "$PWD/build/SourcePackages")
xcodebuild -resolvePackageDependencies "${XCODE_ARGS[@]}" \
  -derivedDataPath build/DerivedData > resolve.log 2>&1 || tail -n 20 resolve.log
tail -n 3 resolve.log || true
XCODE_ARGS+=(-disableAutomaticPackageResolution -skipPackageUpdates)

# ---------- 真机 Release 与模拟器 build-for-testing 并行 ----------
step "Build device Release + simulator build-for-testing (serial=$MM_SERIAL)"
set +e
xcodebuild "${XCODE_ARGS[@]}" \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  COMPILER_INDEX_STORE_ENABLE=NO -jobs 4 \
  build > build.log 2>&1 &
DEVICE_PID=$!
if [ "$MM_SERIAL" = "1" ]; then wait $DEVICE_PID; BUILD_STATUS=$?; DEVICE_PID=""; fi
SIM_BUILD=1
if [ -n "$SIM_UDID" ]; then
  xcodebuild build-for-testing "${XCODE_ARGS[@]}" \
    -configuration Debug -sdk iphonesimulator -destination "generic/platform=iOS Simulator" \
    -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO -jobs 4 \
    > sim-build.log 2>&1 &
  SIM_PID=$!
  wait $SIM_PID; SIM_BUILD=$?
fi
if [ -n "${DEVICE_PID:-}" ]; then wait $DEVICE_PID; BUILD_STATUS=$?; fi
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
rm -rf build/Payload BingTV.ipa
mkdir -p build/Payload
cp -a "$APP_PATH" build/Payload/
# -y 保留相对软链（避免 lib/modules 被解引用打两份），-9 最大压缩显著缩小 IPA 体积
(cd build && zip -qry -9 ../BingTV.ipa Payload)
ls -lh BingTV.ipa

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
    xcodebuild test-without-building "${XCODE_ARGS[@]}" \
      -destination "id=$SIM_UDID" -derivedDataPath build/SimDerivedData \
      CODE_SIGNING_ALLOWED=NO > sim-test.log 2>&1
    echo "$? $(( $(date +%s) - UT_T0 ))" > sim-test.exit
  ) &
  UNIT_PID=$!
  if [ "$MM_SERIAL" = "1" ]; then [ -n "${UNIT_PID:-}" ] && wait $UNIT_PID 2>/dev/null; UNIT_PID=""; fi

  # 配置自测：每份订阅一个独立模拟器并行
  echo "== Config compatibility test (parallel, report-only) =="
  CFG_T0=$(date +%s)
  # 解析可创建的 runtime 与 device type
  SIM_RUNTIME=$(xcrun simctl list runtimes | grep -iE "^iOS" | tail -n 1 | grep -oE "com\.apple\.CoreSimulator\.SimRuntime\.[A-Za-z0-9.-]+" | head -n 1)
  # 机型须与 runtime 兼容：tail 会选到 iPhone 6s Plus 等老机型建不出来；
  # 优先新机型，逐个试到能 create 为止由调用方兜底，这里选最新代。
  SIM_DEVTYPE=""
  for _dt in iPhone-18-Pro iPhone-17-Pro iPhone-17 iPhone-16-Pro iPhone-16 iPhone-15; do
    SIM_DEVTYPE=$(xcrun simctl list devicetypes | grep -oE "com\.apple\.CoreSimulator\.SimDeviceType\.${_dt}\b" | head -n 1 || true)
    [ -n "$SIM_DEVTYPE" ] && break
  done
  [ -z "$SIM_DEVTYPE" ] && SIM_DEVTYPE=$(xcrun simctl list devicetypes | grep -E "^iPhone" | head -n 1 | grep -oE "com\.apple\.CoreSimulator\.SimDeviceType\.[A-Za-z0-9.-]+" | head -n 1 || true)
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
      local launch_out="" launch_rc=0 app_pid=""
      if [ -n "${MM_CONFIG_SITE:-}" ]; then
        launch_out=$(xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp -MMConfigTestSite "$MM_CONFIG_SITE" 2>&1) || launch_rc=$?
      else
        launch_out=$(xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp 2>&1) || launch_rc=$?
      fi
      echo "$launch_out"
      app_pid=$(printf '%s\n' "$launch_out" | awk -F': ' '/app\.marcomovie\.ios:/{print $2}' | tr -dc '0-9' | head -n 1)
      echo "CONFIGTEST launch exit: $launch_rc pid=${app_pid:-unknown}"
      local waited=0
      local relaunches=0
      while [ "$waited" -lt 1500 ]; do
        if [ -f "$container/Documents/config-test.json" ] && \
           grep -q '"done":true' "$container/Documents/config-test.json"; then
          break
        fi
        # 进程存活检查：优先直接 kill -0 检查 simctl launch 返回的宿主 PID，
        # 规避 iOS 18+ 模拟器 `simctl spawn launchctl list` 偶发漏报导致的误杀重启；
        # 仅当 PID 未解析到时才回退 launchctl list。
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
          ls -lt ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco | head -3 || true
          # 断点续跑：重启 App，ConfigTestRunner 续测剩余站
          # （崩溃站已被哨兵黑名单隔离），最多重启 30 次防死循环。
          if [ "$relaunches" -lt 30 ]; then
            relaunches=$((relaunches + 1))
            echo "CONFIGTEST relaunch #$relaunches for resume"
            launch_out=""
            if [ -n "${MM_CONFIG_SITE:-}" ]; then
              launch_out=$(xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp -MMConfigTestSite "$MM_CONFIG_SITE" 2>&1) || true
            else
              launch_out=$(xcrun simctl launch "$udid" app.marcomovie.ios -MMConfigTest "$url" -MMAllowHighRiskCsp 2>&1) || true
            fi
            echo "$launch_out"
            app_pid=$(printf '%s\n' "$launch_out" | awk -F': ' '/app\.marcomovie\.ios:/{print $2}' | tr -dc '0-9' | head -n 1)
            waited=0
            continue
          fi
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
    if s.get("detailLines") is not None:
        line += f" detailLines={s['detailLines']} eps={s.get('detailEpisodes')}"
    if s.get("playURL"):
        line += f" play={s['playURL'][:80]}"
    if s.get("probeMessage"):
        line += f" probe={s['probeMessage'][:200]}"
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
    rm -rf build/config-logs && mkdir -p build/config-logs  # 清旧日志防汇总混入上轮
    CFG_IDX=0
    CFG_PIDS=""
    CREATED_SIMS=""
    FALLBACK_LIST=""
    while IFS= read -r CFG_URL || [ -n "$CFG_URL" ]; do
      case "$CFG_URL" in ''|'#'*) continue ;; esac
      # MM_CONFIG_ONLY=<子串> 只跑匹配的配置（单配置复测省时）
      if [ -n "${MM_CONFIG_ONLY:-}" ]; then
        case "$CFG_URL" in *"$MM_CONFIG_ONLY"*) ;; *) continue ;; esac
      fi
      CFG_IDX=$((CFG_IDX + 1))
      CFG_LOG="build/config-logs/config-$CFG_IDX.log"
      CFG_SIM=""
      if [ "$MM_SERIAL" = "1" ]; then
        run_config "$CFG_IDX" "$CFG_URL" "$SIM_UDID" "$CFG_LOG"
        continue
      fi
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
    for pid in $CFG_PIDS; do wait "$pid" 2>/dev/null || true; done
    # 串行兜底（主模拟器，需先等单测结束）
    if [ -n "$FALLBACK_LIST" ]; then
      [ -n "${UNIT_PID:-}" ] && { wait $UNIT_PID 2>/dev/null || true; }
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
  [ -n "${UNIT_PID:-}" ] && { wait $UNIT_PID 2>/dev/null || true; }
  UNIT_EXIT=1; UNIT_SECS=0
  if [ -f sim-test.exit ]; then read -r UNIT_EXIT UNIT_SECS < sim-test.exit; fi
  echo "SIMTEST unit test exit: $UNIT_EXIT (${UNIT_SECS}s, ran parallel with config tests)"
  grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log 2>/dev/null | tail -n 30
  UNIT_SUMMARY=$(grep -E "Executed [0-9]+ tests|error:" sim-test.log 2>/dev/null | tail -n 5 | tr '\n' ' ' | sed 's/%/%25/g')
  echo "::notice title=UNITTEST::exit=$UNIT_EXIT $UNIT_SUMMARY"
  # CSP JVM 自测（report-only）：真实 jar + csp_Douban home。
  # jar 优先 MM_CSP_TEST_JAR（路径或 URL），其次 Vendor/csp-samples/
  # niuhu-spider.jar（本地 Mac 由 mac-build.sh 同步；模拟器 App 可读宿主路径）。
  echo "== CSP JVM test (report-only) =="
  # jar 列表：MM_CSP_TEST_JAR 优先单跑；否则 Vendor/csp-samples 下
  # niuhu + xiaosa 两份真实 jar 依次跑（各自独立转换缓存目录按 jar 名隔离
  # 由 App 内 csp-test 目录承担，串行避免 JVM/转换互相抢 CPU）。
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
    echo "CSPTEST skipped: MM_SKIP_CSPTEST=1（单配置复测省时）"
  elif [ "$CSP_OK" != "1" ]; then
    echo "CSPTEST skipped: CSP JVM 降级构建（fetch-openjdk/build-host-jar 失败）"
  elif [ -z "$CSP_JARS" ]; then
    echo "CSPTEST skipped: 无测试 jar（设 MM_CSP_TEST_JAR 或放 Vendor/csp-samples/*.jar）"
  else
    # 主模拟器可能已被单测/并发构建关停或卸载，CSPTEST 前重新 boot+install
    xcrun simctl boot "$SIM_UDID" 2>/dev/null
    xcrun simctl bootstatus "$SIM_UDID" -b
    xcrun simctl install "$SIM_UDID" "$SIM_APP"
    CSP_CONTAINER=$(xcrun simctl get_app_container "$SIM_UDID" app.marcomovie.ios data)
    for CSP_TEST_JAR in $CSP_JARS; do
    echo "CSPTEST jar=$CSP_TEST_JAR api=$CSP_TEST_API container=$CSP_CONTAINER"
    rm -f "$CSP_CONTAINER/Documents/csp-test.json"
    xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null
    xcrun simctl launch "$SIM_UDID" app.marcomovie.ios -MMCspTest "$CSP_TEST_JAR" "$CSP_TEST_API"
    echo "CSPTEST launch exit: $?"
    CSP_WAITED=0
    CSP_TIMEOUT="${MM_CSP_TEST_TIMEOUT:-900}"
    while [ "$CSP_WAITED" -lt "$CSP_TIMEOUT" ]; do
      if [ -f "$CSP_CONTAINER/Documents/csp-test.json" ] && \
         grep -q '"done":true' "$CSP_CONTAINER/Documents/csp-test.json"; then
        break
      fi
      sleep 5
      CSP_WAITED=$((CSP_WAITED + 5))
    done
    echo "CSPTEST waited ${CSP_WAITED}s jar=$(basename "$CSP_TEST_JAR")"
    if [ -f "$CSP_CONTAINER/Documents/csp-test.json" ]; then
      python3 - "$CSP_CONTAINER/Documents/csp-test.json" <<'PYEOF' || cat "$CSP_CONTAINER/Documents/csp-test.json"
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
def esc(t):
    return str(t).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
parts = [f"jar={str(r.get('jar','')).rsplit('/',1)[-1]} ok={r.get('ok')} stage={r.get('stage')} ping={r.get('ping')} "
         f"convertMs={r.get('convertMs')} homeMs={r.get('homeMs')} "
         f"categories={r.get('categoryCount')} items={r.get('itemCount')} "
         f"detailLines={r.get('detailLines')} eps={r.get('detailEpisodes')} "
         f"play={str(r.get('playURL') or '')[:80]} "
         f"elapsedMs={r.get('elapsedMs')}"]
if r.get("firstTitles"):
    parts.append("first=" + ",".join(r["firstTitles"]))
if r.get("probeMessage"):
    parts.append("probe=" + str(r["probeMessage"])[:300])
if r.get("convertStats"):
    parts.append("convertStats=" + str(r["convertStats"])[:300])
if r.get("error"):
    parts.append("error=" + str(r["error"])[:1500])
if r.get("missingClasses"):
    parts.append("missing=" + ";".join(r["missingClasses"])[:1000])
print("CSPTEST summary " + " | ".join(parts))
print("::notice title=CSPTEST::" + esc(" | ".join(parts)[:3000]))
PYEOF
    else
      echo "CSPTEST no report file (app crash or launch arg not received?)"
    fi
    grep "CSPTEST" "$CSP_CONTAINER/Documents/marcomovie.log" 2>/dev/null | tail -n 20 || true
    ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "CSPTEST no crash reports"
    xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null
    done
  fi
  xcrun simctl shutdown "$SIM_UDID" 2>/dev/null
  xcrun simctl shutdown all 2>/dev/null
else
  echo "SIMTEST no simulator available or simulator build failed (exit $SIM_BUILD)"
fi
set -e
step "Done"
echo "[TIMING] total=$(( $(date +%s) - CI_T0 ))s"
