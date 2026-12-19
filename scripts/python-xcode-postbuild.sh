#!/bin/sh
# Xcode Run Script 构建阶段：把 Python 标准库与第三方包装进 .app。
# 在 project.yml 里以 postBuildScripts 挂载（接线清单见
# scripts/python-接入说明.md），须在 Copy Bundle Resources 之后、
# Embed Frameworks/签名之前执行；target 需 ENABLE_USER_SCRIPT_SANDBOXING=NO。
#
# 原理：XCFramework 只能带二进制，标准库在 Vendor/Python.xcframework/lib
# 里，必须由构建脚本拷进 bundle 的 python/lib 并把 lib-dynload 的 .so
# 转成 Frameworks/*.framework + .fwork 占位（BeeWare utils.sh 已实现，
# 含 codesign）。运行时 PYTHONHOME=<bundle>/python（PythonRuntime.swift）。
set -e
# 无签名构建（CODE_SIGNING_ALLOWED=NO）时 identity 为空，BeeWare utils
# 的 codesign 会失败；回退 ad-hoc 签名，LiveContainer 会重签名。
if [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  EXPANDED_CODE_SIGN_IDENTITY="-"
  export EXPANDED_CODE_SIGN_IDENTITY
fi

if [ ! -d "$PROJECT_DIR/Vendor/Python.xcframework" ]; then
  echo "error: 缺 Vendor/Python.xcframework，先跑 scripts/fetch-python.sh" >&2
  exit 1
fi

# shellcheck disable=SC1091
source "$PROJECT_DIR/Vendor/Python.xcframework/build/utils.sh"

# 标准库 + lib-dynload 扩展模块
install_python "Vendor/Python.xcframework"

# 第三方纯 Python 包 -> site-packages
SITE_PACKAGES="$CODESIGNING_FOLDER_PATH/python/lib/python3.11/site-packages"
mkdir -p "$SITE_PACKAGES"
rsync -au --delete "$PROJECT_DIR/Vendor/python-packages/" "$SITE_PACKAGES/"
# 纯 Python 包本无 .so；若将来混入原生扩展，统一转 framework 并签名
process_dylibs "Vendor/Python.xcframework" "python/lib/python3.11/site-packages"

echo "Python 标准库与 site-packages 已装入 $CODESIGNING_FOLDER_PATH/python"
