# CSP 引擎交接任务包（给 Codex）

日期：2026-12-19。工程：`~/workspace/marcomovie-ios`（SwiftUI iOS App，XcodeGen 生成工程，
bundleId `app.marcomovie.ios`，部署目标 iOS 16.0，arm64）。
任务一句话：**把 CSP（CatVod Java 插件 jar）引擎从「骨架+宿主层已落盘、JVM 未验证」
推进到「真实 CSP jar 在 iOS 模拟器里 home/detail/play 出数据」**。

先读这三份再动手，不要推翻已有设计：
- `MarcoMovie/Engines/CSP/DESIGN.md`（总体架构与关键决策）
- `MarcoMovie/Engines/CSP/SHIM-CATALOG.md`（shim 分级清单）
- `scripts/openjdk-接入说明.md`（OpenJDK 产物盘点，含 minos/空壳切片等坑）

## 1. 背景：为什么 CSP 是最大瓶颈

MarcoMovie 是 TVBox 生态播放器 iOS 原生版，源引擎共六条：HTTP CMS/T4、JS
（JavaScriptCore）、drpy、Python（CPython 3.11 嵌入）、WebView 嗅探、**CSP**。
前五条已接入并经真实配置自测；CSP 未打通，是通过率天花板。

五份用户真实配置在 Mac 模拟器自测的最新结果（2026-12-18 夜）：

| 配置 | 总站 | 试跑 | 通过 | 跳过（CSP） |
|---|---|---|---|---|
| 牛虎 | 197 | 30 | 25–26 | 167（其中 155 为 CSP） |
| 潇洒 | 127 | 8 | 6 | 119（CSP） |
| 摸鱼儿 | 101 | 0 | 0 | **101（全 CSP）** |
| 王二小 | 97 | 0 | 0 | **97（全 CSP）** |
| 补充配置 | 2 | 1 | 1 | 1 |

即：摸鱼儿、王二小两份订阅整份是 `csp_` Java 插件站，CSP 不通 = 两份配置完全不可用；
牛虎另有 155 个 CSP 站被跳过。剩余非 CSP 失败均为源站问题（410 下架、403 拦截、超时），
与代码无关，不要去修。

自测订阅清单在 `scripts/config-test-urls.txt`（牛虎/潇洒/摸鱼儿/王二小/补充配置）。

## 2. 已完成（查实际文件核实，2026-12-19）

### 2.1 Swift 侧骨架（`MarcoMovie/Engines/CSP/`）

- `CspEngine.swift`（168 行）：实现 `SourceEngine` 协议
  （home/category/search/detail/play）；jar 下载、md5 缓存、转换状态机、
  类名推导（`csp_XPath` → `com.github.catvod.spider.XPath`）为真实逻辑。
- `CspResultParser.swift`（148 行）：CatVod JSON → 模型完整实现
  （home/class、detail 的 `$$$`/`#`/`$` 线路剧集、play 的 parse=1 明确报错、
  header 两种形态），无 JVM 依赖，已有单测。
- `DexConversionPipeline.swift`（144 行）：缓存布局
  （Application Support/csp/jars/<md5>/）、md5、zip 中央目录探查
  （不解压判定多 dex / 含 .so / assets，导入阶段标 needsNative）。
- `JvmRuntime.swift`（62 行）：JVM 边界协议
  （start/convertDex/createSpider/invokeSpider/destroySpider/缺失类统计）+ 占位实现。
- `NativeJvmRuntime.swift`（213 行）：真实运行时实现，`#if MM_CSP_JVM` 守卫；
  未开启时抛带路线说明的 `notImplemented`。含 bundle 内 `lib/modules`、
  `host.jar` 定位与明确报错。
- `JvmBridge.c`（326 行）/ `JvmBridge.h`（22 行）：JNI C 桥。
- `MarcoMovie/Debug/CspTestRunner.swift`（170 行）：自测入口，启动参数
  `-MMCspTest <jar 路径或 URL> [api] [ext]`（api 默认 `csp_Douban`），自动跑
  JVM 点火+ping → jar 落盘 → 清单探查 → dex 转换 → createSpider →
  homeContent → 结果解析，增量写 Documents/csp-test.json，日志前缀 `CSPTEST`。
- `MarcoMovieTests/CspPayloadTests.swift`：CSP 相关单测。

### 2.2 Java 宿主层 host.jar（源码 `MarcoMovie/Engines/CSP/host/`）

- `host/src/com/marcomovie/host/`：SpiderHost（JNI 反射调度入口）、
  HostContext、HostApplication、FileSharedPreferences。
- `host/src/com/github/catvod/`：契约层 crawler.Spider(+SpiderDebug)、
  net.OkHttp+OkResult、utils.Util/Json/Path/Prefers/Notify。
- `host/src/org/json/`：JSONObject/JSONArray/JSONTokener/JSONStringer/
  JSONException/JSONString（自写，AOSP 语义；不要换 Maven 版 org.json）。
- `host/src/android/`：约 60 个 shim 类（app/content/graphics/net/os/provider/
  text/util/view/webkit/widget），P0/P1 面，清单见 SHIM-CATALOG.md。
- `host/test/`：合成 spider + TestMain（桌面 JVM 验证，不进 host.jar）。
- 构建：`bash scripts/build-host-jar.sh`（javac --release 8 → `build/host.jar`，
  已产出 4.9MB）；验证：`bash scripts/test-host-jar.sh`（合成 spider
  home/category/detail/search/play + 缺失类统计；有 dx 时加跑
  dex → convertDex → 加载全管线）。
- 三方库真身在 `Vendor/host-deps/`（gitignored，脚本缺失自动下载）：
  OkHttp 4.12.0 + Okio 3.9.0 + Kotlin stdlib 1.9.24、Gson 2.11.0、
  Jsoup 1.18.1、ASM 9.7.1、dex2jar 2.4 核心 7 jar。

### 2.3 OpenJDK 接入

- `scripts/fetch-openjdk.sh`（135 行）：下载 Gluon/openjdk-mobile ios-tools
  snapshot 预构建（sha256 钉死）：`OpenJDK.xcframework`（静态库，真机 arm64 +
  模拟器 arm64 完整，**模拟器 x86_64 切片是空壳**，工程 ARCHS=arm64 不受影响）+
  `java_bundle-{device,simulator}`（java.home 形态，仅 `java.base` 一个模块，
  OpenJDK 27-internal，Zero 解释器无 JIT）。产物在 `Vendor/OpenJDK/`（gitignored，
  本机已下载就位）。
- `project.yml` 已接线：`Vendor/OpenJDK/OpenJDK.xcframework` 只 link 不 embed、
  `MM_CSP_JVM` 编译条件（Swift + C 侧）、bridging header 指向 JvmBridge.h、
  头文件搜索路径、postbuild 装 java_bundle 与 host.jar
  （`scripts/csp-xcode-postbuild.sh`，74 行；另有 `scripts/csp-java.security`）。
- `scripts/ci-build.sh` 已含 CSP 段：fetch-openjdk + build-host-jar 并行拉取，
  失败时剥离 CSP 块降级为无 JVM 构建（不阻塞主构建）；模拟器 CSPTEST 段
  （`MM_CSP_TEST_JAR` 或默认 `Vendor/csp-samples/niuhu-spider.jar`）。
- `SubscriptionParser` 已放行 csp 源（type 3 的 `csp_` 类名 → kind=.cspJar，
  jar 取 site.jar 或顶层 spider），EngineRegistry 返回 `CspEngine()`。

### 2.4 真实 jar 样本（`Vendor/csp-samples/`，gitignored）

- `niuhu-spider.jar`（1.8MB，96 个直接继承 Spider 的类 + 32 个二级子类）、
  `xiaosa-spider.jar`（2.0MB，76 + 22 个），及对应订阅 JSON 与
  `SPIDER-CLASSES.md` 类盘点。默认自测 api 为 `csp_Douban`。

### 2.5 前置预验证（VM 侧，已通过）

合成样本走完 `javac --release 8 → jar2dex → CSP 风格 jar → dex2jar 转回 →
URLClassLoader 动态加载反射调用`，输出逐字一致；含 lambda/invokedynamic 的
dex 转回缺 stackmap frame 会 VerifyError，**过 ASM COMPUTE_FRAMES 重写即修复，
正式管线默认带此步**。细节见 DESIGN.md 引用的预验证结论。

## 3. 卡点（诚实状态，不要假设已通）

- **JVM 在 iOS 模拟器/真机点火从未验证成功**。骨架、host.jar、JNI 桥、接线
  全部落盘，但截至交接时没有任何一轮 `CSPTEST` 成功记录（ping/home 出数据）。
  这是第一道关，先打通它再谈兼容率。
- 已知风险（来自接入说明，未实测）：
  - OpenJDK 对象 minos 真机 17.5 / 模拟器 18.2，高于部署目标 16.0，ld 警告
    不阻断，但 iOS < 17.5 真机能否跑未测。
  - java_bundle 无 `conf/`、无 cacerts、无 tzdb.dat：HTTPS 信任库是否走
    KeychainStore、java.time 时区回退、`java.security` 默认值，均待验证；
    兜底是从展开式 java.base（`Vendor/OpenJDK/java.base-*` 已下载）补文件
    或自建 jlink。`build/` 下已有 cacerts/tzdb.dat/logging.jar 等补文件尝试。
  - Zero 解释器上 dex2jar 转换耗时未实测（估计十几秒到一分钟/大 jar），
    必须导入时后台转换 + md5 缓存，调用路径不许现转。
  - 真实 d8 dex 与合成 dx dex 差异（dex 版本/脱糖）未验证。
  - android.* 覆盖面决定兼容率，长尾靠 host 侧缺失类/方法统计迭代，不要猜。
- **含 .so 的 jar**：Phase 3a 只交付纯 Java CSP；含 .so 明确标 needsNative、
  命中 native 明确报错。Unicorn TCI 模拟是 Phase 3b，**不在本任务范围**，
  但请盘点样本 jar 的 .so 占比并记录。
- CSP 线此前长时间无活动、无最终报告，上述状态以文件现状为准；若发现与本文
  不符，以代码为准并在报告中指出。

## 4. 目标与验收标准

按顺序逐关验收，每关留证据（日志/JSON/截图路径）：

1. **JVM 点火**：模拟器启动 App，`-MMCspTest` 跑通 ping，
   csp-test.json 中 `ping` 有值、无 dyld/JNI 崩溃。
2. **合成 spider 端到端**：host/test 合成 spider 在模拟器 JVM 内
   home/category/detail/search/play 出数据（桌面 test-host-jar 已有，
   要的是模拟器内）。
3. **真实 jar 首跑**：`Vendor/csp-samples/niuhu-spider.jar` +
   `csp_Douban`（或任一纯 Java 类）home 出分类与条目
   （csp-test.json `categoryCount/itemCount > 0`），detail 出线路剧集，
   play 出直链或 parse 标记。
4. **配置自测可测**：跑 `scripts/mac-build.sh --sim-tests`，摸鱼儿/王二小
   不再全 skipped（CSP 站进入试跑），牛虎/潇洒 CSP 站开始出通过数；
   报告各配置通过率与剩余失败的缺失类 Top 列表。
5. **构建成功**：真机 Release IPA 构建成功（含 JVM 静态库），
   降级路径（无 Vendor/OpenJDK 时剥离 CSP 块）仍可构建。
6. **回归**：全部单元测试通过；JS/drpy/Python/CMS/WebView 引擎自测
   通过率不下降。

不要求：.so 插件运行、真机验证（里程碑轮统一做）、App Store 合规。

## 5. 关键文件路径

```
MarcoMovie/Engines/CSP/
  DESIGN.md / SHIM-CATALOG.md     设计与 shim 清单（先读）
  CspEngine.swift                 SourceEngine 实现
  CspResultParser.swift           CatVod JSON 解析（已完成，勿重写）
  DexConversionPipeline.swift     jar 缓存/清单探查
  JvmRuntime.swift                JVM 边界协议
  NativeJvmRuntime.swift          真实运行时（MM_CSP_JVM 守卫）
  JvmBridge.c / JvmBridge.h       JNI C 桥
  host/src/...                    Java 宿主层源码（android.* shim 等）
  host/test/...                   合成 spider + TestMain
MarcoMovie/Debug/CspTestRunner.swift   -MMCspTest 自测入口
MarcoMovie/Engines/SubscriptionParser.swift  csp 源解析（已放行）
MarcoMovie/Engines/EngineRegistry.swift      .cspJar → CspEngine()
project.yml                       OpenJDK 链接/MM_CSP_JVM/bridging header
scripts/
  fetch-openjdk.sh                OpenJDK 下载（sha256 钉死）
  build-host-jar.sh               host.jar 构建（需 JDK 17）
  test-host-jar.sh                桌面 JVM 验证
  csp-xcode-postbuild.sh          java_bundle/host.jar 装入 bundle
  csp-java.security               Java 安全配置
  openjdk-接入说明.md             产物盘点与坑
  mac-build.sh                    本地 Mac 构建（见 §6）
  ci-build.sh                     CI/本地共用构建+自测脚本（含 CSPTEST 段）
  config-test-urls.txt            五份配置自测清单
Vendor/（gitignored，缺失时脚本自动下载）
  OpenJDK/                        XCFramework + java_bundle
  host-deps/                      OkHttp/Gson/Jsoup/ASM/dex2jar 等
  csp-samples/                    真实 jar 样本 + 类盘点
build/host.jar                    已构建宿主 jar（4.9MB）
```

## 6. 构建与验证命令（Mac 本地优先）

开发机是用户的 Mac（M1 Max/64GB，macOS 27、Xcode 27.3），经 SSH 访问；
本地一轮构建约 1 分钟，云端 CI 约 25 分钟含排队，**优先本地**。

```bash
# 在工程根目录（VM 侧）运行：同步代码到 Mac 并远程构建
bash scripts/mac-build.sh              # 只打真机 IPA（默认不拉回，IPA 留在 Mac）
bash scripts/mac-build.sh --sim-tests  # + 模拟器单测与五份配置自测

# host.jar 桌面验证（VM 或 Mac，需 JDK 17）
bash scripts/build-host-jar.sh
bash scripts/test-host-jar.sh

# OpenJDK 产物（Vendor/OpenJDK 缺失时）
bash scripts/fetch-openjdk.sh
```

注意：
- `mac-build.sh` rsync 时排除 `Vendor/` 与 `build/`，Mac 侧
  `~/marcomovie-ios-build/` 需自备 Vendor（fetch 脚本在 Mac 上跑，
  ci-build.sh 已含拉取与缓存逻辑）。
- 模拟器必须是 arm64（x86_64 切片无 JVM）。
- IPA 不要经隧道拉回（极慢）；留在 Mac，局域网 http 服务分发。
- 推送 GitHub 需用户批准卡：**不要自行推送**，攒批交主线统一推。

## 7. 约束（硬性）

- **纯本地**：不引入伴侣服务/云端转换；dex 转换、JVM、插件执行全在设备内。
- **LiveContainer 自用分发**：按原生 iOS App 标准开发，LiveContainer 只是
  安装容器；不依赖特殊 entitlement（组播/App Groups/iCloud/远程推送/
  Associated Domains）和 App Extensions；guest 权限归 host 共享。
- **不要改 UI**（D4 极简毛玻璃定调已落地）、**不要改其他引擎**
  （JS/drpy/Python/CMS/WebView/mpv 播放器），只动 CSP 相关文件；
  必须改接线点时最小改动并在报告中列明。
- JVM 进程内单实例、全局串行、永不销毁（DESIGN.md 关键决策，不要推翻）。
- 转换在导入时做并缓存，调用路径不现转；超时只能放弃等待并标记降级，
  UI 可感知，不许挂死。
- 含 .so 的 jar 明确标 needsNative 并报错，不许假装能跑、不许静默失败；
  parse=1 不许假装直链（走 WebView 嗅探或明确报错）。
- 订阅地址等用户私有配置不要提交进公开仓库；样本 jar 在 Vendor/（gitignored）
  不要入库。
- 体验不降级：CSP 站打开速度、错误提示要对齐其他引擎的既有行为。

## 8. 报告要求

完成或卡住时报告：每关验收证据（csp-test.json 关键字段、配置通过率表、
构建结果）、缺失类/方法 Top 列表、.so 占比盘点、改动文件清单、
剩余卡点与下一步建议。卡住超过一轮迭代无进展时，明确说卡在哪一层
（dyld/JNI/JVM 启动/host 契约/shim 缺失/源站网络），不要干等。
