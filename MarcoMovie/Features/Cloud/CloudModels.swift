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

    /// 是否支持 App 内文件浏览。UC 只存 Cookie 供 CSP 源站复用，
    /// 不做浏览/直链（入口明确标注，不做假功能）。
    var supportsBrowse: Bool { self != .uc }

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
