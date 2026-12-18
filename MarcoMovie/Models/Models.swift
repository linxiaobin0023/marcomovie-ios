import Foundation

// MARK: - 数据模型（引擎层契约，勿随意改字段名/类型）
//
// 全部为 Codable 值类型：引擎层产出、AppStore 以 JSON 持久化、UI 层消费。

/// 内容源类型：决定 EngineRegistry 分发到哪种引擎实现。
enum SourceKind: String, Codable, CaseIterable {
    case httpCms    // 苹果 CMS 等 HTTP JSON 接口
    case quickJS    // QuickJS 脚本源
    case nodeDrpy   // drpy / Node 规则源
    case python     // Python 脚本源
    case cspJar     // CSP JAR（Java Spider，经 dex2jar + 模拟层）
    case webView    // WebView 嗅探源

    var displayName: String {
        switch self {
        case .httpCms: return "HTTP CMS"
        case .quickJS: return "QuickJS"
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

    init(id: UUID = UUID(),
         name: String,
         kind: SourceKind,
         api: String,
         ext: String? = nil,
         jar: String? = nil,
         headers: [String: String] = [:],
         enabled: Bool = true,
         order: Int = 0) {
        self.id = id
        self.name = name
        self.kind = kind
        self.api = api
        self.ext = ext
        self.jar = jar
        self.headers = headers
        self.enabled = enabled
        self.order = order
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

    init(id: String, title: String, urlHint: String) {
        self.id = id
        self.title = title
        self.urlHint = urlHint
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
