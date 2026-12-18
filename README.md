# MarcoMovie iOS

MarcoMovie 的 iOS 原生版：一个**纯本地、功能不降级**的影视聚合 App，对标安卓版 MarcoMovie（`com.pilipala.marcomovie`）的完整能力——多类型内容源（HTTP CMS / JS / Python / CSP jar）、播放、下载、局域网投屏与服务、网盘与媒体库账号等，全部在设备本地运行。

## 项目定位与原则

- **原生 App**：SwiftUI + Swift，部署目标 iOS 16+，arm64。按标准原生 iOS App 的方式设计与开发，不为某个安装方式扭曲架构。
- **LiveContainer 只是安装容器**：自用场景下通过 LiveContainer 把 IPA 装进手机，它仅承担「安装/更新」这一件事。App 本身不依赖 LiveContainer 的私有能力；唯一需要留意的约束是避免依赖 guest 无法使用的特殊 entitlement 与 App Extension。App Store 分发不在范围内。
- **纯本地，不降级**：不设伴侣服务、不把功能挪到服务器上换取实现便利。安卓版有的能力，iOS 版用 iOS 原生等价机制实现（例如后台常驻用静音音频保活、DLNA 组播发现用 /24 单播扫描、CSP jar 用 dex2jar + 内嵌 JVM 执行、一键更新用 `livecontainer://install` URL Scheme）。体验标准是与安卓版 100% 功能对齐或更好，不接受功能阉割式移植。
- **零第三方依赖（当前阶段）**：Phase 0/1 只用系统框架（SwiftUI、AVFoundation、Foundation、UIKit 等）。后续阶段引入的运行时（QuickJS、OpenJDK Zero、Unicorn、libtorrent 等）以源码/静态库形式内嵌并单独评估，不走包管理器随手拉依赖。
- **工程文件不入库**：Xcode 工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 依据 `project.yml` 生成，`*.xcodeproj` 已写入 `.gitignore`。改工程配置改 `project.yml`，不要手改生成的工程。

## 目录结构

```
marcomovie-ios/
├── project.yml                  # XcodeGen 工程定义（工程配置的唯一事实来源）
├── README.md                    # 本文件
├── ROADMAP.md                   # 六阶段里程碑、验收标准与风险
├── .github/workflows/
│   └── build-ipa.yml            # CI：无签名构建并打包 IPA
├── MarcoMovie/
│   ├── App/                     # App 入口、根视图、导航结构
│   ├── Features/                # 业务功能（首页/分类/详情/搜索/收藏/历史/设置等）
│   ├── Engines/                 # 内容源引擎（HTTP CMS、JS、Python、CSP 等）
│   ├── Player/                  # 播放器（AVPlayer 及后续内核）
│   ├── Models/                  # 数据模型
│   ├── Storage/                 # 本地存储（收藏/历史/源配置等）
│   ├── Networking/              # 网络层
│   ├── Core/                    # 主题与通用组件
│   ├── Logging/                 # 统一日志：AppLogger、LogView、ShareSheet
│   └── Debug/                   # 调试工具（见下）
│       ├── DebugHomeView.swift  # 调试入口页（标题「调试」）
│       ├── KeepAliveView.swift  # 后台保活测试：静音音频保活 + 前台/后台会话下载 + ATS 测试
│       ├── DLNAView.swift       # DLNA 发现测试：组播尝试 + /24 单播 SSDP + Bonjour
│       ├── UpdateChainView.swift# 更新链测试：livecontainer://install + 分享文件导入
│       └── EnvironmentView.swift# 环境信息：设备/容器/权限/电量/存储汇总
└── build/                       # 构建产物（不入库）
```

`Debug/` 里的四个模块由先期验证套件迁入并适配为主 App 的调试功能：去掉各自的外层导航容器（复用主 App 导航栈）、下载管理类改名为 `DebugDownloadManager` 以免与正式下载模块重名、后台下载 session identifier 为 `app.marcomovie.ios.bgdownload`；日志统一走 Logging 层的 `AppLogger`。它们既是日常调试工具，也是真机上复核后台保活、局域网发现、更新链三项能力的入口。

## 构建方法

产物是**无签名 IPA**（`MarcoMovie.ipa`，内含 `Payload/MarcoMovie.app`），供 LiveContainer 导入安装。两条路径任选其一，命令与 CI 保持一致。

### 路径一：GitHub Actions（推荐，无需 Mac）

仓库的 `.github/workflows/build-ipa.yml` 是极简外壳（`macos-latest` runner，GitHub App 无 workflows 权限、由仓库所有者手动维护一次），构建逻辑全部在 `scripts/ci-build.sh`：`brew install xcodegen` → `xcodegen generate` → 可选 SwiftLint（有则跑、无则跳过，永不让 CI 因它失败）→ 无签名 `xcodebuild`（输出 tee 到 `build.log`）→ 打包 `Payload` 为 `MarcoMovie.ipa` → 上传 artifact。注：`macos-14` runner 配置已不受支持（2026-12-18 实测 job 直接 cancelled），不要改回。

- 触发方式：手动 `workflow_dispatch`，或 push 到 `main` 分支自动触发。
- 取产物：仓库 Actions 页打开对应 run，在 Artifacts 里下载 `MarcoMovie-ipa`，解压得到 `MarcoMovie.ipa`。
- 构建失败时，run 里还会多一个 `build-log` artifact，内含完整的 `build.log`，先看它定位编译错误。

### 路径二：本地 Mac

前置：Xcode（支持 iOS 16 SDK 及以上）、Homebrew。

```bash
# 1. 安装 XcodeGen（只需一次）
brew install xcodegen

# 2. 在仓库根目录生成 Xcode 工程
xcodegen generate

# 3. 无签名构建（与 CI 完全一致）
set -o pipefail
xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie -configuration Release -sdk iphoneos -destination generic/platform=iOS -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build 2>&1 | tee build.log

# 4. 打包 IPA
APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
rm -rf build/Payload MarcoMovie.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -qry ../MarcoMovie.ipa Payload)
ls -lh MarcoMovie.ipa
```

日常开发调试也可以在第 2 步后直接 `open MarcoMovie.xcodeproj`，用 Xcode 跑模拟器；但保活、DLNA、更新链等能力只能真机验证（见下）。

## 当前状态

**Phase 2a 阶段**（详见 [ROADMAP.md](ROADMAP.md)）：

- 工程地基与 CI 已就绪：XcodeGen 工程定义、无签名构建流水线、调试模块与统一日志。
- **HTTP CMS 引擎可运行**：可添加 HTTP 类内容源并拉取首页/分类/详情数据。
- **AVPlayer 可播直链**：直链视频（含 HLS）可正常播放。
- **订阅配置导入**：源管理页粘贴 TVBox/CatVod 风格订阅 URL 导入，脏 JSON（注释/尾逗号/单引号/整体 Base64）容错修复；type 1/4 走 HTTP CMS、type 3 的 .js 走 JS 引擎，.py/CSP 源保留条目并标注「引擎待接入」；订阅可刷新（按 siteKey 保留源 id 与启用状态）、删除。
- **JS 引擎可运行**（JavaScriptCore，系统框架零依赖）：CatVod JS spider 的 init/home/category/search/detail/play，宿主桥含 req 同步/异步、local 持久化、md5/sha/base64、sleep/setTimeout、fetch/URL 基础 polyfill；脚本远程加载 + 本地缓存（TTL 6 小时、刷新失败用旧缓存）；单次调用 30s 超时与异常隔离。drpy 规则形态脚本明确提示待 Phase 2b。
- **其余引擎占位**：drpy（Node）、WebView、Python、CSP（dex2jar + Zero JVM + .so 模拟）等引擎已有接口占位，尚未接入真实运行时，分别在 Phase 2b、Phase 3 落地。
- 下载、局域网服务、网盘/媒体库账号、弹幕/字幕/AI 等能力按路线图在 Phase 4、Phase 5 落地。

四个关键技术点的验证状态：CSP 链路已在 VM 上完成合成预验证（dex → class 转换、动态加载、反射调用全通，并定位了 invokedynamic 缺 stackmap frame 的坑与 ASM 修复法）；后台保活、DLNA 单播发现、更新链三项已备好真机调试入口，待真机实测判定。

## 真机验证说明

模拟器验证不了的东西一律上真机：后台保活与锁屏下载、本地网络权限与 DLNA 发现、LiveContainer 更新链、音频中断恢复、电量消耗等。流程如下：

1. 按上面任一路径构建出 `MarcoMovie.ipa`，导入 LiveContainer 安装并启动。
2. 手机连家里 Wi-Fi（DLNA 测试需要电视/盒子/NAS 在同一局域网）；记下开始电量。
3. 打开 App 内「调试」页，依次使用四个工具：
   - **环境信息**：点「刷新并记录」，把设备型号、iOS 版本、容器路径、后台模式声明、电量等写入日志。
   - **后台保活测试**：开保活开关 → 开始前台下载 → 切后台/锁屏等待 10 分钟以上（正式判读建议 60 分钟）→ 回来看保活时长、累计后台时长与下载字节；再单独测一轮后台会话下载；顺手测 ATS 明文 HTTP 请求。
   - **DLNA 发现测试**：开始扫描，首次弹出的本地网络权限必须允许；看单播扫描能否发现设备并解析设备名（组播发送失败是预期结果，不算失败）。没发现时用手动 IP 查询填电视 IP 再试。
   - **更新链测试**：填入测试 IPA 直链，点「打开安装链接」，观察是否跳到 LiveContainer 完成安装；覆盖安装后重新打开 App，确认旧数据（日志等）保留。
4. 到「调试 → 日志」页分享导出日志文件，附每项截图、测试时长与起止电量，一并回传判读。日志 tag 保持稳定（如 `HEARTBEAT`、`DL-FG`、`DL-BG`、`BGSESSION`、`DLNA`、`BONJOUR`、`UPDATE`、`ENV`、`ATS`），便于对照判据。
5. 构建阶段若遇编译错误，回传 `build.log` 中报错原文（CI 失败时在 `build-log` artifact 里）。

通过判据与失败备选见 [ROADMAP.md](ROADMAP.md) 各阶段「验收标准 / 风险与备选」。
