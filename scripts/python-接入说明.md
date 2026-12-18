# Python 引擎接入说明（并行线 B，2026-12-18）

## 方案要点

- **运行时**：BeeWare Python-Apple-support **3.11-b15**（CPython **3.11.18**，
  2026-12-10 发布，min iOS 13.0）。选 3.11 而非最新 3.15：安卓版内嵌
  CPython 3.11.17，TVBox `.py` 源按 3.11 语义编写，兼容优先且包最小。
  - 下载：https://github.com/beeware/Python-Apple-support/releases/download/3.11-b15/Python-3.11-iOS-support.b15.tar.gz
  - iOS 包 32,579,571 字节（约 31MB），sha256
    `576602a004a1c2f89e8085d913b4ab125396b0a02d554ea83e26bfc0e47d4636`
    （已实测下载校验一致）。
  - 解包后 `Python.xcframework` 约 111MB：ios-arm64 切片 24MB、
    模拟器切片 42MB、共享标准库 `lib/python3.11` 46MB。
  - 进 IPA 的增量（真机）：Python.framework 二进制 + 标准库 + lib-dynload
    转出的 frameworks，压缩后估计 IPA 增加约 15–25MB（未实测，待 CI 验证）。
    可裁剪：删 test/idlelib/tkinter 等无用标准库子包能再省数 MB，二期做。
- **第三方包**：只预装纯 Python 包（requests/urllib3/certifi/idna/
  charset-normalizer/beautifulsoup4/soupsieve），零原生扩展，
  避开 `.so` 转 framework 的签名与 LiveContainer 加载问题。
  cryptography、lxml、Crypto 等原生包不在此列：源脚本若 import，
  需 BeeWare mobile-forge 构建 iOS wheel 后走 postbuild 的
  process_dylibs 转换，属二期兼容工作。
- **宿主桥**：全局单解释器 + 串行队列；Swift↔Python 只走 JSON
  （base64 入参、临时文件回读结果），C API 只用
  Py_Initialize/PyRun_SimpleString。bootstrap 内置 `base.spider`
  垫片（fetch/post/html/log/getProxyUrl 等），方法分发带签名回退
  （category 两参/四参、search 两参/三参、home 无参/带 filter），
  返回 dict 或 JSON 字符串均可，统一喂现有 CmsParser。
  bootstrap 已在桌面 CPython 用假 spider 验证五方法全通（2026-12-18）。
- **LiveContainer guest 兼容**：Python.framework 是普通动态框架，
  随 guest 的 Frameworks 一起被 LC 重签名加载，不依赖特殊 entitlement；
  lib-dynload 扩展经 BeeWare 官方流程转成 Frameworks/*.framework +
  .fwork 占位，dlopen 路径在 guest bundle 内，原理上与普通 App 一致。
  标准库与 site-packages 是 bundle 内普通文件。风险点只剩 LC 对
  guest 内嵌多 framework 的重签名完整性，需真机里程碑验证；
  模拟器 CI 先行验证解释器能起、假 spider 能跑。
- **超时边界**：与 JS 引擎相同，30s 超时只放弃等待，Python 底层
  跑完才释放串行队列；卡死源会拖住后续 Python 源（不影响其他引擎）。

## 新增文件（本次，未改任何现有文件）

- `scripts/fetch-python.sh` — 下载+校验 XCFramework、准备纯 Python 包
- `scripts/python-xcode-postbuild.sh` — Xcode 构建阶段：装标准库/site-packages
- `scripts/python-接入说明.md` — 本文件
- `MarcoMovie/Engines/Python/PythonRuntime.swift` — 解释器与 bootstrap
- `MarcoMovie/Engines/Python/PythonSpiderEngine.swift` — SourceEngine 实现

两个 Swift 文件整文件由 `#if MM_PYTHON_ENGINE` 守卫，未接线前
不参与编译、类名不与占位 PythonEngine 冲突，可安全先行合入。

## 接线清单（主线合入时逐项做）

1. `.gitignore` 加 `Vendor/`（XCFramework 与包不入库，CI 现场下载）。
2. `scripts/ci-build.sh` 在 xcodegen 前加一步 `scripts/fetch-python.sh`
   （CI 有网；约 31MB 下载 + pip 包，建议加 actions/cache 缓存 Vendor）。
3. `project.yml` MarcoMovie target：
   - `dependencies: [{ framework: Vendor/Python.xcframework, embed: true }]`
   - `postBuildScripts: [{ name: Install Python stdlib, script: '"$SRCROOT/scripts/python-xcode-postbuild.sh"' }]`
     （XcodeGen postBuildScripts 默认在资源拷贝后执行，符合 utils.sh 要求）
   - settings 加 `ENABLE_USER_SCRIPT_SANDBOXING: NO`、
     `SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) MM_PYTHON_ENGINE"`
   - sources 排除 `MarcoMovie/Engines/Python` 无需做（守卫已处理），
     但注意 `.py` 文件不要放进 MarcoMovie/ 目录以免被当资源拷贝。
4. `PlaceholderEngines.swift` 删除占位 `PythonEngine` 类；
   `EngineRegistry.makeEngine` 的 `.python` 改返回 `PythonSpiderEngine()`。
5. `SubscriptionParser.swift` 中 .py 源的 `enginePending` 置否
   （当前 .py 源标待接入，引擎就绪后放行；ConfigTestRunner 的
   skipped 统计随之变化，摸鱼儿/王二小全 skipped 若含 .py 站将开始试跑）。
6. CI 自测加一个假 .py spider 用例（或单测调 PythonRuntime 跑内嵌脚本），
   验证模拟器里解释器初始化 + 五方法返回；真机里程碑再验 LC 加载。

## 风险

- **IPA 体积**：+15–25MB 估计，未实测；与 Node/CSP 引擎叠加后包会继续涨。
- **原生包缺失**：import cryptography/lxml/Crypto 的源会直接报错，
  兼容率取决于用户实际 .py 源的 import 面，二期按需补 mobile-forge wheel。
- **LC 重签名**：guest 内嵌 framework 数量从 0 增至数十个
  （lib-dynload 每个 .so 一个 framework），LC 签名/加载需真机确认。
- **串行队列卡死**：同 JS 引擎已知边界，Python 源互拖。
- **3.11 生命周期**：3.11 安全支持到 2027-10，BeeWare 仍在发版；
  源生态若整体升 3.12+ 再评估迁移，届时改 fetch 脚本三行即可，
  但标准库路径 `python3.11` 在 postbuild 与 PythonRuntime 中各有一处需同步。
