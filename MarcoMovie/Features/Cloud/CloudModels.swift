import Foundation

// MARK: - 网盘 / 媒体库模型
//
// 账号凭据（密码 / token / cookie）统一打包成 JSON blob，
// 落盘经 SecretVault AES-256-GCM 加密（与 WebDAV/TMDB 同机制），
// 内存中为明文字典。store.json 里只出现 enc:v1: 密文。

enum CloudProviderKind: String, Codable, CaseIterable, Identifiable {
    case emby, jellyfin, alist, aliyun, baidu, quark, uc, pan115

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        case .alist: return "AList"
        case .aliyun: return "阿里云盘"
        case .baidu: return "百度网盘"
        case .quark: return "夸克网盘"
        case .uc: return "UC 网盘"
        case .pan115: return "115 网盘"
        }
    }

    var systemImage: String {
        switch self {
        case .emby, .jellyfin: return "play.rectangle.on.rectangle"
        case .alist: return "list.bullet.rectangle"
        case .aliyun, .baidu, .quark, .uc, .pan115: return "cloud"
        }
    }

    /// 媒体库（自建服务器）还是网盘（扫码登录）。
    var isMediaServer: Bool {
        switch self {
        case .emby, .jellyfin, .alist: return true
        case .aliyun, .baidu, .quark, .uc, .pan115: return false
        }
    }

    /// 是否支持 App 内文件浏览。UC 已按安卓本体接通 pc-api 浏览/直链
    /// （未真机实测，见 PanQuark115.swift UCPan 注释），五家均支持。
    var supportsBrowse: Bool { true }

    /// 手动凭据粘贴的提示（扫码失败时的兜底入口）。
    var manualCredentialHint: String {
        switch self {
        case .aliyun: return "粘贴 refresh_token"
        case .baidu: return "粘贴 BDUSS（或完整 Cookie）"
        case .quark: return "粘贴 pan.quark.cn 的 Cookie"
        case .uc: return "粘贴 drive.uc.cn 的 Cookie"
        case .pan115: return "粘贴 115 Cookie（UID/CID/SEID）"
        case .emby, .jellyfin, .alist: return ""
        }
    }
}

/// 一个已添加的网盘/媒体库账号。
struct CloudAccount: Identifiable, Codable, Equatable {
    var id: UUID
    var kind: CloudProviderKind
    var name: String
    /// 媒体库服务器地址（网盘为空）。
    var serverURL: String
    var username: String
    /// 延迟解密存储：冷启动解码保留密文 blob 不触发 Keychain XPC，首次访问 secrets 时按需解密。
    private var _secretsStorage: [String: String]?
    private var _encryptedSecretsBlob: String?
    /// 凭据字典：password / token / refreshToken / cookie / userId / driveId …
    /// 对外读写均为明文，落盘整体加密。
    var secrets: [String: String] {
        get {
            if let resolved = _secretsStorage { return resolved }
            guard let stored = _encryptedSecretsBlob, !stored.isEmpty else { return [:] }
            let plain = SecretVault.decryptCached(stored)
            if let data = plain.data(using: .utf8),
               let dict = try? JSONDecoder().decode([String: String].self, from: data) {
                return dict
            }
            return [:]
        }
        set {
            _secretsStorage = newValue
            _encryptedSecretsBlob = nil
        }
    }
    var createdAt: Date

    init(id: UUID = UUID(),
         kind: CloudProviderKind,
         name: String,
         serverURL: String = "",
         username: String = "",
         secrets: [String: String] = [:],
         createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.name = name
        self.serverURL = serverURL
        self.username = username
        self._secretsStorage = secrets
        self._encryptedSecretsBlob = nil
        self.createdAt = createdAt
    }

    static func == (lhs: CloudAccount, rhs: CloudAccount) -> Bool {
        guard lhs.id == rhs.id,
              lhs.kind == rhs.kind,
              lhs.name == rhs.name,
              lhs.serverURL == rhs.serverURL,
              lhs.username == rhs.username,
              lhs.createdAt == rhs.createdAt else { return false }
        if lhs._secretsStorage == nil, rhs._secretsStorage == nil,
           lhs._encryptedSecretsBlob == rhs._encryptedSecretsBlob {
            return true
        }
        return lhs.secrets == rhs.secrets
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, name, serverURL, username, secrets, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(CloudProviderKind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        let stored = try c.decodeIfPresent(String.self, forKey: .secrets) ?? ""
        if stored.isEmpty {
            _secretsStorage = [:]
            _encryptedSecretsBlob = nil
        } else if SecretVault.isEncrypted(stored) {
            _secretsStorage = nil
            _encryptedSecretsBlob = stored
        } else {
            if let data = stored.data(using: .utf8),
               let dict = try? JSONDecoder().decode([String: String].self, from: data) {
                _secretsStorage = dict
            } else {
                _secretsStorage = [:]
            }
            _encryptedSecretsBlob = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(name, forKey: .name)
        try c.encode(serverURL, forKey: .serverURL)
        try c.encode(username, forKey: .username)
        try c.encode(createdAt, forKey: .createdAt)
        if _secretsStorage == nil, let blob = _encryptedSecretsBlob {
            try c.encode(blob, forKey: .secrets)
            return
        }
        let dict = _secretsStorage ?? [:]
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = .sortedKeys
        let json = (try? jsonEncoder.encode(dict))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        try c.encode(dict.isEmpty ? "" : SecretVault.encryptCached(json), forKey: .secrets)
    }
}

/// 浏览条目（文件夹 / 文件 / 媒体条目统一形态）。
struct CloudItem: Identifiable, Equatable, Codable {
    /// 供应商内唯一 id（file_id / fs_id / fid / cid / itemId / path）。
    var id: String
    var name: String
    var isFolder: Bool
    var size: Int64?
    var modifiedAt: Date?
    var thumbnailURL: String?
    /// 播放直链解析所需的附加标识（如 115 pickcode、百度 path、AList path）。
    var playKey: String
    /// 媒体库条目类型（Movie/Series/Episode…），网盘为 nil。
    var mediaType: String?

    init(id: String, name: String, isFolder: Bool, size: Int64? = nil,
         modifiedAt: Date? = nil, thumbnailURL: String? = nil,
         playKey: String? = nil, mediaType: String? = nil) {
        self.id = id
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modifiedAt = modifiedAt
        self.thumbnailURL = thumbnailURL
        self.playKey = playKey ?? id
        self.mediaType = mediaType
    }

    var isVideo: Bool {
        if let mediaType, ["Movie", "Episode", "Video"].contains(mediaType) { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mkv", "avi", "mov", "wmv", "flv", "ts", "m2ts", "webm",
                "rmvb", "rm", "mpg", "mpeg", "m4v", "3gp", "iso"].contains(ext)
    }

    var sizeText: String? {
        guard let size, size > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

enum CloudError: LocalizedError {
    case message(String)
    case http(Int, String)
    case notLoggedIn
    case qrExpired

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .http(let code, let text):
            return text.isEmpty ? "请求失败（HTTP \(code)）" : "\(text)（HTTP \(code)）"
        case .notLoggedIn: return "登录已失效，请重新扫码登录"
        case .qrExpired: return "二维码已过期，请刷新"
        }
    }
}

/// 扫码登录会话：二维码内容 + 轮询状态。
enum QRLoginState: Equatable {
    case waiting          // 等待扫码
    case scanned          // 已扫码，等待确认
    case confirmed        // 已确认（凭据已拿到）
    case expired
    case cancelled

    /// 夸克/UC CAS 状态码映射（与安卓版 NetdiskAuthService 对齐）：
    /// 50004001 等待扫码、50004002 二维码已过期、2000000 已确认
    /// （调用方取 service_ticket 换 Cookie），其余一律等待确认。
    /// 注意 50004002 不是"已扫码"——旧实现误映射为 scanned，
    /// 过期后界面一直显示"已扫码请确认"、永不出现刷新入口。
    static func fromCasStatus(_ status: Int) -> QRLoginState {
        switch status {
        case 50004002: return .expired
        case 2000000: return .confirmed
        default: return .waiting
        }
    }
}

/// 扫码会话 Cookie 罐（安卓版 QrSession.cookies 的对应物）：
/// start/poll/exchange 全程收集 Set-Cookie 并在后续请求回送，
/// 否则服务端下发的会话 Cookie 丢失，确认后换不到登录 Cookie。
/// 同时缓存已拿到的 service ticket：换 Cookie 失败后复用 ticket
/// 重试交换，不再回头轮询已被消费的二维码 token。
final class QRLoginCookieJar {
    private let lock = NSLock()
    private var cookieHeaderValue = ""
    private var ticketValue: String?

    var cookieHeader: String {
        lock.lock(); defer { lock.unlock() }
        return cookieHeaderValue
    }

    var cachedTicket: String? {
        get { lock.lock(); defer { lock.unlock() }; return ticketValue }
        set { lock.lock(); ticketValue = newValue; lock.unlock() }
    }

    func absorb(cookieHeader new: String) {
        guard !new.isEmpty else { return }
        lock.lock()
        cookieHeaderValue = CloudHTTP.mergeCookies(old: cookieHeaderValue, new: new)
        lock.unlock()
    }

    /// 直接写入/覆盖单个 Cookie（百度 session JSON 里的 BDUSS 等）。
    func put(name: String, value: String) {
        guard !value.isEmpty else { return }
        absorb(cookieHeader: "\(name)=\(value)")
    }

    func value(for name: String) -> String? {
        for part in cookieHeader.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            if pair.hasPrefix("\(name)=") {
                return String(pair.dropFirst(name.count + 1))
            }
        }
        return nil
    }
}

struct QRLoginSession {
    /// 二维码内容（URL 或字符串）。
    var qrContent: String
    var qrImageURL: String?
    /// 轮询所需上下文（sign/token/uid/time…）。
    var context: [String: String]
    /// 会话创建时间，本地 5 分钟过期判定用（安卓 createdAtMs）。
    var createdAt: Date = Date()
    /// 会话 Cookie 罐 + ticket 缓存（引用类型，跨轮询共享）。
    var cookieJar = QRLoginCookieJar()

    /// 本地是否已过期（安卓：会话超过 300000ms 直接 expired）。
    func isLocallyExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) > QRLoginPolling.sessionTTL
    }
}

/// 扫码轮询节奏（与安卓版 PersonalNetdiskBrowser 对齐）：
/// 新码首次轮询延迟 1.5s，后续 3s，回前台 80ms 立即轮询，
/// 会话本地有效期 5 分钟。
enum QRLoginPolling {
    static let firstDelay: TimeInterval = 1.5
    static let interval: TimeInterval = 3
    static let foregroundDelay: TimeInterval = 0.08
    static let sessionTTL: TimeInterval = 300
    /// 连续轮询失败上限：超过则进入可点击刷新态，不再静默吞错。
    static let maxConsecutiveErrors = 5

    static func delay(isFirstPoll: Bool) -> TimeInterval {
        isFirstPoll ? firstDelay : interval
    }
}

/// 扫码成功保存后的退出方式。sheet 入口用系统 dismiss；直达页
/// （截图模式根视图）不在任何 sheet 里，dismiss 是空操作，必须由
/// 调用方提供自定义退出动作切回首页，否则会停在二维码页。
enum QRLoginSuccessExit: Equatable {
    case dismissSheet
    case customExit

    /// 成功态短暂展示时长：让用户确认登录成功再退出。
    static let successDisplayDelay: TimeInterval = 0.8

    static func decide(hasCustomExit: Bool) -> QRLoginSuccessExit {
        hasCustomExit ? .customExit : .dismissSheet
    }

    /// 保存中/已成功后不再显示取消按钮，避免成功后还能点取消。
    static func showsCancel(saving: Bool, succeeded: Bool) -> Bool {
        !saving && !succeeded
    }
}

/// 轮询一轮结果 → UI 动作的纯决策（单测覆盖状态机）。
enum QRLoginDecision: Equatable {
    case keepPolling
    case saveAndDismiss        // confirmed 且凭据非空：保存持久化后关弹窗
    case failRefreshable       // confirmed 但凭据为空/交换失败：报错可点击刷新
    case expiredRefreshable    // expired/cancelled：遮罩 + 点击刷新

    static func decide(state: QRLoginState,
                       secrets: [String: String]?) -> QRLoginDecision {
        switch state {
        case .waiting, .scanned:
            return .keepPolling
        case .confirmed:
            let usable = secrets?.values.contains {
                !$0.trimmingCharacters(in: .whitespaces).isEmpty
            } ?? false
            return usable ? .saveAndDismiss : .failRefreshable
        case .expired, .cancelled:
            return .expiredRefreshable
        }
    }
}

// MARK: - 夸克/UC/115 安卓对齐：纯解析/决策辅助（无网络，单测覆盖）
//
// 只放可纯测的判定与解析；网络顺序与请求头在 PanQuark115.swift。
// 所有入参均为服务端 JSON 字典 / Cookie 头字符串，凭据不进日志。

/// file/v2/play 转码档位（夸克/UC 共用解析）。
struct CloudTranscodeOption: Equatable {
    var url: String
    var resolution: String
    /// 档位分值，越大越清晰（4k=60 … low=10，未知=0）。
    var rank: Int
}

/// 115 扫码轮询一轮的纯决策。
enum Pan115PollDecision: Equatable {
    case waiting
    case scanned
    case confirmed
    /// -1/-2 合并：文案与安卓一致。
    case expired(String)
    case failure(String)
}

/// 115 扫码 token 解析结果。
struct Pan115Token: Equatable {
    var uid: String
    var time: Int64
    var sign: String
    /// 二维码内容：优先服务端 data.qrcode（校验通过时），否则本地拼。
    var qrContent: String
}

/// 115 登录换 Cookie 的纯决策。
enum Pan115LoginDecision: Equatable {
    case cookie(String)
    case failure(String)
}

enum CloudPanPure {

    // MARK: 分页（夸克/UC file/sort，_size=50 翻页拉全）

    static let pageSize = 50
    /// 防死循环上限：20 页 × 50 = 1000 条。
    static let maxPages = 20

    /// 是否还要拉下一页：本页拉满、未达页数上限、未达服务端总数。
    static func shouldFetchNextPage(lastPageCount: Int,
                                    fetchedPages: Int,
                                    collectedCount: Int,
                                    total: Int?) -> Bool {
        guard fetchedPages < maxPages, lastPageCount >= pageSize else {
            return false
        }
        if let total, total > 0, collectedCount >= total { return false }
        return true
    }

    /// 合并一页并按 id 去重（翻页期间目录变动可能重叠），保序、首见优先。
    static func mergePage(existing: [CloudItem],
                          newPage: [CloudItem]) -> [CloudItem] {
        var seen = Set(existing.map { $0.id })
        var merged = existing
        for item in newPage where !seen.contains(item.id) {
            seen.insert(item.id)
            merged.append(item)
        }
        return merged
    }

    // MARK: file/v2/play 转码档位解析（多形态容错）

    /// 从 v2/play 响应里挑最高可用转码档位。容错形态：
    /// data.video_list / play_list / list / resolutions 数组、
    /// data 直接是数组、顶层同名字段；条目 URL 在
    /// url/play_url/download_url/video_url/m3u8_url 或嵌套
    /// video_info/play_info/transcode/info 子对象里。
    static func bestTranscodeOption(json: [String: Any]?) -> CloudTranscodeOption? {
        guard let json else { return nil }
        var candidates: [[String: Any]] = []
        let poolKeys = ["video_list", "play_list", "list",
                        "resolutions", "transcode_list", "videos"]
        func collect(from container: [String: Any]) {
            for key in poolKeys {
                if let pool = container[key] as? [[String: Any]] {
                    candidates.append(contentsOf: pool)
                }
            }
        }
        collect(from: json)
        if let data = json["data"] as? [String: Any] {
            collect(from: data)
            candidates.append(data)
        } else if let data = json["data"] as? [[String: Any]] {
            candidates.append(contentsOf: data)
        }
        candidates.append(json)

        var best: CloudTranscodeOption?
        for candidate in candidates {
            guard let option = transcodeOption(from: candidate) else { continue }
            if best == nil || option.rank > (best?.rank ?? -1) {
                best = option
            }
        }
        return best
    }

    private static func transcodeOption(from candidate: [String: Any])
        -> CloudTranscodeOption? {
        let urlKeys = ["url", "play_url", "download_url",
                       "video_url", "m3u8_url", "hls_url"]
        let subKeys = ["video_info", "play_info", "transcode", "info"]
        var url: String?
        var resolution = candidate.str("resolution")
            ?? candidate.str("quality") ?? candidate.str("definition") ?? ""
        var height = candidate.int("height")
        for key in urlKeys {
            if let value = candidate.str(key), isPlayableURL(value) {
                url = value
                break
            }
        }
        if url == nil {
            for subKey in subKeys {
                guard let sub = candidate.dict(subKey) else { continue }
                if resolution.isEmpty {
                    resolution = sub.str("resolution")
                        ?? sub.str("quality") ?? sub.str("definition") ?? ""
                }
                if height == nil { height = sub.int("height") }
                for key in urlKeys {
                    if let value = sub.str(key), isPlayableURL(value) {
                        url = value
                        break
                    }
                }
                if url != nil { break }
            }
        }
        guard let url else { return nil }
        return CloudTranscodeOption(
            url: url, resolution: resolution,
            rank: resolutionRank(resolution, height: height))
    }

    private static func isPlayableURL(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces)
        return (value.hasPrefix("https://") || value.hasPrefix("http://"))
            && !value.contains(" ")
    }

    /// 档位分值：4k > 2k > super(1080) > high(720) > normal > low(480)。
    /// height 存在时按高度折算取较高者（1080→40、720→26、2160→封顶 60）。
    static func resolutionRank(_ resolution: String, height: Int?) -> Int {
        let r = resolution.lowercased()
        var rank = 0
        if r.contains("4k") || r.contains("2160") {
            rank = 60
        } else if r.contains("2k") || r.contains("1440") {
            rank = 50
        } else if r.contains("super") || r.contains("1080") {
            rank = 40
        } else if r.contains("high") || r.contains("720") {
            rank = 30
        } else if r.contains("normal") {
            rank = 20
        } else if r.contains("low") || r.contains("480") {
            rank = 10
        } else if r.contains("360") {
            rank = 5
        }
        if let height, height > 0 {
            rank = max(rank, min(60, height / 27))
        }
        return rank
    }

    // MARK: 登录失效判定

    /// 夸克 play/浏览失效：HTTP 401、code 31001、status 401。
    static func isQuarkAuthFailure(httpStatus: Int,
                                   code: Int?,
                                   status: Int?) -> Bool {
        httpStatus == 401 || code == 31001 || status == 401
    }

    /// UC 失效：HTTP 401/403、status 401/403、
    /// code ∈ {31001, 40100, 41001}、message 含未登录/登录失效/token。
    static func isUcAuthFailure(httpStatus: Int,
                                code: Int?,
                                status: Int?,
                                message: String?) -> Bool {
        if httpStatus == 401 || httpStatus == 403 { return true }
        if status == 401 || status == 403 { return true }
        if let code, [31001, 40100, 41001].contains(code) { return true }
        if let message {
            let lower = message.lowercased()
            if message.contains("未登录") || message.contains("登录失效")
                || lower.contains("token") {
                return true
            }
        }
        return false
    }

    /// 错误文案带 status/code，便于定位（不含任何凭据）。
    static func errorText(_ base: String,
                          httpStatus: Int,
                          code: Int?,
                          status: Int?,
                          message: String?) -> String {
        var parts: [String] = []
        if httpStatus != 0 { parts.append("HTTP \(httpStatus)") }
        if let code, code != 0 { parts.append("code \(code)") }
        if let status, status != 0 { parts.append("status \(status)") }
        var text = base
        if !parts.isEmpty {
            text += "（\(parts.joined(separator: "，"))）"
        }
        if let message {
            let trimmed = message.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !text.contains(trimmed) {
                text += "：\(trimmed)"
            }
        }
        return text
    }

    // MARK: serviceTicket / ownerId

    /// 夸克 mobileinfo 下发的 serviceTicket 校验（安卓口径）：
    /// 长度 8–4096，字符集仅字母数字与 -._~+/=%（防空白/分号注入 Cookie 头）。
    static func validServiceTicket(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let ticket = raw.trimmingCharacters(in: .whitespaces)
        guard ticket.count >= 8, ticket.count <= 4096 else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~+/=%")
        guard ticket.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return ticket
    }

    /// 夸克 member 探针 ownerId：data.uid 优先，member_id 兜底。
    /// 探针失败/无 uid 时返回 nil，调用方不存 owner、不阻断登录。
    static func quarkOwnerId(json: [String: Any]?) -> String? {
        guard let data = json?.dict("data") else { return nil }
        for key in ["uid", "member_id"] {
            if let uid = normalizedUid(data.str(key)) {
                return "quark:uid:\(uid)"
            }
        }
        return nil
    }

    /// UC 交换响应 ownerId：data.uid。
    static func ucOwnerId(json: [String: Any]?) -> String? {
        guard let uid = normalizedUid(json?.dict("data")?.str("uid")) else {
            return nil
        }
        return "uc:uid:\(uid)"
    }

    private static func normalizedUid(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let uid = raw.trimmingCharacters(in: .whitespaces)
        guard !uid.isEmpty, uid != "0" else { return nil }
        return uid
    }

    // MARK: UC 会话 Cookie 准备

    /// Cookie 头里取单个值（首见优先，空值视为缺失）。
    static func cookieValue(_ cookie: String, name: String) -> String? {
        for part in cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard pair.hasPrefix("\(name)=") else { continue }
            let value = pair.dropFirst(name.count + 1)
                .trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// prepareUcSession 的纯部分（安卓口径）：无 __pus 时丢弃 __puus
    /// （只有 __puus 的残缺会话会被服务端判失效/串号），空值对一并去掉。
    static func preparedUcCookie(_ cookie: String) -> String {
        let hasPus = cookieValue(cookie, name: "__pus") != nil
        var pairs: [String] = []
        for part in cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<eq])
                .trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            if name == "__puus", !hasPus { continue }
            pairs.append("\(name)=\(value)")
        }
        return pairs.joined(separator: "; ")
    }

    // MARK: 115 扫码（state 校验 / 状态判定 / Cookie 解析 / 二维码域名）

    /// 115 响应 state 归一化：服务端形态有 "1" / 1 / true，
    /// 统一成字符串后与安卓口径 state == "1" 比较。
    static func normalized115State(_ json: [String: Any]) -> String? {
        guard let raw = json["state"] else { return nil }
        if let text = raw as? String {
            return text.trimmingCharacters(in: .whitespaces)
        }
        if let number = raw as? NSNumber {
            return number.intValue == 1 && number.doubleValue == 1
                ? "1" : number.stringValue
        }
        return nil
    }

    /// 服务端下发二维码 URL 校验：必须 https 且域名为 115.com
    /// 或其子域（含 qrcodeapi.115.com），防被替换成钓鱼扫码页。
    static func validated115QRCodeURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "115.com" || host.hasSuffix(".115.com") else {
            return nil
        }
        return value
    }

    /// 二维码内容：服务端 data.qrcode 校验通过才用，缺失/不合规
    /// 才本地拼 https://115.com/scan/dg-{uid}。
    static func pan115QRContent(data: [String: Any], uid: String) -> String {
        if let server = validated115QRCodeURL(data.str("qrcode")) {
            return server
        }
        return "https://115.com/scan/dg-\(uid)"
    }

    /// token 响应解析：HTTP 200 + state == "1" + uid/time/sign 齐全。
    static func parse115Token(httpStatus: Int,
                              json: [String: Any]?) -> Pan115Token? {
        guard httpStatus == 200, let json,
              normalized115State(json) == "1",
              let data = json.dict("data"),
              let uid = normalizedUid(data.str("uid")),
              let time = data.int64("time"),
              let sign = data.str("sign"),
              !sign.trimmingCharacters(in: .whitespaces).isEmpty else {
            return nil
        }
        return Pan115Token(uid: uid, time: time, sign: sign,
                           qrContent: pan115QRContent(data: data, uid: uid))
    }

    /// 轮询状态判定（安卓口径）：每步校验 HTTP 200 与 state == "1"；
    /// data 空且 code == 0 视为等待；未知 status 明确报错不装等待。
    static func decide115Poll(httpStatus: Int,
                              json: [String: Any]?) -> Pan115PollDecision {
        guard httpStatus == 200 else {
            return .failure("115 扫码状态查询失败（HTTP \(httpStatus)）")
        }
        guard let json else {
            return .failure("115 扫码状态返回无法解析（HTTP 200）")
        }
        guard normalized115State(json) == "1" else {
            return .failure(errorText(
                "115 扫码状态查询失败", httpStatus: httpStatus,
                code: json.int("code"), status: json.int("status"),
                message: json.str("msg") ?? json.str("error")
                    ?? json.str("message")))
        }
        let data = json.dict("data")
        if data == nil || (data?.isEmpty ?? true) {
            if json.int("code") == 0 { return .waiting }
            return .failure(errorText(
                "115 扫码状态查询失败", httpStatus: httpStatus,
                code: json.int("code"), status: nil,
                message: json.str("msg") ?? json.str("error")
                    ?? json.str("message")))
        }
        guard let status = data?.int("status") ?? json.int("status") else {
            return .failure("115 返回了未知的扫码状态")
        }
        switch status {
        case 0:
            return .waiting
        case 1:
            return .scanned
        case 2:
            return .confirmed
        case -1, -2:
            return .expired("本次授权已取消或过期，请刷新二维码")
        default:
            return .failure("115 返回了未知的扫码状态（status=\(status)）")
        }
    }

    /// 登录 Cookie 解析：JSON data.cookie 对象里 CID/SEID/UID 三必填、
    /// KID 可选；JSON 缺项时用会话 Cookie 罐兜底补齐，JSON 值优先。
    /// 三必填不齐返回 nil（不存残缺 Cookie）。
    static func pan115LoginCookie(json: [String: Any]?,
                                  jarCookie: String) -> String? {
        var components: [String: String] = [:]
        for name in ["CID", "SEID", "UID", "KID"] {
            if let value = cookieValue(jarCookie, name: name) {
                components[name] = value
            }
        }
        if let cookieObject = json?.dict("data")?.dict("cookie") {
            for name in ["CID", "SEID", "UID", "KID"] {
                if let raw = cookieObject.str(name) {
                    let value = raw.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { components[name] = value }
                }
            }
        } else if let cookieText = json?.dict("data")?.str("cookie") {
            for name in ["CID", "SEID", "UID", "KID"] {
                if let value = cookieValue(cookieText, name: name) {
                    components[name] = value
                }
            }
        }
        guard components["CID"] != nil, components["SEID"] != nil,
              components["UID"] != nil else {
            return nil
        }
        return ["CID", "SEID", "UID", "KID"]
            .compactMap { name in
                components[name].map { "\(name)=\($0)" }
            }
            .joined(separator: "; ")
    }

    /// 登录换 Cookie 判定：HTTP 200 + state == "1" + 三必填齐全。
    static func decide115Login(httpStatus: Int,
                               json: [String: Any]?,
                               jarCookie: String) -> Pan115LoginDecision {
        guard httpStatus == 200 else {
            return .failure("115 登录失败（HTTP \(httpStatus)），正在重试…")
        }
        guard let json, normalized115State(json) == "1" else {
            return .failure(errorText(
                "115 登录失败，正在重试…", httpStatus: httpStatus,
                code: json?.int("code"), status: json?.int("status"),
                message: json?.str("msg") ?? json?.str("error")
                    ?? json?.str("message")))
        }
        guard let cookie = pan115LoginCookie(json: json, jarCookie: jarCookie)
        else {
            return .failure("115 登录未返回完整 Cookie（需 CID/SEID/UID），正在重试…")
        }
        return .cookie(cookie)
    }
}
