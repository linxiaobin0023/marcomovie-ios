#!/usr/bin/env bash
# 下载 BeeWare Python-Apple-support 并准备纯 Python 第三方包。
# 用法：scripts/fetch-python.sh [--device-only]
# 产物（均不入库，.gitignore 需加 Vendor/）：
#   Vendor/Python.xcframework/   CPython 3.11.18（device + simulator 切片）
#   Vendor/python-packages/      requests / bs4 等纯 Python 包（site-packages 内容）
#
# 版本选择：安卓版 MarcoMovie 内嵌 CPython 3.11.17，TVBox .py 源均按
# 3.11 语义编写，故钉 3.11 线而非最新 3.15——兼容优先，且包最小。
# BeeWare 2026-12-10 发布 3.11-b15（Python 3.11.18，min iOS 13.0，
# iOS 包 32,579,571 字节）。升级时改下面三行并重新核对 sha256。
set -euo pipefail
cd "$(dirname "$0")/.."

PY_SERIES="3.11"
BEEWARE_BUILD="b15"
TARBALL="Python-${PY_SERIES}-iOS-support.${BEEWARE_BUILD}.tar.gz"
URL="https://github.com/beeware/Python-Apple-support/releases/download/${PY_SERIES}-${BEEWARE_BUILD}/${TARBALL}"
SHA256="576602a004a1c2f89e8085d913b4ab125396b0a02d554ea83e26bfc0e47d4636"

mkdir -p Vendor
if [ ! -d Vendor/Python.xcframework ]; then
  echo "下载 $URL"
  curl -fsSL -o "Vendor/$TARBALL" "$URL"
  echo "$SHA256  Vendor/$TARBALL" | shasum -a 256 -c -
  tar -xzf "Vendor/$TARBALL" -C Vendor
  rm -f "Vendor/$TARBALL"
  # testbed 是 BeeWare 的测试工程，本项目不需要
  rm -rf Vendor/testbed Vendor/VERSIONS
fi

# BeeWare 把 module.modulemap 放在 Headers/，新版 Swift 显式模块扫描
# 只认 Modules/，import Python 会报 Unable to resolve module dependency。
# 每个切片补一份到 Modules/（幂等）。
for slice in Vendor/Python.xcframework/*/Python.framework; do
  if [ -f "$slice/Headers/module.modulemap" ]; then
    mkdir -p "$slice/Modules"
    # framework 限定符 + umbrella 指向 Headers（原 modulemap 两者皆缺）
    sed -e 's/^module Python {/framework module Python {/' \
        -e 's|umbrella header "Python.h"|umbrella header "../Headers/Python.h"|' \
        "$slice/Headers/module.modulemap" > "$slice/Modules/module.modulemap"
  fi
done

if [ "${1:-}" = "--device-only" ]; then
  # 只打真机包时删模拟器切片，Vendor 从约 111MB 降到约 70MB；
  # CI 要跑模拟器自测时不要加此参数。
  rm -rf Vendor/Python.xcframework/ios-arm64_x86_64-simulator
fi

# 纯 Python 第三方包：TVBox .py 源高频 import。
# 只下 py3-none-any wheel 并解包，零原生扩展，免 .so 转 framework 与签名问题。
# charset-normalizer 有纯 Python 回退实现；cryptography/lxml 等原生包
# 不在此列，需要时走 BeeWare mobile-forge 单独构建（见接入说明）。
if [ ! -d Vendor/python-packages/requests ] || [ ! -e Vendor/python-packages/typing_extensions.py ] || [ ! -d Vendor/python-packages/pyaes ]; then
  echo "下载纯 Python 包到 Vendor/python-packages"
  mkdir -p Vendor/python-packages Vendor/.wheels
  python3 -m pip download --no-deps --only-binary=:all: \
    --dest Vendor/.wheels \
    "requests>=2.32" "urllib3>=2.2" "certifi" "idna" "charset-normalizer" \
    "beautifulsoup4" "soupsieve" "typing_extensions"
  for wheel in Vendor/.wheels/*.whl; do
    python3 -m zipfile -e "$wheel" Vendor/python-packages
  done
  # pyaes 无 wheel（纯 sdist），单独下载解包取 pyaes/ 纯 Python 包
  python3 -m pip download --no-deps --no-binary=:all: --dest Vendor/.wheels "pyaes" || true
  for sdist in Vendor/.wheels/pyaes-*.tar.gz; do
    [ -f "$sdist" ] && tar -xzf "$sdist" -C Vendor/.wheels && \
      cp -R Vendor/.wheels/pyaes-*/pyaes Vendor/python-packages/ || true
  done
  rm -rf Vendor/.wheels Vendor/python-packages/*.dist-info
fi

echo "完成："
du -sh Vendor/Python.xcframework Vendor/python-packages
