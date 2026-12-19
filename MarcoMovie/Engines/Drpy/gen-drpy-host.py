#!/usr/bin/env python3
"""drpy-host.js -> DrpyHostJS.swift 生成器。改宿主 JS 后运行本脚本。"""
import pathlib

here = pathlib.Path(__file__).parent
src = (here / "drpy-host.js").read_text(encoding="utf-8")
esc = src.replace("\\", "\\\\")
assert '"""' not in esc
out = (
    "import Foundation\n\n"
    "// drpy 宿主 JS（由 drpy-host.js 生成，勿手改本文件；改宿主请改 .js 后"
    "运行同目录 gen-drpy-host.py 重新生成）。\n"
    "enum DrpyHostJS {\n"
    '    static let source = """\n' + esc + '\n"""\n}\n'
)
(here / "DrpyHostJS.swift").write_text(out, encoding="utf-8")
print("ok", len(out))
