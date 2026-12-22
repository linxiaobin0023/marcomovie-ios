import Foundation

// MARK: - HGhubX v1 插件增量：账号表单 / 作者 / 专题 / 评论
//
// manifest.account 声明式表单（login/register fields + features），
// 插件方法：login/register/logout/me/accountFavorites/accountHistory/
// topics/topic/user/userVideos/popularAuthors/comments/commentSend/follow。
// 登录 token 由宿主持久化进按源隔离 storage 并注入 host.auth.token，
// 插件自存 token 与之并存；退出登录双清。真实登录需用户凭据，宿主不索要、
// 不记录密码（只透传给插件方法）。

struct HGAccountField: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let type: String            // text / password / email
    let label: String
    let placeholder: String
    let required: Bool
    let minLength: Int?
    let maxLength: Int?
    let confirmOf: String?
    var isSecure: Bool { type == "password" }
}

struct HGAccountSpec: Equatable {
    let loginEnabled: Bool
    let loginFields: [HGAccountField]
    let registerEnabled: Bool
    let registerFields: [HGAccountField]
    let registerNotice: String?
    let features: [String: Bool]

    static func parse(manifest: [String: Any]) -> HGAccountSpec? {
        guard let account = manifest["account"] as? [String: Any] else { return nil }
        func fields(_ key: String) -> (enabled: Bool, fields: [HGAccountField], notice: String?) {
            let section = account[key] as? [String: Any] ?? [:]
            let raw = (section["fields"] as? [[String: Any]]) ?? []
            let parsed = raw.compactMap { f -> HGAccountField? in
                guard let name = f["name"] as? String, !name.isEmpty else { return nil }
                return HGAccountField(
                    name: name,
                    type: f["type"] as? String ?? "text",
                    label: f["label"] as? String ?? name,
                    placeholder: f["placeholder"] as? String ?? "",
                    required: (f["required"] as? Bool) ?? false,
                    minLength: (f["minLength"] as? NSNumber)?.intValue,
                    maxLength: (f["maxLength"] as? NSNumber)?.intValue,
                    confirmOf: f["confirmOf"] as? String)
            }
            return ((section["enabled"] as? Bool) ?? false, parsed,
                    section["notice"] as? String)
        }
        let login = fields("login")
        let register = fields("register")
        var features: [String: Bool] = [:]
        for (k, v) in (account["features"] as? [String: Any]) ?? [:] {
            features[k] = (v as? Bool) ?? false
        }
        guard login.enabled || register.enabled else { return nil }
        return HGAccountSpec(loginEnabled: login.enabled, loginFields: login.fields,
                             registerEnabled: register.enabled,
                             registerFields: register.fields,
                             registerNotice: register.notice, features: features)
    }

    /// 表单校验（必填/长度/确认一致），返回首个错误文案，合法为 nil。
    static func validate(fields: [HGAccountField], values: [String: String]) -> String? {
        for field in fields {
            let value = (values[field.name] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if field.required, value.isEmpty { return "请填写\(field.label)" }
            if value.isEmpty { continue }
            if let min = field.minLength, value.count < min {
                return "\(field.label)至少 \(min) 位"
            }
            if let max = field.maxLength, value.count > max {
                return "\(field.label)最多 \(max) 位"
            }
            if field.type == "email",
               value.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#,
                           options: .regularExpression) == nil {
                return "电子邮箱格式不正确"
            }
            if let confirmOf = field.confirmOf,
               value != (values[confirmOf] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines) {
                return "两次输入的密码不一致"
            }
        }
        return nil
    }
}

struct HGPluginUser: Identifiable, Equatable {
    let id: Int
    let username: String
    let nickname: String
    let avatar: String
    let sign: String
    let worksCount: Int
    let followersCount: Int
    var displayName: String { nickname.isEmpty ? username : nickname }
}

struct HGTopic: Identifiable, Equatable {
    var id: String { slug }
    let slug: String
    let title: String
    let cover: String?
    let intro: String
    let videoCount: Int
}

struct HGComment: Identifiable, Equatable {
    let id: Int
    let nickname: String
    let text: String
    let time: String
    let likes: Int
}

/// 插件增量服务：复用 HGPluginEngine 的运行时缓存（选线/init 只跑一次）。
final class HGPluginService {
    static let shared = HGPluginService()
    private let engine = HGPluginEngine()
    private init() {}

    private func runtime(_ config: SourceConfig) throws -> HGPluginRuntime {
        try engine.runtime(for: config)
    }

    func accountSpec(config: SourceConfig) -> HGAccountSpec? {
        guard let rt = try? runtime(config) else { return nil }
        return HGAccountSpec.parse(manifest: rt.manifestDict)
    }

    func hasCapability(config: SourceConfig, _ path: String) -> Bool {
        guard let rt = try? runtime(config) else { return false }
        var node: Any = rt.manifestDict["capabilities"] ?? [:]
        for part in path.split(separator: ".") {
            guard let dict = node as? [String: Any], let next = dict[String(part)]
            else { return false }
            node = next
        }
        return (node as? Bool) ?? false
    }

    /// 已登录用户（宿主持久化的 user 快照；无 token 视为未登录）。
    func cachedUser(config: SourceConfig) -> HGPluginUser? {
        guard let rt = try? runtime(config),
              !rt.pluginStorage.get(HGPluginStorage.hostTokenKey).isEmpty,
              let user = Self.mapUser(rt.pluginStorage.get(HGPluginStorage.hostUserKey))
        else { return nil }
        return user
    }

    func login(config: SourceConfig, fields: [String: String]) async throws -> HGPluginUser {
        try await authenticate(config: config, method: "login", fields: fields)
    }

    func register(config: SourceConfig, fields: [String: String]) async throws -> HGPluginUser {
        try await authenticate(config: config, method: "register", fields: fields)
    }

    private func authenticate(config: SourceConfig, method: String,
                              fields: [String: String]) async throws -> HGPluginUser {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: method, input: ["fields": fields])
        }
        guard let obj = Self.object(json),
              let token = obj["token"] as? String, !token.isEmpty else {
            throw EngineError.emptyResult("插件未返回登录 token")
        }
        // token + user 快照持久化（按源隔离 storage，重启仍有效）。
        rt.pluginStorage.set(HGPluginStorage.hostTokenKey, token)
        if let userObj = obj["user"] as? [String: Any] {
            rt.pluginStorage.set(HGPluginStorage.hostUserKey,
                                 HGHostFetch.jsonString(userObj))
        }
        guard let user = Self.mapUserObject(obj["user"] as? [String: Any] ?? [:])
        else { throw EngineError.emptyResult("插件未返回用户信息") }
        return user
    }

    func logout(config: SourceConfig) async {
        guard let rt = try? runtime(config) else { return }
        _ = try? await Self.offMain { try rt.call(method: "logout", input: [:]) }
        rt.pluginStorage.set(HGPluginStorage.hostTokenKey, nil)
        rt.pluginStorage.set(HGPluginStorage.hostUserKey, nil)
    }

    /// 刷新当前用户（me）；未登录/失效返回 nil 并清宿主 token。
    func me(config: SourceConfig) async -> HGPluginUser? {
        guard let rt = try? runtime(config),
              !rt.pluginStorage.get(HGPluginStorage.hostTokenKey).isEmpty else { return nil }
        guard let json = try? await Self.offMain({
            try rt.call(method: "me", input: [:])
        }), let obj = Self.object(json) else { return cachedUser(config: config) }
        let userObj = (obj["user"] as? [String: Any]) ?? obj
        guard let user = Self.mapUserObject(userObj) else { return cachedUser(config: config) }
        rt.pluginStorage.set(HGPluginStorage.hostUserKey, HGHostFetch.jsonString(userObj))
        return user
    }

    func accountItems(config: SourceConfig, method: String, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: method, input: ["page": page, "size": 24])
        }
        return Self.mapAccountItems(json, pluginId: config.api)
    }

    func topics(config: SourceConfig) async throws -> [HGTopic] {
        let rt = try runtime(config)
        let json = try await Self.offMain { try rt.call(method: "topics", input: [:]) }
        return Self.mapTopics(json, pluginId: config.api)
    }

    func topic(config: SourceConfig, slug: String, page: Int)
        async throws -> (topic: HGTopic?, items: [MediaItem]) {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "topic", input: ["slug": slug, "page": page, "size": 24])
        }
        guard let obj = Self.object(json) else { return (nil, []) }
        let topic = (obj["topic"] as? [String: Any]).flatMap {
            Self.mapTopicObject($0, pluginId: config.api)
        }
        let videosJSON = HGHostFetch.jsonString(obj["videos"] ?? [:])
        return (topic, HGPluginEngine.mapItems(videosJSON, pluginId: config.api))
    }

    func popularAuthors(config: SourceConfig, page: Int) async throws -> [HGPluginUser] {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "popularAuthors", input: ["page": page, "size": 24])
        }
        return Self.mapAuthors(json)
    }

    func author(config: SourceConfig, id: Int) async throws -> HGPluginUser? {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "user", input: ["id": id])
        }
        return Self.object(json).flatMap { Self.mapUserObject($0) }
    }

    func authorVideos(config: SourceConfig, id: Int, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "userVideos", input: ["id": id, "page": page, "size": 24])
        }
        return HGPluginEngine.mapItems(json, pluginId: config.api)
    }

    func follow(config: SourceConfig, uid: Int, on: Bool) async throws {
        let rt = try runtime(config)
        _ = try await Self.offMain {
            try rt.call(method: "follow", input: ["uid": uid, "on": on])
        }
    }

    func comments(config: SourceConfig, videoId: Int, page: Int) async throws -> [HGComment] {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "comments",
                        input: ["id": videoId, "ep": 0, "page": page, "size": 20])
        }
        return Self.mapComments(json)
    }

    func sendComment(config: SourceConfig, videoId: Int, content: String) async throws {
        let rt = try runtime(config)
        _ = try await Self.offMain {
            try rt.call(method: "commentSend",
                        input: ["id": videoId, "ep": 1, "content": content])
        }
    }

    private static func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    // MARK: 纯映射（单测覆盖）

    static func object(_ json: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    }

    static func mapUser(_ json: String) -> HGPluginUser? {
        object(json).flatMap { mapUserObject($0) }
    }

    static func mapUserObject(_ obj: [String: Any]) -> HGPluginUser? {
        let id = (obj["id"] as? NSNumber)?.intValue
            ?? (obj["user_id"] as? NSNumber)?.intValue
            ?? (obj["uid"] as? NSNumber)?.intValue ?? 0
        guard id > 0 else { return nil }
        let counts = obj["counts"] as? [String: Any] ?? [:]
        func num(_ keys: [String]) -> Int {
            for key in keys {
                if let v = (obj[key] as? NSNumber)?.intValue { return v }
                if let v = (counts[key] as? NSNumber)?.intValue { return v }
            }
            return 0
        }
        return HGPluginUser(
            id: id,
            username: obj["username"] as? String ?? "",
            nickname: (obj["nickname"] as? String) ?? (obj["name"] as? String) ?? "",
            avatar: obj["avatar"] as? String ?? "",
            sign: (obj["sign"] as? String) ?? (obj["desc"] as? String) ?? "",
            worksCount: num(["works_count", "works", "videos", "video_count"]),
            followersCount: num(["followers", "fans", "follower_count"]))
    }

    static func mapAuthors(_ json: String) -> [HGPluginUser] {
        guard let obj = object(json),
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { mapUserObject($0) }
    }

    static func mapTopicObject(_ obj: [String: Any], pluginId: String) -> HGTopic? {
        guard let slug = obj["slug"] as? String, !slug.isEmpty,
              let title = obj["title"] as? String, !title.isEmpty else { return nil }
        return HGTopic(slug: slug, title: title,
                       cover: HGPluginEngine.markedCover(
                           obj["cover"] as? String ?? "", pluginId: pluginId),
                       intro: obj["intro"] as? String ?? "",
                       videoCount: (obj["video_count"] as? NSNumber)?.intValue ?? 0)
    }

    static func mapTopics(_ json: String, pluginId: String) -> [HGTopic] {
        guard let obj = object(json),
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { mapTopicObject($0, pluginId: pluginId) }
    }

    static func mapComments(_ json: String) -> [HGComment] {
        guard let obj = object(json),
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { c in
            let text = (c["text"] as? String) ?? (c["content"] as? String) ?? ""
            guard !text.isEmpty else { return nil }
            return HGComment(
                id: (c["id"] as? NSNumber)?.intValue ?? text.hashValue,
                nickname: (c["nickname"] as? String)
                    ?? (c["user_name"] as? String) ?? "匿名",
                text: text,
                time: (c["time"] as? String) ?? (c["created_at"] as? String) ?? "",
                likes: (c["likes"] as? NSNumber)?.intValue
                    ?? (c["like_count"] as? NSNumber)?.intValue ?? 0)
        }
    }

    /// 云收藏/历史条目（video_id 形态）→ MediaItem。
    static func mapAccountItems(_ json: String, pluginId: String) -> [MediaItem] {
        guard let obj = object(json),
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { it in
            let videoId = (it["video_id"] as? NSNumber)?.intValue
                ?? (it["id"] as? NSNumber)?.intValue ?? 0
            guard videoId > 0 else { return nil }
            let episodes = (it["episode_count"] as? NSNumber)?.intValue ?? 0
            let lastEp = (it["last_ep"] as? NSNumber)?.intValue ?? 0
            return MediaItem(
                id: String(videoId),
                title: it["title"] as? String ?? "作品 \(videoId)",
                posterURL: HGPluginEngine.markedCover(
                    it["cover"] as? String ?? "", pluginId: pluginId),
                remarks: lastEp > 0 ? "看到第\(lastEp)集"
                    : (episodes > 0 ? "全\(episodes)集" : nil))
        }
    }
}
