import Foundation

// MARK: - 网盘 / 媒体库模型
//
// 账号凭据（密码 / token / cookie）统一打包成 JSON blob，
// 落盘经 SecretVault AES-256-GCM 加密（与 WebDAV/TMDB 同机制），
// 内存中为明文字典。store.json 里只出现 enc:v1: 密文。

enum CloudProviderKind: String, Codable, CaseIterable, Identifiable {
    case emby, jellyfin, alist, aliyun, baidu, quark, pan115

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        case .alist: return "AList"
        case .aliyun: return "阿里云盘"
        case .baidu: return "百度网盘"
        case .quark: return "夸克网盘"
        case .pan115: return "115 网盘"
        }
    }

    var systemImage: String {
        switch self {
        case .emby, .jellyfin: return "play.rectangle.on.rectangle"
        case .alist: return "list.bullet.rectangle"
        case .aliyun, .baidu, .quark, .pan115: return "cloud"
        }
    }

    /// 媒体库（自建服务器）还是网盘（扫码登录）。
    var isMediaServer: Bool {
        switch self {
        case .emby, .jellyfin, .alist: return true
        case .aliyun, .baidu, .quark, .pan115: return false
        }
    }

    /// 手动凭据粘贴的提示（扫码失败时的兜底入口）。
    var manualCredentialHint: String {
        switch self {
        case .aliyun: return "粘贴 refresh_token"
        case .baidu: return "粘贴 BDUSS（或完整 Cookie）"
        case .quark: return "粘贴 pan.quark.cn 的 Cookie"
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
}

struct QRLoginSession {
    /// 二维码内容（URL 或字符串）；百度直接给图片 URL。
    var qrContent: String
    var qrImageURL: String?
    /// 轮询所需上下文（sign/token/uid/time…）。
    var context: [String: String]
}
