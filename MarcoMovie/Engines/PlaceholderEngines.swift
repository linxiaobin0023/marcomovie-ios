import Foundation

// MARK: - 占位引擎总览
//
// drpy（Drpy/DrpyEngine.swift）、Python（Python/PythonSpiderEngine.swift，
// MM_PYTHON_ENGINE 条件）、CSP 骨架（CSP/CspEngine.swift，JVM 未接入时明确报错）
// 已接线；本文件只剩 WebView 占位与 Python 的 CI 降级占位。占位实现所有方法直接抛
// `EngineError.notImplemented`，并在错误里带上各自的集成路径，
// UI 层可据此提示「该源类型尚未集成」而不是崩溃或空白。
//
// 阶段归属：WebView 嗅探引擎待接入（Phase 2b）；CSP 真 JVM 为 Phase 3。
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

// MARK: - Python（仅 CI 降级：未链接 Python XCFramework 时）
#if !MM_PYTHON_ENGINE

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

#endif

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
