import Foundation

// MARK: - 数据模型（引擎层契约，勿随意改字段名/类型）
//
// 全部为 Codable 值类型：引擎层产出、AppStore 以 JSON 持久化、UI 层消费。

/// 内容源类型：决定 EngineRegistry 分发到哪种引擎实现。
enum SourceKind: String, Codable, CaseIterable {
    case httpCms    // 苹果 CMS 等 HTTP JSON 接口
    case quickJS    // JS 脚本源（JavaScriptCore 执行 CatVod JS spider）
    case nodeDrpy   // drpy / Node 规则源
    case python     // Python 脚本源
    case cspJar     // CSP JAR（Java Spider，经 dex2jar + 模拟层）
    case webView    // WebView 嗅探源

    var displayName: String {
        switch self {
        case .httpCms: return "HTTP CMS"
        case .quickJS: return "JS"
        case .nodeDrpy: return "drpy (Node)"
        case .python: return "Python"
        case .cspJar: return "CSP JAR"
        case .webView: return "WebView 嗅探"
        }
    }
}

/// 用户添加的一个内容源配置。App 不内置任何内容源，首次启动为空。
struct SourceConfig: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var kind: SourceKind
    /// 接口地址 / 脚本地址 / 规则地址，语义由 kind 决定。
    var api: String
    /// 扩展参数（JSON 字符串或 URL），语义由 kind 决定。
    var ext: String?
    /// CSP JAR 地址（kind == .cspJar 时使用）。
    var jar: String?
    /// 该源请求时附加的自定义请求头。
    var headers: [String: String]
    var enabled: Bool
    /// 排序权重，越小越靠前。
    var order: Int
    /// 订阅内站点 key（TVBox site.key），订阅刷新时据此保留源 id；手动添加的源为 nil。
    var siteKey: String?
    /// 所属订阅 id；手动添加的源为 nil。
    var subscriptionId: UUID?
    /// TVBox site.type 原始值（0/1/3/4…），手动添加的源为 nil。
    var siteType: Int?
    /// 是否支持搜索（TVBox searchable，缺省 true）。
    var searchable: Bool?
    /// 是否支持快速搜索（TVBox quickSearch）。
    var quickSearch: Bool?
    /// 是否支持筛选（TVBox filterable）。
    var filterable: Bool?
    /// 引擎尚未接入（如 .py / CSP jar 源）：条目保留、UI 标注，调用时明确报错。
    var enginePending: Bool?

    init(id: UUID = UUID(),
         name: String,
         kind: SourceKind,
         api: String,
         ext: String? = nil,
         jar: String? = nil,
         headers: [String: String] = [:],
         enabled: Bool = true,
         order: Int = 0,
         siteKey: String? = nil,
         subscriptionId: UUID? = nil,
         siteType: Int? = nil,
         searchable: Bool? = nil,
         quickSearch: Bool? = nil,
         filterable: Bool? = nil,
         enginePending: Bool? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.api = api
        self.ext = ext
        self.jar = jar
        self.headers = headers
        self.enabled = enabled
        self.order = order
        self.siteKey = siteKey
        self.subscriptionId = subscriptionId
        self.siteType = siteType
        self.searchable = searchable
        self.quickSearch = quickSearch
        self.filterable = filterable
        self.enginePending = enginePending
    }

    /// 引擎是否已接入（enginePending 为 true 时 UI 标注「引擎待接入」）。
    var isEngineReady: Bool { enginePending != true }
}

/// 一条订阅配置（TVBox/CatVod 风格 JSON 配置地址）。
struct SubscriptionRecord: Identifiable, Codable, Equatable {
    var id: UUID
    /// 订阅地址（用户粘贴的 URL）。
    var url: String
    /// 展示名：配置内无名字时用 host。
    var name: String
    /// 配置顶层 spider jar 地址（CSP 源共用），可空。
    var spiderJar: String?
    var siteCount: Int
    var updatedAt: Date
    var createdAt: Date

    init(id: UUID = UUID(),
         url: String,
         name: String,
         spiderJar: String? = nil,
         siteCount: Int = 0,
         updatedAt: Date = Date(),
         createdAt: Date = Date()) {
        self.id = id
        self.url = url
        self.name = name
        self.spiderJar = spiderJar
        self.siteCount = siteCount
        self.updatedAt = updatedAt
        self.createdAt = createdAt
    }
}

/// 源内分类（如电影 / 电视剧 / 动漫）。
struct MediaCategory: Identifiable, Codable, Equatable {
    var id: String
    var name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// 列表中的一个条目（影片 / 剧集等）。
struct MediaItem: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var posterURL: String?
    /// 备注，如「更新至12集」「HD」。
    var remarks: String?
    var year: String?
    var area: String?
    var typeName: String?
    var description: String?

    init(id: String,
         title: String,
         posterURL: String? = nil,
         remarks: String? = nil,
         year: String? = nil,
         area: String? = nil,
         typeName: String? = nil,
         description: String? = nil) {
        self.id = id
        self.title = title
        self.posterURL = posterURL
        self.remarks = remarks
        self.year = year
        self.area = area
        self.typeName = typeName
        self.description = description
    }
}

/// 一集。urlHint 是传给引擎 play() 的线索（可能是直链，也可能是待解析的页面地址）。
struct PlayEpisode: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var urlHint: String
    /// 所属线路名，JS/CSP 引擎 play(flag, id, flags) 的 flag 入参。
    var flag: String?

    init(id: String, title: String, urlHint: String, flag: String? = nil) {
        self.id = id
        self.title = title
        self.urlHint = urlHint
        self.flag = flag
    }
}

/// 一条播放线路（如「线路一」），内含剧集列表。
struct PlayLine: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var episodes: [PlayEpisode]

    init(id: String, name: String, episodes: [PlayEpisode]) {
        self.id = id
        self.name = name
        self.episodes = episodes
    }
}

/// 条目详情：条目信息 + 全部播放线路。
struct MediaDetail: Codable, Equatable {
    var item: MediaItem
    var lines: [PlayLine]

    init(item: MediaItem, lines: [PlayLine]) {
        self.item = item
        self.lines = lines
    }
}

/// 引擎解析出的可播放结果。headers 为播放请求需携带的请求头（如 Referer）。
struct PlayResult: Codable, Equatable {
    var url: String
    var headers: [String: String]
    /// 格式提示，如 "m3u8" / "mp4"，可为空由播放器嗅探。
    var format: String?

    init(url: String, headers: [String: String] = [:], format: String? = nil) {
        self.url = url
        self.headers = headers
        self.format = format
    }
}

/// 收藏记录。sourceName 冗余保存，源被删除后仍可展示。
struct FavoriteRecord: Identifiable, Codable {
    var id: UUID
    var sourceId: UUID
    var sourceName: String
    var item: MediaItem
    var createdAt: Date

    init(id: UUID = UUID(),
         sourceId: UUID,
         sourceName: String,
         item: MediaItem,
         createdAt: Date = Date()) {
        self.id = id
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.item = item
        self.createdAt = createdAt
    }
}

/// 观看历史记录（含进度）。
struct HistoryRecord: Identifiable, Codable {
    var id: UUID
    var sourceId: UUID
    var sourceName: String
    var item: MediaItem
    var episodeTitle: String
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date

    init(id: UUID = UUID(),
         sourceId: UUID,
         sourceName: String,
         item: MediaItem,
         episodeTitle: String,
         positionSeconds: Double = 0,
         durationSeconds: Double = 0,
         updatedAt: Date = Date()) {
        self.id = id
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.item = item
        self.episodeTitle = episodeTitle
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.updatedAt = updatedAt
    }
}

/// 下载记录。state 为字符串（如 "pending" / "downloading" / "paused" / "completed" / "failed"），
/// 由下载层定义具体取值，模型层不枚举以免跨层耦合。
struct DownloadRecord: Identifiable, Codable {
    var id: UUID
    var title: String
    var url: String
    var state: String
    /// 0...1
    var progress: Double
    var createdAt: Date

    init(id: UUID = UUID(),
         title: String,
         url: String,
         state: String = "pending",
         progress: Double = 0,
         createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.url = url
        self.state = state
        self.progress = progress
        self.createdAt = createdAt
    }
}

/// App 设置。解码时缺失字段回落默认值，便于后续版本加字段不丢旧数据。
struct AppSettings: Codable, Equatable {
    /// 静音音频后台保活开关。
    var keepAliveEnabled: Bool = false
    /// App 更新检查 feed 地址（空 = 不检查）。
    var updateFeedURL: String = ""
    /// 优先使用 MPV 播放器（否则系统 AVPlayer）。
    var preferMPVPlayer: Bool = true

    init(keepAliveEnabled: Bool = false,
         updateFeedURL: String = "",
         preferMPVPlayer: Bool = true) {
        self.keepAliveEnabled = keepAliveEnabled
        self.updateFeedURL = updateFeedURL
        self.preferMPVPlayer = preferMPVPlayer
    }

    private enum CodingKeys: String, CodingKey {
        case keepAliveEnabled, updateFeedURL, preferMPVPlayer
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keepAliveEnabled = try container.decodeIfPresent(Bool.self, forKey: .keepAliveEnabled) ?? false
        updateFeedURL = try container.decodeIfPresent(String.self, forKey: .updateFeedURL) ?? ""
        preferMPVPlayer = try container.decodeIfPresent(Bool.self, forKey: .preferMPVPlayer) ?? true
    }
}
