import Foundation

// MARK: - 占位引擎总览
//
// 除 HTTP CMS 外的五种源引擎目前均为占位实现：所有方法直接抛
// `EngineError.notImplemented`，并在错误里带上各自的集成路径，
// UI 层可据此提示「该源类型尚未集成」而不是崩溃或空白。
//
// 阶段归属（大致对应 ROADMAP，具体以文档层 ROADMAP 为准）：
// - Phase 2：QuickJS、Node drpy、WebView 引擎（JS 生态，见 ROADMAP）
// - Phase 3：Python、CSP jar 引擎（DEX 转译 + JVM + .so 模拟，最高风险）
//
// 每个引擎注释里写清集成路径；真正实现时替换对应类内部即可，
// `SourceEngine` 协议与 `EngineRegistry` 无需改动。

/// 占位引擎公共抛错逻辑。
private enum Placeholder {
    static func fail<T>(kind: SourceKind, integrationPath: String) throws -> T {
        AppLogger.shared.log("ENGINE", "占位引擎被调用 kind=\(kind)，尚未集成")
        throw EngineError.notImplemented(kind: kind, integrationPath: integrationPath)
    }
}

// MARK: - QuickJS（Phase 2）

/// QuickJS JS 源引擎（占位）。
///
/// 集成路径：
/// 1. 引入 QuickJS XCFramework（自编译 bellard/quickjs 或社区预编译包，
///    需 arm64 真机 + 模拟器双架构，零第三方依赖原则下以 vendored XCFramework 形式入仓）。
/// 2. 复用安卓版 MarcoMovie 的 js-host 宿主脚本：在 JS 上下文里注入与安卓一致的
///    全局对象与工具函数（`req` 网络请求、`local` 本地存储、`console` 等），
///    使现有 JS 源脚本（TVBox 系 `js` 源）零修改运行。
/// 3. 宿主桥：`req(url, options)` 同步/异步语义需与安卓对齐——QuickJS 侧用
///    Promise + 宿主侧 URLSession 回调 resolve；`local.get/set` 落到
///    App 沙盒文件（按源隔离目录）。
/// 4. 源脚本的 `home/category/search/detail/play` 导出函数结果（JSON 字符串）
///    解析为本层模型；`config.ext` 作为脚本入参（ext 可能是 URL 或 JSON 字符串）。
final class QuickJSEngine: SourceEngine {
    let kind: SourceKind = .quickJS
    private let path = "QuickJS XCFramework + 复用安卓 js-host 宿主脚本 + req/local 宿主桥（Phase 2）"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
}

// MARK: - Node drpy（Phase 2）

/// Node.js + drpy 源引擎（占位）。
///
/// 集成路径：
/// 1. 引入 nodejs-mobile iOS 框架（Node 18.20.4，`NodeMobile.xcframework`，
///    官方 release 提供；注意其体积与 App 启动时单实例限制——一个进程只能起一个 Node）。
/// 2. 打包 drpy host：安卓版同款 drpy 运行时脚本（`drpy2` 宿主 + 规则引擎）放入
///    App bundle，启动时拷贝到沙盒可写目录，Node 以该目录为工作目录运行 host 入口。
/// 3. Swift ↔ Node 通信走本地回环 HTTP 或 stdin/stdout JSON-RPC：
///    Swift 发 `{method, config, args}`，host 调用 drpy 规则的
///    `home/category/search/detail/play` 后回 JSON，Swift 侧解析为模型。
/// 4. `config.api` 为 drpy 规则文件地址（本地路径或远程 URL），`config.ext` 为规则参数。
final class NodeDrpyEngine: SourceEngine {
    let kind: SourceKind = .nodeDrpy
    private let path = "nodejs-mobile iOS 框架 18.20.4 + drpy host + 本地 JSON-RPC 桥（Phase 2）"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
}

// MARK: - Python（Phase 3）

/// Python 源引擎（占位）。
///
/// 集成路径：
/// 1. 引入 BeeWare CPython XCFramework（python.org / BeeWare 提供的 iOS 版 CPython，
///    含标准库；版本与安卓 Chaquopy 所用 Python 尽量对齐以兼容源脚本语法）。
/// 2. 预装源脚本常用第三方包：`requests`（及其依赖 urllib3/certifi 等纯 Python 包
///    直接随 bundle 打包），其余包按源脚本实际 import 情况补齐。
/// 3. 宿主桥：Swift 侧通过 Python C API 初始化解释器（全局单实例 + GIL 串行执行），
///    加载源脚本后调用其 `Spider` 类的 home/category/search/detail/play 方法，
///    返回 dict 转 JSON 后解析为模型；日志/存储等宿主能力以注入模块形式提供。
/// 4. `config.api` 为 Python 源脚本地址（本地路径或远程 URL，远程需先下载到沙盒）。
final class PythonEngine: SourceEngine {
    let kind: SourceKind = .python
    private let path = "BeeWare CPython XCFramework + requests 等预装包 + Spider 类宿主桥（Phase 3）"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
}

// MARK: - CSP jar（Phase 3，最高风险）

/// CSP jar 源引擎（占位）——安卓 TVBox 系 jar 插件（DEX 字节码）。
///
/// 集成路径（全项目最高风险项，需先做原型验证再承诺）：
/// 1. dex2jar：把 jar 内 `classes.dex` 转成 JVM class 文件（dex2jar 本身是 Java 程序，
///    随 App 打包、在设备上对用户导入的 jar 现场转译；或预转译后分发）。
/// 2. OpenJDK Zero：以 Zero 解释器模式（无 JIT，满足 iOS 禁止动态代码生成）在
///    iOS 上跑 JVM，加载转译后的 class，调用 CSP 的 `Spider` 接口
///    （home/category/search/detail/play 与安卓签名对齐）。
/// 3. Android shim：为 CSP 插件依赖的 Android API（Context、SharedPreferences、
///    OkHttp 替代、Base64、日志等）提供 iOS 侧垫片实现，覆盖面决定兼容率。
/// 4. 原生 .so：部分 jar 内嵌 ARM .so 做加解密/签名，iOS 无法直接加载安卓 ELF，
///    计划用 Unicorn Engine 的 TCI（Tiny Code Interpreter）模式模拟执行 .so 代码，
///    宿主侧转发其系统调用/内存访问——性能与兼容性均需用用户实际源做原型验证。
/// 5. `config.jar` 为 jar 地址，`config.api` 为 jar 内 Spider 类名，`config.ext` 为参数。
final class CspJarEngine: SourceEngine {
    let kind: SourceKind = .cspJar
    private let path = "dex2jar 转译 + OpenJDK Zero JVM + Android shim，.so 走 Unicorn TCI 模拟（Phase 3，最高风险）"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
}

// MARK: - WebView（Phase 2）

/// WebView 嗅探源引擎（占位）。
///
/// 集成路径：
/// 1. WKWebView（系统框架，零依赖）加载源站页面，注入 JS 桥 `__mmBridge`：
///    `window.webkit.messageHandlers.__mmBridge.postMessage(...)` 回传结果。
/// 2. 页面内脚本负责 DOM 解析（分类/列表/详情）与播放地址嗅探
///    （拦截 video 元素 src、m3u8 请求），结果经 `__mmBridge` 以 JSON 回传 Swift，
///    解析为模型；与安卓版 WebView 引擎的注入脚本尽量复用同一套。
/// 3. WKWebView 必须在主线程创建与操作，引擎内部用 MainActor 串行化请求，
///    每次调用设超时，避免页面卡死拖住整个源。
/// 4. `config.api` 为站点首页地址，`config.ext` 可携带注入脚本或解析规则。
final class WebViewEngine: SourceEngine {
    let kind: SourceKind = .webView
    private let path = "WKWebView + __mmBridge JS 桥 + 页面 DOM 解析/播放地址嗅探（Phase 2）"

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try Placeholder.fail(kind: kind, integrationPath: path)
    }
}
