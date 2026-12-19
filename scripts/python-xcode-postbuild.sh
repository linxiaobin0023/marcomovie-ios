#!/bin/sh
# Xcode Run Script 构建阶段：把裁剪后的 Python 标准库（打成 python311.zip）与第三方包装进 .app。
# 在 project.yml 里以 postBuildScripts 挂载（接线清单见 scripts/python-接入说明.md），
# 须在 Copy Bundle Resources 之后、Embed Frameworks/签名之前执行；target 需 ENABLE_USER_SCRIPT_SANDBOXING=NO。
#
# 体积与冷启优化（档位 A，零功能损失）：
#   1. 剔除 CPython 单元测试(test 26MB)、ensurepip(3.2MB)、idlelib/tkinter/lib2to3/distutils/unittest 等桌面/测试垃圾；
#   2. 剔除 _test*/xxlimited/audioop/_dbm/_lsprof 等测试与非 iOS C 扩展（不生成多余签名 .framework）；
#   3. 在 BeeWare process_dylibs 签名前对所有保留的 .so 执行 `strip -x` 去除本地符号；
#   4. 将纯 Python 标准库打包进 python/lib/python311.zip（CPython 原生 zipimport 自动优先加载，
#      将 ~2,500 个零散 .py 合并为 1 个 zip，显著缩小 IPA 并加快 LiveContainer 安装重签速度），
#      仅保留 os.py（PYTHONHOME 路标）、lib-dynload/*.fwork 与 site-packages（含 certifi/cacert.pem）。
set -e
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

# 1. 安装标准库（暂不转 .so，先裁掉无用测试模块再转）
install_stdlib "Vendor/Python.xcframework"

PYTHON_LIBDIR=$(ls -1 "$CODESIGNING_FOLDER_PATH/python/lib" | grep -E "^python3\.[0-9]+$" | head -n 1)
PY_STDLIB="$CODESIGNING_FOLDER_PATH/python/lib/$PYTHON_LIBDIR"
PY_ZIP_NAME=$(echo "$PYTHON_LIBDIR" | tr -d '.')

# 2. 裁剪桌面/测试目录与文件（不触碰任何影视爬虫依赖模块）
for rel in \
  test ensurepip idlelib tkinter turtledemo lib2to3 pydoc_data distutils \
  unittest venv curses dbm xmlrpc ctypes/test sqlite3/test \
  turtle.py pydoc.py doctest.py pdb.py profile.py cProfile.py pstats.py \
  timeit.py trace.py tabnanny.py modulefinder.py antigravity.py this.py; do
  rm -rf "$PY_STDLIB/$rel"
done
rm -rf "$PY_STDLIB"/config-*
find "$PY_STDLIB" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
find "$PY_STDLIB" -type f \( -name "*.pyc" -o -name "*.pyo" \) -delete 2>/dev/null || true

# 3. 删除测试/非 iOS C 扩展 .so（同步清理增量构建残留的旧测试 .framework）
for pat in \
  _testbuffer _testcapi _testclinic _testimportmultiple _testinternalcapi \
  _testmultiphase _ctypes_test _xxtestfuzz _xxsubinterpreters \
  xxlimited xxlimited_35 audioop _dbm _lsprof termios _crypt \
  _codecs_jp _codecs_kr _codecs_iso2022; do
  rm -f "$PY_STDLIB/lib-dynload/${pat}"*.so "$PY_STDLIB/lib-dynload/${pat}"*.fwork
  rm -rf "$CODESIGNING_FOLDER_PATH/Frameworks/${pat}.framework"
done

# 4. 签名前剥离本地符号并把保留的 C 扩展转为 iOS Frameworks
find "$PY_STDLIB/lib-dynload" -name "*.so" -exec strip -x {} + 2>/dev/null || true
process_dylibs "Vendor/Python.xcframework" "python/lib/$PYTHON_LIBDIR/lib-dynload"

# 5. 安装第三方纯 Python 包 -> site-packages（保持解包以支持 certifi/cacert.pem 文件路径读取）
SITE_PACKAGES="$PY_STDLIB/site-packages"
mkdir -p "$SITE_PACKAGES"
rsync -au --delete "$PROJECT_DIR/Vendor/python-packages/" "$SITE_PACKAGES/"
find "$SITE_PACKAGES" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
find "$SITE_PACKAGES" -type f \( -name "*.pyc" -o -name "*.pyo" \) -delete 2>/dev/null || true
find "$SITE_PACKAGES" -name "*.so" -exec strip -x {} + 2>/dev/null || true
process_dylibs "Vendor/Python.xcframework" "python/lib/$PYTHON_LIBDIR/site-packages"

# 6. 将纯 Python 标准库打包进 python/lib/python311.zip（deflate-9），保留 os.py/lib-dynload/site-packages
python3 - "$PY_STDLIB" "$CODESIGNING_FOLDER_PATH/python/lib/${PY_ZIP_NAME}.zip" <<'PYEOF'
import os, shutil, sys, zipfile
stdlib_dir, out_zip = sys.argv[1], sys.argv[2]
keep_top = {"lib-dynload", "site-packages", "os.py"}
count = 0
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for entry in sorted(os.listdir(stdlib_dir)):
        if entry in ("lib-dynload", "site-packages"):
            continue
        full = os.path.join(stdlib_dir, entry)
        if os.path.isfile(full):
            zf.write(full, entry)
            count += 1
        elif os.path.isdir(full):
            for cur, dirs, files in os.walk(full):
                dirs.sort()
                for fn in sorted(files):
                    fp = os.path.join(cur, fn)
                    rel = os.path.relpath(fp, stdlib_dir)
                    zf.write(fp, rel)
                    count += 1
for entry in list(os.listdir(stdlib_dir)):
    if entry in keep_top:
        continue
    full = os.path.join(stdlib_dir, entry)
    if os.path.isdir(full):
        shutil.rmtree(full)
    else:
        os.remove(full)
print(f"Python stdlib packed into {os.path.basename(out_zip)} ({count} files, {os.path.getsize(out_zip)/1048576:.2f}MB)")
PYEOF

echo "Python 裁剪版标准库与 site-packages 已装入 $CODESIGNING_FOLDER_PATH/python"
