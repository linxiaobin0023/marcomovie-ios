# Drpy 引擎

- `drpy-host.js`：drpy 规则宿主（自研），把 `var rule={...}` 包装成 CatVod spider。
- `DrpyHostJS.swift`：由 .js 生成的 Swift 字符串，勿手改。重新生成：
  `python3 scripts/gen-drpy-host.py`（待补脚本，或按生成逻辑手动跑）。
- `DrpyEngine.swift`：SourceEngine 实现，复用 JSEngine 运行时（注入 scriptLoader
  合成「宿主 JS + 规则 JS + rule 暴露尾巴」），不改 JSEngine 本体。
- 本地验证：`node TestsNode/drpy-host.test.js`（抽取 JSEngine prelude 真桥 + mock 网络）。
