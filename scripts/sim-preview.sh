#!/bin/bash
# MarcoMovie 模拟器实时预览：同步最新代码到 Mac -> 构建模拟器版 ->
# 安装到 iPhone 模拟器并启动，确认没问题后再导出 IPA。
#
# 用法（在 VM/开发机工程目录）:
#   bash scripts/sim-preview.sh            # 同步+构建+装模拟器+启动+截图
# 用法（在 Mac 本地，工程目录 ~/marcomovie-ios-build）:
#   bash scripts/sim-preview.sh --local    # 跳过同步，直接构建安装
#
# 环境变量: MM_SIM_DEVICE="iPhone 18 Pro" 指定机型（默认优先已启动的 iPhone）
# 注意: 串行构建 -jobs 4；若 Mac 上已有 ci-build/xcodebuild 在跑会等待其结束，
#       避免并行构建拖卡 Mac。预览不 shutdown 模拟器（留给用户实时看）。
set -uo pipefail
cd "$(dirname "$0")/.."

if [ "${1:-}" != "--local" ]; then
  # ---------- VM 侧：rsync 同步后远程执行 --local ----------
  MAC_USER="${MM_MAC_USER:-bing}"
  MAC_HOST="${MM_MAC_HOST:-100.127.206.37}"
  REMOTE_DIR="marcomovie-ios-build"
  proxy_host=$(echo "${HTTPS_PROXY:-}" | sed -E 's|http://[^@]*@([^:/]+):[0-9]+|\1|')
  SSH=(ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/id_ed25519" -o BatchMode=yes \
       -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 \
       -o "ProxyCommand=nc -X connect -x ${proxy_host}:3130 %h %p")
  SSH_WRAPPER=$(mktemp /tmp/mm-ssh.XXXXXX)
  cat > "$SSH_WRAPPER" <<EOF
#!/bin/bash
exec ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/id_ed25519" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 -o "ProxyCommand=nc -X connect -x ${proxy_host}:3130 %h %p" "\$@"
EOF
  chmod +x "$SSH_WRAPPER"
  trap 'rm -f "$SSH_WRAPPER"' EXIT
  echo "== rsync -> $MAC_USER@$MAC_HOST:~/$REMOTE_DIR =="
  rsync -az --delete \
    --exclude .git --exclude Vendor --exclude build --exclude BingTV.ipa \
    --exclude '*.log' --exclude sim-screenshot.png --exclude MarcoMovie.xcodeproj \
    -e "$SSH_WRAPPER" ./ "$MAC_USER@$MAC_HOST:$REMOTE_DIR/" || exit 1
  echo "== Mac 模拟器构建+安装 =="
  "${SSH[@]}" "$MAC_USER@$MAC_HOST" \
    "MM_SIM_DEVICE='${MM_SIM_DEVICE:-}' bash ~/$REMOTE_DIR/scripts/sim-preview.sh --local"
  rc=$?
  if [ $rc -eq 0 ]; then
    mkdir -p build/screenshots
    rsync -az -e "$SSH_WRAPPER" \
      "$MAC_USER@$MAC_HOST:$REMOTE_DIR/build/sim-preview.png" \
      build/screenshots/sim-preview.png 2>/dev/null \
      && echo "截图已拉回: build/screenshots/sim-preview.png"
  fi
  exit $rc
fi

# ---------- Mac 本地：构建+装模拟器+启动 ----------
export PATH="$HOME/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
T0=$(date +%s)

# 串行守卫：等已有构建/自测结束（最多 40 分钟，五配置复测约需此量级）
waited=0
while pgrep -f "scripts/ci-build.sh" >/dev/null 2>&1 || pgrep -x xcodebuild >/dev/null 2>&1; do
  if [ $waited -eq 0 ]; then echo "Mac 上有构建/自测在跑，等待其结束再预览（串行防拖卡）..."; fi
  sleep 15; waited=$((waited + 15))
  if [ $waited -ge 2400 ]; then echo "等待超时 40 分钟，放弃"; exit 1; fi
done
[ $waited -gt 0 ] && echo "已等待 ${waited}s，开始预览构建"
uptime

# 选模拟器：指定机型 > 已 Booted 的 iPhone（排除 MM- 自测机）> iPhone 18 Pro > 首个 iPhone
pick_udid() {
  xcrun simctl list devices available | grep -E "iPhone" | grep -v "MM-" | \
    grep -F "$1" | head -n 1 | grep -oE "[0-9A-F-]{36}"
}
SIM_UDID=""; SIM_NAME=""
if [ -n "${MM_SIM_DEVICE:-}" ]; then SIM_UDID=$(pick_udid "$MM_SIM_DEVICE"); SIM_NAME="$MM_SIM_DEVICE"; fi
if [ -z "$SIM_UDID" ]; then
  line=$(xcrun simctl list devices available | grep -E "iPhone" | grep -v "MM-" | grep "(Booted)" | head -n 1)
  SIM_UDID=$(echo "$line" | grep -oE "[0-9A-F-]{36}")
  SIM_NAME=$(echo "$line" | sed -E 's/^ *//; s/ \([0-9A-F-]{36}\).*//')
fi
if [ -z "$SIM_UDID" ]; then SIM_UDID=$(pick_udid "iPhone 18 Pro"); SIM_NAME="iPhone 18 Pro"; fi
if [ -z "$SIM_UDID" ]; then
  line=$(xcrun simctl list devices available | grep -E "iPhone" | grep -v "MM-" | head -n 1)
  SIM_UDID=$(echo "$line" | grep -oE "[0-9A-F-]{36}")
  SIM_NAME=$(echo "$line" | sed -E 's/^ *//; s/ \([0-9A-F-]{36}\).*//')
fi
[ -n "$SIM_UDID" ] || { echo "找不到可用 iPhone 模拟器"; exit 1; }
echo "模拟器: $SIM_NAME ($SIM_UDID)"

# 依赖 Vendor（Python/OpenJDK/host.jar/libtorrent）应已由 ci-build 缓存；
# 缺失时提示先跑一次 mac-build.sh，不在此重复拉取。
for d in Vendor/Python.xcframework Vendor/OpenJDK/OpenJDK.xcframework build/host.jar; do
  [ -e "$d" ] || echo "警告: 缺 $d（对应引擎可能降级；先跑 bash scripts/mac-build.sh 补齐）"
done

# FSPlayer：rsync 排除 Vendor/，Mac 上可能缺 FSPlayer.xcframework，
# project.yml FS ENGINE 块引用它，缺失构建必失败。先 fetch 再构建。
if [ ! -d Vendor/FSPlayer.xcframework/ios-arm64/FSPlayer.framework ]; then
  echo "== 缺 FSPlayer.xcframework，先 fetch =="
  bash scripts/fetch-fsplayer.sh || { echo "fetch-fsplayer 失败，预览中止"; exit 1; }
else
  echo "FSPlayer.xcframework 已就绪"
fi

# host.jar 新鲜度：rsync 同步排除 build/，Mac 上旧 host.jar 不会被
# 覆盖，Java 侧修复预览会装到旧包（2026-12-22 王二小修复实测）。
# host 源码或构建脚本比 host.jar 新（或 host.jar 缺失）时自动重打。
HOST_SRC_DIR="MarcoMovie/Engines/CSP/host/src"
if [ ! -s build/host.jar ] \
   || [ -n "$(find "$HOST_SRC_DIR" scripts/build-host-jar.sh -newer build/host.jar -print -quit 2>/dev/null)" ]; then
  echo "== host.jar 缺失或落后于 host 源码，重打 =="
  bash scripts/build-host-jar.sh || { echo "host.jar 重打失败，预览中止（避免装旧 Java 包）"; exit 1; }
else
  echo "host.jar 新鲜（不落后于 host 源码）"
fi

command -v xcodegen >/dev/null 2>&1 || { echo "缺 xcodegen（~/bin）"; exit 1; }
xcodegen generate || exit 1

mkdir -p build
xcodebuild -resolvePackageDependencies -project MarcoMovie.xcodeproj -scheme MarcoMovie \
  -clonedSourcePackagesDirPath "$PWD/build/SourcePackages" \
  -derivedDataPath build/SimDerivedData > build/sim-resolve.log 2>&1 || tail -n 20 build/sim-resolve.log

echo "== 构建模拟器版 (Debug, -jobs 4) =="
xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
  -configuration Debug -sdk iphonesimulator -destination "id=$SIM_UDID" \
  -derivedDataPath build/SimDerivedData \
  -clonedSourcePackagesDirPath "$PWD/build/SourcePackages" \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO -jobs 4 \
  build > build/sim-preview-build.log 2>&1
rc=$?
tail -n 3 build/sim-preview-build.log
if [ $rc -ne 0 ]; then grep -E "error:" build/sim-preview-build.log | head -n 30; echo "BUILD FAILED rc=$rc"; exit $rc; fi

SIM_APP=$(find build/SimDerivedData/Build/Products/Debug-iphonesimulator -maxdepth 1 -name "*.app" | head -n 1)
[ -n "$SIM_APP" ] || { echo "找不到模拟器 .app"; exit 1; }
echo "App: $SIM_APP"

echo "== 启动模拟器并安装 =="
# Simulator.app 在 Xcode 内（macOS 27 上 open -a Simulator 找不到）；
# 找不到也不阻塞：simctl boot 后用户从 Xcode/启动台打开即可看到同一设备。
SIM_APP_GUI=$(find /Applications/Xcode*.app -maxdepth 6 -name "Simulator.app" 2>/dev/null | head -n 1)
# Xcode 27 起 Simulator 界面并入 DeviceHub.app
[ -z "$SIM_APP_GUI" ] && SIM_APP_GUI=$(find /Applications/Xcode*.app -maxdepth 6 -name "DeviceHub.app" 2>/dev/null | head -n 1)
if [ -n "$SIM_APP_GUI" ]; then
  open -a "$SIM_APP_GUI" --args -CurrentDeviceUDID "$SIM_UDID" 2>/dev/null \
    || open -a "$SIM_APP_GUI" 2>/dev/null \
    || echo "提示: 模拟器界面未自动打开，请从启动台/Xcode 打开（设备 $SIM_NAME）"
else
  echo "提示: 未找到 Simulator/DeviceHub，请从启动台/Xcode 打开模拟器（设备 $SIM_NAME）"
fi
xcrun simctl boot "$SIM_UDID" 2>/dev/null
# bootstatus -b 偶发长时间卡在 Waiting on System App（设备其实已 Booted）；
# 限时 60s，超时以 simctl list 的 Booted 状态为准继续。
xcrun simctl bootstatus "$SIM_UDID" -b > build/sim-bootstatus.log 2>&1 &
BS_PID=$!
for _ in $(seq 1 12); do kill -0 $BS_PID 2>/dev/null || break; sleep 5; done
if kill -0 $BS_PID 2>/dev/null; then kill $BS_PID 2>/dev/null; echo "bootstatus 超时，按 Booted 状态继续"; fi
wait $BS_PID 2>/dev/null
xcrun simctl list devices | grep "$SIM_UDID"
xcrun simctl terminate "$SIM_UDID" app.marcomovie.ios 2>/dev/null
xcrun simctl install "$SIM_UDID" "$SIM_APP" || exit 1
xcrun simctl launch "$SIM_UDID" app.marcomovie.ios || exit 1
sleep 4
xcrun simctl io "$SIM_UDID" screenshot build/sim-preview.png && ls -lh build/sim-preview.png
echo "预览就绪: $SIM_NAME 模拟器已打开 MarcoMovie（耗时 $(( $(date +%s) - T0 ))s）"
echo "确认没问题后导出 IPA: bash scripts/mac-build.sh（IPA 进 ~/MarcoMovie-IPA 共享文件夹）"
