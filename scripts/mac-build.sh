#!/bin/bash
# MarcoMovie 本地 Mac 构建（VM 侧运行）：rsync 代码到用户 Mac，远程跑
# scripts/ci-build.sh（构建+单测+配置自测）。
# 用法: bash scripts/mac-build.sh [--sim-tests] [--pull-ipa]
#   默认只打真机 IPA、不跑模拟器（防弹窗），且不把 IPA 拉回 VM
#   （经 Tailscale 代理拉 23MB 极慢）；--sim-tests 开单测+配置自测；
#   --pull-ipa 才把 IPA 拉回 build/MarcoMovie.ipa。
# 前置: Mac 已开远程登录、Tailscale 已连、公钥已加入 authorized_keys。
set -uo pipefail
cd "$(dirname "$0")/.."
T0=$(date +%s)
MAC_USER="${MM_MAC_USER:-bing}"
MAC_HOST="${MM_MAC_HOST:-100.127.206.37}"
REMOTE_DIR="marcomovie-ios-build"
proxy_host=$(echo "${HTTPS_PROXY:-}" | sed -E 's|http://[^@]*@([^:/]+):[0-9]+|\1|')
SSH=(ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/id_ed25519" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -o "ProxyCommand=nc -X connect -x ${proxy_host}:3130 %h %p")
# rsync -e 按空格切分，ProxyCommand 含空格会碎；用 wrapper 脚本绕开
SSH_WRAPPER=$(mktemp /tmp/mm-ssh.XXXXXX)
cat > "$SSH_WRAPPER" <<EOF
#!/bin/bash
exec ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/id_ed25519" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -o "ProxyCommand=nc -X connect -x ${proxy_host}:3130 %h %p" "\$@"
EOF
chmod +x "$SSH_WRAPPER"
trap 'rm -f "$SSH_WRAPPER"' EXIT
SIM_TESTS=0
PULL_IPA=0
for arg in "$@"; do
  case "$arg" in
    --sim-tests) SIM_TESTS=1 ;;
    --pull-ipa) PULL_IPA=1 ;;
    *) echo "unknown arg: $arg (支持 --sim-tests --pull-ipa)" >&2; exit 2 ;;
  esac
done

echo "== rsync -> $MAC_USER@$MAC_HOST:~/$REMOTE_DIR =="
rsync -az --delete \
  --exclude .git --exclude Vendor --exclude build --exclude MarcoMovie.ipa \
  --exclude '*.log' --exclude sim-screenshot.png --exclude MarcoMovie.xcodeproj \
  -e "$SSH_WRAPPER" ./ "$MAC_USER@$MAC_HOST:$REMOTE_DIR/" || exit 1
echo "[TIMING] rsync=$(( $(date +%s) - T0 ))s"

# CSP 自测样本 jar 单独同步（主 rsync 排除 Vendor；Mac 侧 Vendor 其余部分
# 由 ci-build 的 fetch-openjdk/build-host-jar 现场拉取并缓存）。
if ls Vendor/csp-samples/*-spider.jar >/dev/null 2>&1; then
  "${SSH[@]}" "$MAC_USER@$MAC_HOST" "mkdir -p ~/$REMOTE_DIR/Vendor/csp-samples" \
    && rsync -az -e "$SSH_WRAPPER" Vendor/csp-samples/niuhu-spider.jar Vendor/csp-samples/xiaosa-spider.jar \
         "$MAC_USER@$MAC_HOST:$REMOTE_DIR/Vendor/csp-samples/" \
    && echo "CSPTEST sample jars synced" || echo "CSPTEST sample jar sync failed (自测将跳过)"
fi

echo "== remote build (关键行实时打印，完整日志在 Mac ~/$REMOTE_DIR/build.log) =="
# 远程输出 tee 到 Mac 上的 build.log，同时经 ssh 实时回流；
# 本地用 awk 逐行 fflush 只打印关键行，避免 tail/grep 缓冲吞输出或延迟。
"${SSH[@]}" "$MAC_USER@$MAC_HOST" "MM_SIM_TESTS=$SIM_TESTS MM_SERIAL=1 MM_CONFIG_ONLY=${MM_CONFIG_ONLY:-} MM_CONFIG_SITE=${MM_CONFIG_SITE:-} MM_SKIP_CSPTEST=${MM_SKIP_CSPTEST:-} bash -s" <<'REMOTE' | awk '/CONFIGTEST|CSPTEST|CSPFETCH|UNITTEST|TIMING|BUILDERROR|PYTHONFETCH|CIERROR|error:|BUILD (SUCCEEDED|FAILED)|xcodegen|installing/ { print; fflush() }'
set -uo pipefail
export PATH="$HOME/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
cd ~/marcomovie-ios-build
# xcodegen: 无 brew 时下 release 二进制到 ~/bin
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "installing xcodegen binary..."
  mkdir -p ~/bin /tmp/xcodegen-dl
  curl -fsSL -o /tmp/xcodegen.zip https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip \
    && unzip -oq /tmp/xcodegen.zip -d /tmp/xcodegen-dl \
    && cp /tmp/xcodegen-dl/xcodegen/bin/xcodegen ~/bin/ && chmod +x ~/bin/xcodegen
fi
xcodegen --version || { echo "xcodegen unavailable"; exit 1; }
MM_SIM_TESTS=$MM_SIM_TESTS MM_SERIAL=${MM_SERIAL:-1} MM_CONFIG_ONLY=${MM_CONFIG_ONLY:-} MM_CONFIG_SITE=${MM_CONFIG_SITE:-} MM_SKIP_CSPTEST=${MM_SKIP_CSPTEST:-} bash scripts/ci-build.sh 2>&1 | tee build.log
rc=${PIPESTATUS[0]}
ls -lh MarcoMovie.ipa 2>/dev/null
# 局域网共享目录：手机同 Wi-Fi 下载 http://<Mac局域网IP>:8899/MarcoMovie.ipa
# (launchd com.marcomovie.ipa-share 开机自启，指向 ~/MarcoMovie-IPA)
if [ $rc -eq 0 ] && [ -f MarcoMovie.ipa ]; then
  mkdir -p ~/MarcoMovie-IPA
  cp -f MarcoMovie.ipa ~/MarcoMovie-IPA/MarcoMovie.ipa
  cp -f MarcoMovie.ipa ~/MarcoMovie-IPA/MarcoMovie-$(date +%Y%m%d-%H%M).ipa
  echo "IPA shared: ~/MarcoMovie-IPA/MarcoMovie.ipa"
  ls -lh ~/MarcoMovie-IPA/MarcoMovie.ipa
fi
exit $rc
REMOTE
BUILD_RC=${PIPESTATUS[0]}
echo "[TIMING] remote_build_wall=$(( $(date +%s) - T0 ))s rc=$BUILD_RC"

# 兜底汇总：直接 ssh 读回 Mac 上 build.log 的关键行（实时流若有遗漏以此为准）
echo "== build.log 关键行汇总 =="
"${SSH[@]}" "$MAC_USER@$MAC_HOST" \
  "grep -E 'CONFIGTEST|CSPTEST|CSPFETCH|UNITTEST|TIMING|BUILDERROR|PYTHONFETCH|CIERROR' ~/$REMOTE_DIR/build.log 2>/dev/null; ls -lh ~/$REMOTE_DIR/MarcoMovie.ipa 2>/dev/null" \
  || echo "(读回 build.log 失败)"

if [ "$PULL_IPA" = "1" ]; then
  echo "== pull IPA (经代理拉 23MB，可能很慢) =="
  mkdir -p build
  rsync -az --progress -e "$SSH_WRAPPER" "$MAC_USER@$MAC_HOST:$REMOTE_DIR/MarcoMovie.ipa" build/MarcoMovie.ipa \
    && ls -lh build/MarcoMovie.ipa || echo "IPA pull failed (build rc=$BUILD_RC)"
else
  echo "IPA 留在 Mac 局域网共享目录: ~/MarcoMovie-IPA/MarcoMovie.ipa（手机同 Wi-Fi: http://192.168.5.145:8899/MarcoMovie.ipa；需要拉回 VM 加 --pull-ipa）"
fi
echo "[TIMING] total=$(( $(date +%s) - T0 ))s"
exit $BUILD_RC
