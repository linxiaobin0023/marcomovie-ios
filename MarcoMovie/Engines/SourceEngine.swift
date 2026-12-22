import Foundation

/// 源引擎抽象层。
///
/// MarcoMovie 安卓版共六种源引擎，iOS 版一一对应：
/// - `httpCms`  : HTTP T4 / MacCMS JSON 接口（`HttpCmsEngine`，已可运行）
/// - `quickJS`  : JavaScriptCore 执行 CatVod JS spider（`JSEngine`，Phase 2a 已可运行）
/// - `nodeDrpy` : Node.js + drpy 源（占位）
/// - `python`   : Python 源（占位）
/// - `cspJar`   : CSP jar（安卓 DEX 插件，最高难度，占位）
/// - `webView`  : WebView 嗅探源（`WebViewEngine`，WKWebView + __mmBridge）
///
/// 所有引擎对上层（Features）暴露同一组异步接口，入参统一为 `SourceConfig`，
/// 引擎实例本身无状态（或只缓存运行时），同一实例可服务多个同类源配置。
/// 通过 `EngineRegistry.shared.engine(for:)` 获取实例，不要直接构造。
protocol SourceEngine {
    /// 本引擎对应的源类型。
    var kind: SourceKind { get }

    /// 首页：分类列表 + 首页条目。
    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem])

    /// 分类分页列表。`page` 从 1 开始；返回空数组表示已到最后一页。
    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem]

    /// 关键词搜索。`page` 从 1 开始；无结果返回空数组。
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem]

    /// 条目详情（含播放线路与分集）。
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail

    /// 解析单集的最终播放地址（直链 + 所需请求头）。
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult
}

/// 引擎层统一错误。所有 `SourceEngine` 实现只抛 `EngineError`，
/// 上层可直接把 `errorDescription` 展示给用户。
enum EngineError: Error, LocalizedError {
    /// 源配置不合法（如 api 为空、不是合法 URL、播放地址不是 http 直链）。
    case invalidConfig(String)
    /// 网络请求失败（超时、HTTP 错误、连接失败等），附带底层错误描述。
    case network(String)
    /// 响应内容无法解析（非 JSON、结构不符合预期等）。
    case parse(String)
    /// 该引擎尚未集成。`integrationPath` 写明计划的集成路径，便于 UI 提示与排期。
    case notImplemented(kind: SourceKind, integrationPath: String)
    /// 请求成功但结果为空（如详情接口没有返回该条目）。
    case emptyResult(String)
    /// 播放缺网盘登录凭据：spider 返回空 url 且 msg 明确含登录/Cookie
    /// 语义。provider 可能为 nil（msg 没写明哪家，由 UI 层结合
    /// 线路名/urlHint 推断）；message 为源站原始文案。
    case cloudLoginRequired(provider: CloudProviderKind?, message: String)
    /// CSP 站连续两次进程异常消失后临时隔离（30 分钟自动恢复）。
    /// UI 应给「解除隔离并重试」，不要只剩「好」把用户堵死。
    case cspQuarantined(api: String, name: String)

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let message):
            return "源配置不合法：\(message)"
        case .network(let message):
            return "网络请求失败：\(message)"
        case .parse(let message):
            return "数据解析失败：\(message)"
        case .notImplemented(let kind, let integrationPath):
            return "该源类型（\(kind.displayName)）尚未集成。集成路径：\(integrationPath)"
        case .emptyResult(let message):
            return "结果为空：\(message)"
        case .cloudLoginRequired(_, let message):
            return message.isEmpty ? "需要登录网盘后播放" : message
        case .cspQuarantined(_, let name):
            return "「\(name)」上次运行异常，已临时隔离（30 分钟内自动恢复），"
                + "可解除隔离立即重试"
        }
    }
}
