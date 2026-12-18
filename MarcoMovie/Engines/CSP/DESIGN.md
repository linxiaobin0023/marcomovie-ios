# CSP 引擎落地设计（线 C）

日期：2026-12-18。状态：设计 + Swift 骨架，未接线、未推送。
依据：`marcomovie-ios-validation/csp-prevalidation/RESULT.md`（VM 合成预验证通过）、
`RESEARCH-OpenJDK与Unicorn.md`（OpenJDK Mobile / Unicorn TCI 调研）。
约束：纯本地、自用 IPA（LiveContainer 安装）、不依赖特殊 entitlement/App Extensions、
体验不降级。CSP 是潇洒 124/127、牛虎 167 skipped 的大头，是通过率天花板。

## 1. 总体架构

```
SourceConfig(kind=.cspJar, api="csp_XPath", jar="https://…/spider.jar", ext=…)
        │
CspEngine (Swift, SourceEngine 协议)
        │  ① jar 获取/缓存（按 md5 分目录，见 §3）
        │  ② dex→class 转换管线（导入时一次性，后台+进度，见 §3）
        │  ③ 调用 Spider 方法，拿 CatVod JSON 字符串
        │  ④ CspResultParser 解析为 MediaItem/MediaDetail/PlayResult（已实现，可单测）
        ▼
JvmRuntime (Swift 协议) ── JNI ──► 内嵌 OpenJDK Zero JVM（进程内单实例）
        │                              │
        │                     host.jar（我们写的 Java 宿主层，随 App 打包）
        │                       ├─ com.marcomovie.host.SpiderHost（反射调度入口）
        │                       ├─ android.* shim（见 SHIM-CATALOG.md）
        │                       ├─ org.json / okhttp3 / com.github.catvod.* 宿主类
        │                       └─ dex2jar + ASM（转换工具，跑在同一 JVM 里）
        │                              │
        │                     插件 class jar（URLClassLoader 隔离加载，父=host loader）
        ▼
（可选，Phase 3b）插件 .so ──► Unicorn TCI 模拟 + Bionic/JNI shim（见 §6）
```

关键决策：

- **JVM 进程内单实例、全局串行队列**。OpenJDK Zero 无 JIT，不触碰 iOS W+X；
  `JNI_CreateJavaVM` 一进程只能成功一次，销毁后不可重建，所以 JVM 生命周期 = App 生命周期，
  永不销毁。所有 Spider 调用走一条串行队列（插件普遍非线程安全，安卓端 CatVod 也是串行语义）。
  单次调用超时只能"放弃等待"（Zero 解释线程无法安全中断），超时后该源标记降级，
  队列被占死是已知边界——与 JSEngine 的 JSC 超时边界同类，UI 需可感知。
- **转换在导入时做，不在调用时做**。dex2jar 跑在 Zero 解释器上，201 类样本 VM/JIT 1.7s，
  真机估计十几秒到一分钟（RESULT.md 推论）。导入订阅时后台转换 + 进度提示 + 结果缓存，
  jar md5 不变永不重转；调用路径只剩加载+反射（毫秒级×解释倍率，可接受）。
- **host.jar 与插件隔离**：插件用独立 `URLClassLoader`（父 loader 能看到 host 的
  android.*/org.json/okhttp3 垫片），一个 jar 一个 loader，源删除即弃 loader。
  同一 jar 被多个源共用（顶层 spider）时共享 loader、每源一个 Spider 实例。
- **Spider 接口按 CatVod 原生签名**：`com.github.catvod.crawler.Spider` 抽象类
  （init(Context,String) / homeContent(boolean) / homeVideoContent() /
  categoryContent(String,String,boolean,HashMap) / detailContent(List) /
  searchContent(String,boolean) / searchContent(String,boolean,String) /
  playerContent(String,String,List) / liveContent(String) / destroy()），
  全部返回 CatVod JSON 字符串。host 侧提供该抽象类本体，插件类
  `com.github.catvod.spider.<api 去掉 csp_ 前缀>` 继承它——这是 CSP 生态的既定契约，
  垫片清单第一优先级就是它。
- **结果解析在 Swift 侧**（`CspResultParser`），与 JSEngine 共用 CatVod JSON 语义
  （class/list/vod_play_from/vod_play_url 的 `$$$`/`#`/`$` 分隔），不依赖 JVM 可单测。

## 2. OpenJDK 获取与集成

三条路（RESEARCH 结论），按验证顺序选：

| 路线 | 产物 | 优点 | 风险 | 用途 |
|---|---|---|---|---|
| A. Gluon ios-tools snapshot XCFramework | 真机+模拟器 XCFramework + java.base | 现成、HelloWorld 真机可跑 | snapshot 无 LTS、跟随 head 滚动、模拟器链路未收尾、AGPL-3.0 | **PoC 首选** |
| B. Nucleus jdk-mobile 每日预构建 | 四目标静态库，java.home ~50MB/ABI | JDK 27 GA patch、CI 活跃 | 2026-10 新仓 pre-1.0、成熟度低 | PoC 备选/对照 |
| C. 自建 openjdk/mobile | 静态 libjvm.a + 类库 native 库 + java.home | 版本可 pin、可裁剪模块 | 首跑通 0.5–2 天（Apple Silicon Mac）、全量构建数十分钟、boot JDK 漂移 | **正式版** |

集成形态（与路线无关，骨架按此写）：

- 产物放 `Vendor/OpenJDK/`（不进 git 大文件，CI 脚本下载/缓存；本地 .gitignore）。
  含：`libjvm.a` + 类库 native 静态库（libjava/libnet/libnio/libzip 等）、
  `java.home/`（模块 jimage 或 exploded modules + `lib/tzdb.dat` 等）、`jni.h` 头文件。
- XcodeGen `project.yml` 增加：静态库链接、`-ObjC` 与 symbol_keeper 防 strip
  （Gluon 已知坑）、java.home 作为 bundle resource 拷贝、header search path。
  **注意**：本线不改 project.yml，接线清单见 §7。
- 模块裁剪：`java.base` 必备；插件常用 `java.net.http`（部分 spider 用）、
  `java.sql`（极少）、`java.desktop`（AWT，headless 未构建，默认不支持，命中即报错降级）。
  正式版用 jlink 裁剪到 base + net.http，控制 java.home 体积（目标 <60MB）。
- 启动参数：`-Djava.home=<bundle>/java.home`、`-Xms32m -Xmx256m`（内存上限防 jetsam，
  LiveContainer 下宿主共享内存额度，需真机实测调）、`-Dfile.encoding=UTF-8`、
  `-Duser.home=<沙盒>/csp`、`-Djava.io.tmpdir=<沙盒>/csp/tmp`。
- CI 影响：macos runner 需下载预构建产物（缓存 key 固定版本），构建时长 +下载/链接；
  模拟器版 JVM 若不可用，CI 只验编译+单测（解析层），JVM 冒烟走真机里程碑。

## 3. dex2jar 导入时转换管线

```
jar URL ──下载──► csp/jars/<md5>/spider.jar（校验配置里 ;md5; 后缀，SubscriptionParser 已剥离需保留校验值，见 §7）
                    │ 解压清单：classes.dex (+classes2.dex…) / lib/arm64-v8a/*.so / assets
                    ▼
              dex2jar（JVM 内，com.googlecode.d2j.tools.Dex2jarCmd 程序化调用）
                    ▼
              ASM COMPUTE_FRAMES 重写（修 invokedynamic 缺 stackmap，RESULT.md 已验证，
              必须用不带 reader 的 ClassWriter 构造器）
                    ▼
              csp/jars/<md5>/converted.jar + meta.json（类清单、.so 清单、转换耗时、工具版本）
```

- 工具随包：dex-tools v2.4 的 dex2jar 核心 jar + 依赖（asm、dx 不需要）并入 host.jar，
  约数 MB。dex2jar 是 Apache-2.0，可随包。
- 缓存键 = jar 内容 md5（与 TVBox 配置 `;md5;` 语义一致）；URL 变化但 md5 相同不重转；
  md5 变化自动重转并保留旧缓存至新转换成功（原子切换）。
- 多 dex：classes.dex/classes2.dex 逐个转、合并 class jar（同名类后者不覆盖，记录冲突）。
- 失败分级：下载失败（可重试）/ 非 zip 或无 dex（源不兼容，明确报错）/
  转换异常（记录 dex 版本与异常类名，供兼容性统计）/ 含 .so（标记 needsNative，
  Phase 3a 先跑纯 Java 部分，命中 native 方法时明确报错而非崩溃）。
- 进度：导入流程暴露 `CspConversionState`（downloading/converting/done/failed），
  UI 在源列表显示徽标；转换串行队列，避免多个 jar 同时吃满 CPU/内存。
- 安全面：插件是远程代码，安卓端同样无沙箱；本方案隔离仅限 classloader 与文件目录
  （每 jar 独立工作目录），不承诺安全沙箱，UI 文案不夸大。

## 4. Android shim（摘要，详单见 SHIM-CATALOG.md）

分三层，全部 Java 源码随 host.jar 打包，我们自写：

1. **契约层**（必须完整）：`com.github.catvod.crawler.Spider`、
   `com.github.catvod.net.OkHttp`（插件普遍调的静态封装）、
   `com.github.catvod.utils.*`（Util/Json/Path/… 按命中补）、`org.json.*`（完整实现，
   可移植 AOSP 的 org.json 源码，Apache-2.0）。
2. **android.* 常用面**：`android.content.Context`（抽象类，给出可用实现：
   getFilesDir/getCacheDir/getSharedPreferences/getSystemService 降级）、
   `SharedPreferences`（文件-backed）、`android.util.Log/Base64/Pair`、
   `android.text.TextUtils`、`android.net.Uri`（解析子集）、
   `android.os.Build/Handler/Looper`（降级桩）、`android.app.Activity` 等 UI 类只给空桩
   （命中即抛可诊断异常，不静默假成功）。
3. **三方库面**：OkHttp 本体（插件直接 import okhttp3 的很多）——OkHttp 是纯 Java/Kotlin，
   但依赖 Kotlin stdlib + okio；三者都是普通 jar，可随 host 打包在 JVM 里跑
   （版本对齐安卓端常见 4.x）。同理 Gson、Jsoup（XPath 类 spider 重度依赖，
   纯 Java）直接打包真库，不写垫片。**原则：纯 Java 库打包真身，只有 android.* 才写 shim。**

命中统计：host 侧 ClassLoader 监听 `ClassNotFoundException`/`NoSuchMethodError`，
汇总缺失类/方法签名写日志，作为 shim 补齐的优先级依据（数据驱动，不猜）。

## 5. Swift 骨架（本目录已写）

- `CspEngine.swift`：实现 `SourceEngine`；jar 下载/缓存/转换状态机真实逻辑；
  JVM 未接入时在转换/调用阶段抛带阶段信息的 `EngineError.notImplemented`，
  接线后只换 `JvmRuntime` 实现，引擎本体不动。
- `JvmRuntime.swift`：JVM 边界协议（start / convertDex / invokeSpider / missingClassReport），
  附 `UnavailableJvmRuntime` 占位；真实现走 C 桥 `mm_jvm_*`（JNI 封装，§7 清单）。
- `CspResultParser.swift`：CatVod JSON → 模型，完整实现，可直接单测。
- `DexConversionPipeline.swift`：缓存目录布局、md5、状态枚举、jar 清单探查
  （zip 中央目录解析 dex/.so 条目，不依赖 JVM 即可判定 needsNative 与多 dex）。

## 6. .so / Unicorn（Phase 3b，不在本线骨架内）

按 RESEARCH：Unicorn 从 `1rhino2/unicorn-tci` 自建（GPL-2.0，自用不分发不触发；
只借鉴 AnisetteKit 设计不用其代码）。先决动作：对用户实际 jar 的 .so 做
DT_NEEDED + 导入符号盘点，再决定 shim 面。量级：单 .so 纯计算 PoC 2–4 周，
通用 2–4 个月。Phase 3a 先交付纯 Java CSP（覆盖面以实际源盘点为准），
.so 源明确标注降级，不假装可用。

## 7. 接线清单（本线未改的现有文件，合并时逐项做）

1. `MarcoMovie/Engines/EngineRegistry.swift`：`.cspJar` 改返回 `CspEngine()`。
2. `MarcoMovie/Engines/PlaceholderEngines.swift`：删除 `CspJarEngine` 占位类。
3. `MarcoMovie/Engines/SubscriptionParser.swift`：csp 源 `enginePending` 不再置 true
   （或按 jar 是否含 .so 动态判定）；保留 `;md5;` 校验值传入 `SourceConfig`
   （需给 Models 加字段或复用 ext 约定，合并时定）。
4. `project.yml`：Vendor/OpenJDK 静态库链接、java.home + host.jar 资源、
   header search path、`-ObjC`/symbol keeper、.gitignore 排除 Vendor 大文件。
5. 新增 C 桥：`MarcoMovie/Engines/CSP/JvmBridge.h/.c`（JNI_CreateJavaVM +
   SpiderHost 静态方法调用 + 异常转字符串），Swift 侧 `NativeJvmRuntime` 实现协议。
6. `scripts/ci-build.sh`：下载/缓存 OpenJDK 预构建产物（固定版本+校验和）、
   host.jar 构建步骤（javac 打包 shim 源码，CI 上有 JDK）、产物缺失时降级为
   无 JVM 编译（骨架可独立编译，CI 不被 Vendor 阻塞）。
7. `MarcoMovieTests/`：新增 CspResultParserTests（骨架已可测）、
   DexConversionPipeline 的 zip 清单探查测试。
8. UI：源列表转换状态徽标、导入进度（Features 层，另线）。

## 8. 验证顺序（每步可独立判定成败）

1. **解析层单测**（现在就能跑）：CspResultParser 对合成 CatVod JSON 全覆盖。
2. **JVM 点火 PoC**（真机）：Gluon XCFramework 集成，App 内起 JVM 跑 HelloWorld +
   URLClassLoader 加载合成 class jar（复用验证套件大样本），测冷启动耗时与内存。
3. **转换管线真机测**：dex2jar+ASM 在 Zero 上转 201 类样本，实测耗时
   （验证"十几秒到一分钟"估计），决定进度 UI 与缓存策略是否够。
4. **host 契约层**：Spider 抽象类 + org.json + OkHttp 真库打包，合成 spider
   （自写，模拟 XPath/OkHttp 用法）端到端 home→detail→play。
5. **真实 jar 首跑**：用户实际订阅的 spider.jar（牛虎/潇洒），home 出数据即过；
   缺失类统计驱动 shim 补齐轮次。
6. **.so 盘点**：统计实际 jar 的 .so 占比与导入符号，决定 Phase 3b 投入。
