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

    /// 本引擎能否把筛选条件传给源站（spider extend / CMS 查询参数）。
    /// false 时首页筛选只做本地过滤并在面板明示，不冒充源站筛选。
    var supportsRemoteFilter: Bool { get }

    /// 带筛选条件的分类列表：`extend` 为源站筛选键值
    /// （CatVod spider category 的 extend 字典 / CMS 查询参数）。
    /// 不支持远程筛选的引擎走默认实现（忽略 extend 只拉列表，
    /// 调用方靠 supportsRemoteFilter 决定是否明示本地通道）。
    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem]

    /// 源站在 home/category 响应里给出的筛选定义（按分类 id）。
    /// 无定义返回空字典，首页回退本地维度（安卓 VideoFilters
    /// 双通道：有远程定义走接口，否则按已加载资料本地筛）。
    func filterDefinitions(config: SourceConfig) async
        -> [String: [SourceFilterDefinition]]

    /// 关键词搜索。`page` 从 1 开始；无结果返回空数组。
    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem]

    /// 条目详情（含播放线路与分集）。
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail

    /// 解析单集的最终播放地址（直链 + 所需请求头）。
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult
}

extension SourceEngine {
    var supportsRemoteFilter: Bool { false }

    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem] {
        try await category(config: config, categoryId: categoryId, page: page)
    }

    func filterDefinitions(config: SourceConfig) async
        -> [String: [SourceFilterDefinition]] {
        SourceFilterDefinitionStore.shared.definitions(for: config)
    }
}

/// 源站筛选选项：展示名与传参值可不同（如「中国大陆」传「大陆」）。
struct SourceFilterChoice: Codable, Equatable, Hashable {
    let label: String
    let value: String
}

/// 源站筛选维度定义（对齐安卓 VideoFilters$Definition）：
/// key 为传参键，dimension 为归一维度
/// （class/area/year/sort/lang/letter/state/tag 或原 key），
/// remote=true 表示选项来自源站 filters 而非本地提取。
struct SourceFilterDefinition: Codable, Equatable {
    let key: String
    let label: String
    let dimension: String
    let choices: [SourceFilterChoice]
    let remote: Bool
}

/// 筛选定义缓存：引擎在 home/category 解析到 filters 时写入，
/// 首页按当前源读取。键带配置指纹，改配后旧定义自然失效。
final class SourceFilterDefinitionStore {
    static let shared = SourceFilterDefinitionStore()
    private let lock = NSLock()
    private var bySource: [String: [String: [SourceFilterDefinition]]] = [:]

    private func key(for config: SourceConfig) -> String {
        "\(config.id.uuidString)#\(config.configFingerprint)"
    }

    func record(_ definitions: [String: [SourceFilterDefinition]],
                for config: SourceConfig) {
        guard !definitions.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var merged = bySource[key(for: config)] ?? [:]
        for (categoryId, defs) in definitions where !defs.isEmpty {
            merged[categoryId] = defs
        }
        bySource[key(for: config)] = merged
    }

    func definitions(for config: SourceConfig)
        -> [String: [SourceFilterDefinition]] {
        lock.lock()
        defer { lock.unlock() }
        return bySource[key(for: config)] ?? [:]
    }
}

/// 解析 CatVod/T4 响应里的 filters（安卓 VideoFilters.definitions
/// 同口径）：`filters: {tid: [{key,name,value:[{n,v}]}]}`，
/// 容忍 filter 单数、数组形态、values/options/list、
/// 选项 {name,value}/{title,id}/纯字符串；「全部/不限/0/all」
/// 是占位选项不进列表（界面自带「全部」）。
enum SourceFilterParser {
    static func parse(data: Data) -> [String: [SourceFilterDefinition]] {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else { return [:] }
        return parse(root: root)
    }

    static func parse(json: String) -> [String: [SourceFilterDefinition]] {
        parse(data: Data(json.utf8))
    }

    static func parse(root: [String: Any])
        -> [String: [SourceFilterDefinition]] {
        let raw = root["filters"] ?? root["filter"]
        var result: [String: [SourceFilterDefinition]] = [:]
        if let dict = raw as? [String: Any] {
            for (categoryId, value) in dict {
                let defs = definitions(from: value)
                if !defs.isEmpty { result[categoryId] = defs }
            }
        } else if let array = raw as? [Any] {
            // 无分类键的数组形态：挂到 "*" 通配，任意分类可用。
            let defs = definitions(from: array)
            if !defs.isEmpty { result["*"] = defs }
        }
        return result
    }

    private static func definitions(from value: Any)
        -> [SourceFilterDefinition] {
        guard let groups = value as? [Any] else { return [] }
        var seenDimensions = Set<String>()
        var result: [SourceFilterDefinition] = []
        for element in groups.prefix(12) {
            guard let group = element as? [String: Any] else { continue }
            let key = string(group["key"]) ?? ""
            let name = string(group["name"]) ?? string(group["title"]) ?? ""
            guard !key.isEmpty else { continue }
            let dim = dimension(key: key, name: name)
            // 同维度只留首组（安卓 seenDimensions 去重口径）。
            guard seenDimensions.insert(dim).inserted else { continue }
            let rawChoices = (group["value"] as? [Any])
                ?? (group["values"] as? [Any])
                ?? (group["options"] as? [Any])
                ?? (group["list"] as? [Any]) ?? []
            var seenValues = Set<String>()
            var choices: [SourceFilterChoice] = []
            for rawChoice in rawChoices.prefix(80) {
                let label: String
                let choiceValue: String
                if let dict = rawChoice as? [String: Any] {
                    label = string(dict["n"]) ?? string(dict["name"])
                        ?? string(dict["title"]) ?? ""
                    choiceValue = string(dict["v"]) ?? string(dict["value"])
                        ?? string(dict["id"]) ?? label
                } else if let text = rawChoice as? String {
                    label = text
                    choiceValue = text
                } else {
                    continue
                }
                let trimmedLabel = label.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                let trimmedValue = choiceValue.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                guard !trimmedLabel.isEmpty, !trimmedValue.isEmpty,
                      trimmedLabel != "全部", trimmedLabel != "不限",
                      trimmedValue != "0",
                      trimmedValue.lowercased() != "all",
                      seenValues.insert(trimmedValue).inserted
                else { continue }
                choices.append(SourceFilterChoice(label: trimmedLabel,
                                                  value: trimmedValue))
            }
            guard choices.count > 1 else { continue }
            result.append(SourceFilterDefinition(
                key: key,
                label: friendlyLabel(dimension: dim, name: name, key: key),
                dimension: dim,
                choices: choices,
                remote: true))
        }
        return result
    }

    /// 维度归一（安卓 dimension()）：key/name 任一命中即归类，
    /// 认不出保留原 key（仍可远程传参，面板按原名展示）。
    static func dimension(key: String, name: String) -> String {
        let k = key.lowercased()
        if ["year", "yr", "11"].contains(k)
            || name.contains("年") { return "year" }
        if ["region", "country", "area"].contains(k)
            || ["地区", "国家", "产地", "区域"].contains(where: name.contains) {
            return "area"
        }
        if ["class", "genre", "type", "cateid", "plot", "style"].contains(k)
            || ["类型", "题材", "剧情", "分类", "风格"]
                .contains(where: name.contains) {
            return "class"
        }
        if ["by", "sort", "order"].contains(k) || name.contains("排序") {
            return "sort"
        }
        if ["lang", "language"].contains(k) || name.contains("语言") {
            return "lang"
        }
        if ["letter", "alpha"].contains(k) || name.contains("字母") {
            return "letter"
        }
        if ["state", "status"].contains(k) || name.contains("状态") {
            return "state"
        }
        if ["tag", "tags"].contains(k) || name.contains("标签") {
            return "tag"
        }
        return key
    }

    private static func friendlyLabel(dimension: String, name: String,
                                      key: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch dimension {
        case "class": return "类型"
        case "area": return "国家 / 地区"
        case "year": return "年份"
        case "sort": return "排序"
        case "lang": return "语言"
        case "letter": return "字母"
        case "state": return "状态"
        case "tag": return "标签"
        default: return key
        }
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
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
