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
    case hgPlugin   // 源插件（沙箱 JS，用户自行导入包）；rawValue 参与持久化，勿改名

    var displayName: String {
        switch self {
        case .httpCms: return "HTTP CMS"
        case .quickJS: return "JS"
        case .nodeDrpy: return "drpy (Node)"
        case .python: return "Python"
        case .cspJar: return "CSP JAR"
        case .webView: return "WebView 嗅探"
        case .hgPlugin: return "插件源"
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
    /// 订阅 spider/jar 附带的 `;md5;<hash>` 校验值（命中本地缓存时可跳过整包重新下载）。
    var jarMD5: String?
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
         jarMD5: String? = nil,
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
        self.jarMD5 = jarMD5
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

/// 订阅配置中的解析器条目（TVBox / CatVod parses 契约）。
/// - type == 1：JSON 接口解析（GET url + 目标页 -> {"url":"...","header":{...}}）
/// - type == 0：Web 网页解析（拼装 url + 目标页后交 WebView 嗅探）
struct ParseConfig: Codable, Equatable {
    var name: String
    var type: Int
    var url: String
    var headers: [String: String]
    var flags: [String]

    init(name: String,
         type: Int,
         url: String,
         headers: [String: String] = [:],
         flags: [String] = []) {
        self.name = name
        self.type = type
        self.url = url
        self.headers = headers
        self.flags = flags
    }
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
    /// 订阅自带的 parses 解析器列表（旧版 store.json 缺省为空数组）。
    var parses: [ParseConfig]
    var updatedAt: Date
    var createdAt: Date

    init(id: UUID = UUID(),
         url: String,
         name: String,
         spiderJar: String? = nil,
         siteCount: Int = 0,
         parses: [ParseConfig] = [],
         updatedAt: Date = Date(),
         createdAt: Date = Date()) {
        self.id = id
        self.url = url
        self.name = name
        self.spiderJar = spiderJar
        self.siteCount = siteCount
        self.parses = parses
        self.updatedAt = updatedAt
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, name, spiderJar, siteCount, parses, updatedAt, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        url = try c.decode(String.self, forKey: .url)
        name = try c.decode(String.self, forKey: .name)
        spiderJar = try c.decodeIfPresent(String.self, forKey: .spiderJar)
        siteCount = try c.decodeIfPresent(Int.self, forKey: .siteCount) ?? 0
        parses = try c.decodeIfPresent([ParseConfig].self, forKey: .parses) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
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
/// 海报列表去重（纯逻辑）：源站 vod_id 常重复/为空，ForEach
/// 以 id 为身份时重复 id 会让 SwiftUI 复用错行——海报是 A
/// 点进去变 B（2026-12-27 真机）。同 id+同标题视为同一条
/// 只留首个；同 id 不同标题保留但渲染层须用复合身份。
enum MediaItemDedup {
    static func unique(_ items: [MediaItem]) -> [MediaItem] {
        var seen = Set<String>()
        return items.filter { item in
            let key = item.id + "\u{1}" + item.title
            if seen.contains(key) { return false }
            seen.insert(key)
            return true
        }
    }

    /// 渲染身份：id+标题+出现序号，重复 id 不再撞车。
    static func renderKeys(_ items: [MediaItem]) -> [String] {
        var counts: [String: Int] = [:]
        return items.map { item in
            let base = item.id + "\u{1}" + item.title
            let n = counts[base, default: 0]
            counts[base] = n + 1
            return base + "\u{1}\(n)"
        }
    }
}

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
    /// 数据源真实返回的评分（0–10，如插件源 score、CMS
    /// vod_score）；无数据为 nil，界面不显示、不伪造。
    var rating: Double?

    init(id: String,
         title: String,
         posterURL: String? = nil,
         remarks: String? = nil,
         year: String? = nil,
         area: String? = nil,
         typeName: String? = nil,
         description: String? = nil,
         rating: Double? = nil) {
        self.id = id
        self.title = title
        self.posterURL = posterURL
        self.remarks = remarks
        self.year = year
        self.area = area
        self.typeName = typeName
        self.description = description
        self.rating = Self.validRating(rating)
    }

    /// 评分有效性：有限且 0<rating≤10 才算真实评分，
    /// 0/负数/超界/NaN 一律当无数据。
    static func validRating(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0, value <= 10
        else { return nil }
        return value
    }

    /// 文本评分解析（CMS vod_score 等可能是字符串）。
    static func parseRating(_ text: String?) -> Double? {
        guard let text else { return nil }
        return validRating(Double(text.trimmingCharacters(
            in: .whitespacesAndNewlines)))
    }

    /// 展示用简介：网盘 spider 会把内部定位串塞进 vod_content
    /// （形如 provider######哈希######文件名######0），明文
    /// 露出既泄露内部标识又无可读性（Blind Press 2027-01-01）。
    /// 含连续 ### 分隔的整段视为内部串不展示；正常简介原样。
    /// 存储字段不动（历史/收藏存量同样走此口径上屏）。
    var displayDescription: String? {
        Self.sanitizedDescription(description)
    }

    static func sanitizedDescription(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("###") { return nil }
        return trimmed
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
    /// 插件源作者（插件包 detail.author），其它引擎为 nil。
    var authorId: Int?
    var authorName: String?

    init(item: MediaItem, lines: [PlayLine],
         authorId: Int? = nil, authorName: String? = nil) {
        self.item = item
        self.lines = lines
        self.authorId = authorId
        self.authorName = authorName
    }
}

/// 引擎解析出的可播放结果。headers 为播放请求需携带的请求头（如 Referer）。
struct PlayResult: Codable, Equatable {
    var url: String
    var headers: [String: String]
    /// 格式提示，如 "m3u8" / "mp4"，可为空由播放器嗅探。
    var format: String?
    /// 源随播放返回的弹幕地址（danmaku.mjs 类源 playerContent 的 danmaku 字段），
    /// 播放器自动拉取渲染；无则 nil（走弹弹Play 在线搜索）。
    var danmakuURL: String?
    /// 源随播放返回的同目录外挂字幕地址（TVBox `subt` 字段，
    /// 网盘线 spider 发现同名 srt/ass/vtt 时回填）。此前解析层
    /// 只透传 danmaku、subt 被丢弃，是「网盘中字幕加载不了」
    /// 的源侧断点；播放器自动拉取解析喂 SubtitleOverlay
    /// （双引擎共用渲染）。旧缓存无此字段解码为 nil。
    var subtitleURL: String?
    /// 302 预解析前的原始播放入口 URL（保留 host 与 line 参数供失败记忆按线路隔离）。
    var sourceURL: String?

    init(url: String, headers: [String: String] = [:], format: String? = nil,
         danmakuURL: String? = nil, subtitleURL: String? = nil,
         sourceURL: String? = nil) {
        self.url = url
        self.headers = headers
        self.format = format
        self.danmakuURL = danmakuURL
        self.subtitleURL = subtitleURL
        self.sourceURL = sourceURL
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

/// 观看历史的播放模式（写入时打标）：主页是剧集模式，
/// 历史展示按模式过滤，不靠源类型/条目信号猜。旧记录无此
/// 字段解码为 nil（存量启发式识别见 ShortDramaIsolationPolicy）。
enum HistoryPlaybackMode: String, Codable {
    case series     // 影视详情播放
    case shortDrama // 短剧 Tab / 短剧形态播放
}

/// 观看历史记录（含进度）。
struct HistoryRecord: Identifiable, Codable {
    var id: UUID
    var sourceId: UUID
    var sourceName: String
    var item: MediaItem
    var episodeTitle: String
    /// 上次播放集的解析入参（id/urlHint/flag/线路名）：进详情凭此
    /// 立即并行解析播放，不等详情接口回来找集（串行等待主因）。
    /// 旧记录无此字段，解码为 nil，走详情回来再播的旧路径。
    var episodeId: String?
    var episodeURLHint: String?
    var episodeFlag: String?
    var lineName: String?
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date
    /// 播放模式打标（2026-12-23 主页历史漏短剧根因修复）：
    /// 短剧 Tab 播放写 .shortDrama、影视详情写 .series；
    /// 旧数据无此字段为 nil，向后兼容解码。
    var playbackMode: HistoryPlaybackMode?

    init(id: UUID = UUID(),
         sourceId: UUID,
         sourceName: String,
         item: MediaItem,
         episodeTitle: String,
         episode: PlayEpisode? = nil,
         lineName: String? = nil,
         positionSeconds: Double = 0,
         durationSeconds: Double = 0,
         updatedAt: Date = Date(),
         playbackMode: HistoryPlaybackMode? = nil) {
        self.id = id
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.item = item
        self.episodeTitle = episodeTitle
        self.episodeId = episode?.id
        self.episodeURLHint = episode?.urlHint
        self.episodeFlag = episode?.flag
        self.lineName = lineName
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.updatedAt = updatedAt
        self.playbackMode = playbackMode
    }

    /// 可直接解析的已存集（字段齐全才有）。
    var storedEpisode: PlayEpisode? {
        guard let episodeId, let episodeURLHint else { return nil }
        return PlayEpisode(id: episodeId, title: episodeTitle,
                           urlHint: episodeURLHint, flag: episodeFlag)
    }
}

/// 下载记录。state 为字符串（如 "pending" / "downloading" / "paused" / "completed" / "failed"），
/// 由下载层定义具体取值，模型层不枚举以免跨层耦合。
struct DownloadRecord: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var url: String
    var state: String
    /// 0...1
    var progress: Double
    var createdAt: Date
    /// 播放请求头（Referer 等），下载时携带。
    var headers: [String: String]?
    /// 已下载字节 / 总字节（-1 = 未知）。
    var downloadedBytes: Int64?
    var totalBytes: Int64?
    /// 完成后的本地文件名（Documents/Downloads/ 下）。
    var fileName: String?
    /// 失败原因（state == "failed" 时展示）。
    var errorMessage: String?
    /// 下载类型："http"（缺省）/ "hls"（m3u8 分片）；"torrent" 为已砍 BT 的存量旧记录，仅兼容解码。
    var kind: String?
    /// 旧 BT infohash（存量记录兼容字段，不再写入）。
    var infoHash: String?
    /// 旧 BT 主视频文件 index（存量记录兼容字段，不再写入）。
    var fileIndex: Int?

    var isTorrent: Bool { kind == "torrent" }
    /// m3u8 分片下载（kind == "hls"，fileName 为 <目录>/index.m3u8）。
    var isHLS: Bool { kind == "hls" }
    /// 非致命提示（如 HLS 未包含独立音轨/已选码率），下载行次级展示。
    var notice: String?

    init(id: UUID = UUID(),
         title: String,
         url: String,
         state: String = "pending",
         progress: Double = 0,
         createdAt: Date = Date(),
         headers: [String: String]? = nil,
         downloadedBytes: Int64? = nil,
         totalBytes: Int64? = nil,
         fileName: String? = nil,
         errorMessage: String? = nil,
         kind: String? = nil,
         infoHash: String? = nil,
         fileIndex: Int? = nil,
         notice: String? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.state = state
        self.progress = progress
        self.createdAt = createdAt
        self.headers = headers
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.fileName = fileName
        self.errorMessage = errorMessage
        self.kind = kind
        self.infoHash = infoHash
        self.fileIndex = fileIndex
        self.notice = notice
    }
}

/// App 设置。解码时缺失字段回落默认值，便于后续版本加字段不丢旧数据。
/// 敏感字段采用延迟解密（`enc:v1:` 原样暂存，首次读取再解密并进进程内缓存），
/// 彻底移除冷启动主线程 Keychain XPC 阻塞且保持对外属性与 Codable/Equatable 100% 兼容。
struct AppSettings: Codable, Equatable {
    /// 静音音频后台保活开关。
    var keepAliveEnabled: Bool = false
    /// App 更新检查 feed 地址（空 = 不检查）。
    var updateFeedURL: String = ""
    /// 优先使用 MPV 播放器（关闭则 MP4/HLS 优先系统 AVPlayer 硬解秒播，不兼容格式自动切 MPV）。
    var preferMPVPlayer: Bool = false
    /// mpv 启用 VideoToolbox 硬件解码（默认开启；个别片源绿屏/花屏时可关闭回退软解）。
    var mpvHardwareDecode: Bool = true
    /// 首帧加速：双线竞速/双线预缓冲/连接预热（默认开）。
    var firstFrameRaceEnabled: Bool = true
    /// 蜂窝/低数据模式也允许首帧竞速与预拉（默认关，省流量）。
    var firstFrameRaceOnCellular: Bool = false
    /// HLS (M3U8) 本地 3–4 路并发分片预拉（默认开启；关闭即无损回退直连，AirPlay 投屏异常时可关）。
    var hlsPrefetchEnabled: Bool = true
    /// 网盘多连接加速（默认开，用户明确要求）：夸克/UC 等大文件多连接
    /// Range 并行拉取突破单连接限速；关闭即 0 介入走旧路径。
    /// 蜂窝/低数据模式自动降档连接数，不全速耗流量。
    var cloudAccelEnabled: Bool = true
    /// WebDAV 同步（坚果云等）：地址/账号/应用密码，空 = 未配置。
    var webdavURL: String = ""
    var webdavUsername: String = ""
    /// 内部原始值（可能为 enc:v1: 密文或明文）；对外属性按需解密。
    private var _webdavPassword: String = ""
    private var _tmdbAPIKey: String = ""
    /// 首次启动引导是否已完成（开始使用/导入成功后置 true）。
    var hasCompletedOnboarding: Bool = false
    /// 弹弹Play 在线弹幕（BYOK；AppSecret 落盘加密）。空 = 未启用。
    var dandanplayAppId: String = ""
    private var _dandanplayAppSecret: String = ""
    private var _assrtToken: String = ""
    private var _openSubtitlesApiKey: String = ""
    var openSubtitlesUsername: String = ""
    private var _openSubtitlesPassword: String = ""
    /// AI 助手 BYOK（OpenAI 兼容接口）：地址/模型明文，Key 落盘加密。
    /// Key 或模型为空 = 未启用，AI 入口隐藏且零请求。
    var aiBaseURL: String = "https://api.openai.com/v1"
    private var _aiAPIKey: String = ""
    var aiModel: String = ""
    /// 外观模式：system 跟随系统 / light 浅色 / dark 深色。
    var appearanceMode: String = "system"

    /// 对外读写均为明文；未读取时不触发 Keychain 解密，回写未变更密文零加密开销。
    var webdavPassword: String {
        get { SecretVault.decryptCached(_webdavPassword) }
        set { _webdavPassword = newValue }
    }
    var tmdbAPIKey: String {
        get { SecretVault.decryptCached(_tmdbAPIKey) }
        set { _tmdbAPIKey = newValue }
    }
    var dandanplayAppSecret: String {
        get { SecretVault.decryptCached(_dandanplayAppSecret) }
        set { _dandanplayAppSecret = newValue }
    }
    var assrtToken: String {
        get { SecretVault.decryptCached(_assrtToken) }
        set { _assrtToken = newValue }
    }
    var openSubtitlesApiKey: String {
        get { SecretVault.decryptCached(_openSubtitlesApiKey) }
        set { _openSubtitlesApiKey = newValue }
    }
    var openSubtitlesPassword: String {
        get { SecretVault.decryptCached(_openSubtitlesPassword) }
        set { _openSubtitlesPassword = newValue }
    }
    var aiAPIKey: String {
        get { SecretVault.decryptCached(_aiAPIKey) }
        set { _aiAPIKey = newValue }
    }

    /// 供 HomeView 首帧零 Keychain 判断是否配置了 AI Key。
    var hasConfiguredAIAPIKey: Bool {
        !_aiAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    init(keepAliveEnabled: Bool = false,
         updateFeedURL: String = "",
         preferMPVPlayer: Bool = false,
         mpvHardwareDecode: Bool = true,
         hlsPrefetchEnabled: Bool = true) {
        self.keepAliveEnabled = keepAliveEnabled
        self.updateFeedURL = updateFeedURL
        self.preferMPVPlayer = preferMPVPlayer
        self.mpvHardwareDecode = mpvHardwareDecode
        self.hlsPrefetchEnabled = hlsPrefetchEnabled
    }

    private static func secretEquals(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        return SecretVault.decryptCached(lhs) == SecretVault.decryptCached(rhs)
    }

    static func == (lhs: AppSettings, rhs: AppSettings) -> Bool {
        lhs.keepAliveEnabled == rhs.keepAliveEnabled
            && lhs.updateFeedURL == rhs.updateFeedURL
            && lhs.preferMPVPlayer == rhs.preferMPVPlayer
            && lhs.mpvHardwareDecode == rhs.mpvHardwareDecode
            && lhs.firstFrameRaceEnabled == rhs.firstFrameRaceEnabled
            && lhs.firstFrameRaceOnCellular == rhs.firstFrameRaceOnCellular
            && lhs.hlsPrefetchEnabled == rhs.hlsPrefetchEnabled
            && lhs.cloudAccelEnabled == rhs.cloudAccelEnabled
            && lhs.webdavURL == rhs.webdavURL
            && lhs.webdavUsername == rhs.webdavUsername
            && lhs.hasCompletedOnboarding == rhs.hasCompletedOnboarding
            && lhs.dandanplayAppId == rhs.dandanplayAppId
            && lhs.openSubtitlesUsername == rhs.openSubtitlesUsername
            && lhs.aiBaseURL == rhs.aiBaseURL
            && lhs.aiModel == rhs.aiModel
            && lhs.appearanceMode == rhs.appearanceMode
            && secretEquals(lhs._webdavPassword, rhs._webdavPassword)
            && secretEquals(lhs._tmdbAPIKey, rhs._tmdbAPIKey)
            && secretEquals(lhs._dandanplayAppSecret, rhs._dandanplayAppSecret)
            && secretEquals(lhs._assrtToken, rhs._assrtToken)
            && secretEquals(lhs._openSubtitlesApiKey, rhs._openSubtitlesApiKey)
            && secretEquals(lhs._openSubtitlesPassword, rhs._openSubtitlesPassword)
            && secretEquals(lhs._aiAPIKey, rhs._aiAPIKey)
    }

    private enum CodingKeys: String, CodingKey {
        case keepAliveEnabled, updateFeedURL, preferMPVPlayer, mpvHardwareDecode, firstFrameRaceEnabled, firstFrameRaceOnCellular, webdavURL, webdavUsername, webdavPassword, tmdbAPIKey, hasCompletedOnboarding, dandanplayAppId, dandanplayAppSecret, assrtToken, openSubtitlesApiKey, openSubtitlesUsername, openSubtitlesPassword, aiBaseURL, aiAPIKey, aiModel, appearanceMode, hlsPrefetchEnabled, cloudAccelEnabled
    }

    init(from decoder: Decoder) throws {
        // 存量兼容：旧版 JSON 含已砍的 preferFSPlayer 键，keyed
        // container 自动忽略未知键，解码不崩且 encode 不再回写。
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keepAliveEnabled = try container.decodeIfPresent(Bool.self, forKey: .keepAliveEnabled) ?? false
        updateFeedURL = try container.decodeIfPresent(String.self, forKey: .updateFeedURL) ?? ""
        preferMPVPlayer = try container.decodeIfPresent(Bool.self, forKey: .preferMPVPlayer) ?? false
        mpvHardwareDecode = try container.decodeIfPresent(Bool.self, forKey: .mpvHardwareDecode) ?? true
        firstFrameRaceEnabled = try container.decodeIfPresent(Bool.self, forKey: .firstFrameRaceEnabled) ?? true
        firstFrameRaceOnCellular = try container.decodeIfPresent(Bool.self, forKey: .firstFrameRaceOnCellular) ?? false
        hlsPrefetchEnabled = try container.decodeIfPresent(Bool.self, forKey: .hlsPrefetchEnabled) ?? true
        cloudAccelEnabled = try container.decodeIfPresent(Bool.self, forKey: .cloudAccelEnabled) ?? true
        webdavURL = try container.decodeIfPresent(String.self, forKey: .webdavURL) ?? ""
        webdavUsername = try container.decodeIfPresent(String.self, forKey: .webdavUsername) ?? ""
        // 延迟解密：原样暂存密文（或旧明文），冷启动主线程零 Keychain XPC。
        _webdavPassword = try container.decodeIfPresent(String.self, forKey: .webdavPassword) ?? ""
        _tmdbAPIKey = try container.decodeIfPresent(String.self, forKey: .tmdbAPIKey) ?? ""
        hasCompletedOnboarding = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        dandanplayAppId = try container.decodeIfPresent(String.self, forKey: .dandanplayAppId) ?? ""
        _dandanplayAppSecret = try container.decodeIfPresent(String.self, forKey: .dandanplayAppSecret) ?? ""
        _assrtToken = try container.decodeIfPresent(String.self, forKey: .assrtToken) ?? ""
        _openSubtitlesApiKey = try container.decodeIfPresent(String.self, forKey: .openSubtitlesApiKey) ?? ""
        openSubtitlesUsername = try container.decodeIfPresent(String.self, forKey: .openSubtitlesUsername) ?? ""
        _openSubtitlesPassword = try container.decodeIfPresent(String.self, forKey: .openSubtitlesPassword) ?? ""
        aiBaseURL = try container.decodeIfPresent(String.self, forKey: .aiBaseURL)
            ?? "https://api.openai.com/v1"
        _aiAPIKey = try container.decodeIfPresent(String.self, forKey: .aiAPIKey) ?? ""
        aiModel = try container.decodeIfPresent(String.self, forKey: .aiModel) ?? ""
        appearanceMode = try container.decodeIfPresent(String.self, forKey: .appearanceMode) ?? "system"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keepAliveEnabled, forKey: .keepAliveEnabled)
        try container.encode(updateFeedURL, forKey: .updateFeedURL)
        try container.encode(preferMPVPlayer, forKey: .preferMPVPlayer)
        try container.encode(mpvHardwareDecode, forKey: .mpvHardwareDecode)
        try container.encode(firstFrameRaceEnabled, forKey: .firstFrameRaceEnabled)
        try container.encode(firstFrameRaceOnCellular, forKey: .firstFrameRaceOnCellular)
        try container.encode(hlsPrefetchEnabled, forKey: .hlsPrefetchEnabled)
        try container.encode(cloudAccelEnabled, forKey: .cloudAccelEnabled)
        try container.encode(webdavURL, forKey: .webdavURL)
        try container.encode(webdavUsername, forKey: .webdavUsername)
        try container.encode(SecretVault.encryptCached(_webdavPassword), forKey: .webdavPassword)
        try container.encode(SecretVault.encryptCached(_tmdbAPIKey), forKey: .tmdbAPIKey)
        try container.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
        try container.encode(dandanplayAppId, forKey: .dandanplayAppId)
        try container.encode(SecretVault.encryptCached(_dandanplayAppSecret), forKey: .dandanplayAppSecret)
        try container.encode(SecretVault.encryptCached(_assrtToken), forKey: .assrtToken)
        try container.encode(SecretVault.encryptCached(_openSubtitlesApiKey), forKey: .openSubtitlesApiKey)
        try container.encode(openSubtitlesUsername, forKey: .openSubtitlesUsername)
        try container.encode(SecretVault.encryptCached(_openSubtitlesPassword), forKey: .openSubtitlesPassword)
        try container.encode(aiBaseURL, forKey: .aiBaseURL)
        try container.encode(SecretVault.encryptCached(_aiAPIKey), forKey: .aiAPIKey)
        try container.encode(aiModel, forKey: .aiModel)
        try container.encode(appearanceMode, forKey: .appearanceMode)
    }

    private static let plaintextSecretRegexes: [NSRegularExpression] = {
        ["webdavPassword", "tmdbAPIKey", "dandanplayAppSecret", "assrtToken",
         "openSubtitlesApiKey", "openSubtitlesPassword", "aiAPIKey"].compactMap {
            try? NSRegularExpression(pattern: "\"\($0)\"\\s*:\\s*\"([^\"]+)\"")
        }
    }()

    /// 落盘形态是否含旧明文敏感字段（需迁移重存）。由原始 JSON 文本检测，
    /// 因为内存中已是解密后的明文，无法从 settings 本身判断。
    static func storedJSONHasPlaintextSecrets(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for regex in plaintextSecretRegexes {
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range(at: 1), in: text) {
                    let value = String(text[r])
                    if !value.isEmpty && !SecretVault.isEncrypted(value) {
                        return true
                    }
                }
            }
        }
        return false
    }
}
