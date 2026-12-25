import Foundation

// MARK: - 源插件增量：账号表单 / 作者 / 专题 / 评论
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

// MARK: - 插件自动更新检查（只检查与待确认，绝不静默安装）

enum HGPluginUpdateCheckOutcome: Equatable {
    case noUpdateAddress
    case insecureUpdateAddress
    case invalidUpdateAddress
    case disabled
    case notDue
    case upToDate(version: String)
    case notNewer(version: String)
    case ignored(version: String)
    case updateAvailable(HGPluginUpdateDiff)
    case failed(message: String)
}

protocol HGPluginUpdateFetching {
    func fetch(_ url: URL, allowedOrigins: Set<String>) async throws -> Data
}

/// 更新包拉取：HTTPS、重定向逐跳校验、响应体上限。
/// 错误文案不回显完整地址，避免 ticket 查询参数进 UI/日志。
final class HGPluginURLSessionUpdateFetcher: HGPluginUpdateFetching {
    private final class RedirectValidator: NSObject, URLSessionTaskDelegate {
        let allowedOrigins: Set<String>
        init(allowedOrigins: Set<String>) { self.allowedOrigins = allowedOrigins }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url,
                  (try? HGPluginURLSessionUpdateFetcher.validate(
                    url, allowedOrigins: allowedOrigins)) != nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    func fetch(_ url: URL, allowedOrigins: Set<String>) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let validator = RedirectValidator(allowedOrigins: allowedOrigins)
        let session = URLSession(configuration: configuration,
                                 delegate: validator, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("application/json, application/gzip",
                         forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            throw EngineError.network("更新检查失败，已保留当前版本")
        }
        if let finalURL = http.url {
            try Self.validate(finalURL, allowedOrigins: allowedOrigins)
        }
        guard data.count <= 4 * 1024 * 1024 else {
            throw EngineError.invalidConfig("更新包过大，已保留当前版本")
        }
        return data
    }

    private static func validate(_ url: URL, allowedOrigins: Set<String>) throws {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let origin = HGPluginPackage.normalizedOrigin(url.absoluteString)
        else {
            throw EngineError.invalidConfig("更新地址不安全，已保留当前版本")
        }
        if !allowedOrigins.isEmpty, !allowedOrigins.contains(origin) {
            throw EngineError.invalidConfig("更新地址不在声明的发布域名内，已保留当前版本")
        }
    }
}

/// 更新状态机：
/// idle → checking → upToDate / notNewer / ignored / pendingConfirmation
/// pendingConfirmation →（用户确认）installing → current=新版、previous=旧版
/// pendingConfirmation →（暂不更新）ignored(该版)；手动检查可重新确认
/// current ⇄ previous（回滚交换）；回滚离开的版本记 ignored 防立刻再推。
/// 任一校验/网络/安装失败都保留 current，pending 过期自动清理。
final class HGPluginUpdateManager {
    static let shared = HGPluginUpdateManager()
    static let checkInterval: TimeInterval = 24 * 60 * 60

    private let directory: URL?
    private let fetcher: HGPluginUpdateFetching
    private let now: () -> Date
    private let lock = NSLock()
    private var inFlight: [String: Task<HGPluginUpdateCheckOutcome, Never>] = [:]

    init(directory: URL? = nil,
         fetcher: HGPluginUpdateFetching = HGPluginURLSessionUpdateFetcher(),
         now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
    }

    func state(id: String) -> HGPluginUpdateState {
        HGPluginStore.updateState(id: id, directory: directory)
    }

    func setAutoCheckEnabled(_ enabled: Bool, id: String) {
        var state = self.state(id: id)
        state.autoCheckEnabled = enabled
        try? HGPluginStore.saveUpdateState(state, id: id, directory: directory)
    }

    func scheduleCheckIfDue(config: SourceConfig) {
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.check(config: config, force: false)
        }
    }

    func check(config: SourceConfig, force: Bool = false) async -> HGPluginUpdateCheckOutcome {
        let id = config.api
        lock.lock()
        if let existing = inFlight[id] {
            lock.unlock()
            let outcome = await existing.value
            // 手动检查撞上后台到期检查时，若后台因忽略/未到期没给候选，
            // 再按手动语义跑一次；其余结果直接复用，避免重复拉包。
            if force, outcome == .notDue || outcome == .disabled
                || isIgnored(outcome) {
                while true {
                    lock.lock()
                    let stillInFlight = inFlight[id] != nil
                    lock.unlock()
                    if !stillInFlight { break }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return await check(config: config, force: true)
            }
            return outcome
        }
        let task = Task { [weak self] in
            guard let self else {
                return HGPluginUpdateCheckOutcome.failed(message: "更新检查已取消，已保留当前版本")
            }
            return await self.performCheck(config: config, force: force)
        }
        inFlight[id] = task
        lock.unlock()
        let outcome = await task.value
        lock.lock()
        inFlight.removeValue(forKey: id)
        lock.unlock()
        return outcome
    }

    private func isIgnored(_ outcome: HGPluginUpdateCheckOutcome) -> Bool {
        if case .ignored = outcome { return true }
        return false
    }

    private func performCheck(config: SourceConfig,
                              force: Bool) async -> HGPluginUpdateCheckOutcome {
        let id = config.api
        do {
            let loaded = try HGPluginStore.load(id: id, directory: directory)
            let manifest = loaded.manifest
            switch HGPluginPackage.updateAddressState(manifest: manifest) {
            case .none:
                recordOutcome(id: id, outcome: "noUpdateAddress", checked: false)
                return .noUpdateAddress
            case .insecure:
                recordOutcome(id: id, outcome: "insecureUpdateAddress", checked: false)
                return .insecureUpdateAddress
            case .invalid:
                recordOutcome(id: id, outcome: "invalidUpdateAddress", checked: false)
                return .invalidUpdateAddress
            case .secure:
                break
            }
            var state = self.state(id: id)
            if !force, !state.autoCheckEnabled {
                return .disabled
            }
            if !force, let last = state.lastCheckedAt,
               now().timeIntervalSince(last) < Self.checkInterval {
                if let diff = try HGPluginStore.pendingUpdateDiff(
                    id: id, directory: directory) {
                    return .updateAvailable(diff)
                }
                if let ignored = state.ignoredVersion {
                    return .ignored(version: ignored)
                }
                return .notDue
            }
            guard let updateURL = HGPluginPackage.declaredUpdateURL(manifest: manifest)
            else { return .invalidUpdateAddress }
            let allowedOrigins = HGPluginPackage.releaseOrigins(manifest: manifest)
            let response = try await fetcher.fetch(updateURL,
                                                   allowedOrigins: allowedOrigins)
            let candidateData = try await resolveCandidateData(
                response: response, updateURL: updateURL,
                allowedOrigins: allowedOrigins,
                currentVersion: HGPluginPackage.manifestVersion(manifest))
            guard let candidateData else {
                state = self.state(id: id)
                state.lastCheckedAt = now()
                state.lastOutcome = "notNewer"
                state.lastError = nil
                try HGPluginStore.saveUpdateState(state, id: id, directory: directory)
                HGPluginStore.clearPendingCandidate(id: id, directory: directory)
                return .notNewer(version: HGPluginPackage.manifestVersion(manifest))
            }
            let candidate = try HGPluginPackage.parse(candidateData)
            guard (candidate.manifest["id"] as? String) == id else {
                throw EngineError.invalidConfig("更新包与当前插件不一致，已保留旧版")
            }
            let currentVersion = HGPluginPackage.manifestVersion(manifest)
            let candidateVersion = HGPluginPackage.manifestVersion(candidate.manifest)
            state = self.state(id: id)
            state.lastCheckedAt = now()
            state.lastError = nil
            if !HGPluginVersion.isNewer(candidate: candidateVersion,
                                        than: currentVersion) {
                state.lastOutcome = candidateVersion == currentVersion
                    ? "upToDate" : "notNewer"
                try HGPluginStore.saveUpdateState(state, id: id, directory: directory)
                HGPluginStore.clearPendingCandidate(id: id, directory: directory)
                return candidateVersion == currentVersion
                    ? .upToDate(version: currentVersion)
                    : .notNewer(version: candidateVersion)
            }
            if !force, state.ignoredVersion == candidateVersion {
                state.lastOutcome = "ignored"
                try HGPluginStore.saveUpdateState(state, id: id, directory: directory)
                HGPluginStore.clearPendingCandidate(id: id, directory: directory)
                return .ignored(version: candidateVersion)
            }
            try HGPluginStore.saveUpdateState(state, id: id, directory: directory)
            let diff = try HGPluginStore.savePendingCandidate(
                candidateData, expectedId: id, directory: directory)
            return .updateAvailable(diff)
        } catch {
            let message = Self.safeFailureMessage(error)
            var state = self.state(id: id)
            state.lastCheckedAt = now()
            state.lastOutcome = "failed"
            state.lastError = message
            try? HGPluginStore.saveUpdateState(state, id: id, directory: directory)
            return .failed(message: message)
        }
    }

    /// 更新地址可直接返回插件包，也可返回元数据
    /// `{version, packageUrl|downloadUrl|url}`。元数据版本不高于当前时
    /// 不再下载包；最终仍以包内 manifest 版本为准重新校验。
    private func resolveCandidateData(response: Data, updateURL: URL,
                                      allowedOrigins: Set<String>,
                                      currentVersion: String) async throws -> Data? {
        if (try? HGPluginPackage.parse(response)) != nil {
            return response
        }
        guard let object = try? JSONSerialization.jsonObject(with: response)
                as? [String: Any] else {
            throw EngineError.parse("更新响应不是插件包或更新元数据，已保留旧版")
        }
        let declaredVersion: String
        if let text = object["version"] as? String {
            declaredVersion = text
        } else if let number = object["version"] as? NSNumber {
            declaredVersion = number.stringValue
        } else {
            declaredVersion = ""
        }
        if !declaredVersion.isEmpty,
           !HGPluginVersion.isNewer(candidate: declaredVersion, than: currentVersion) {
            return nil
        }
        let rawURL = ["packageUrl", "downloadUrl", "url"]
            .compactMap { object[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let rawURL,
              let packageURL = URL(string: rawURL, relativeTo: updateURL)?.absoluteURL,
              packageURL.scheme?.lowercased() == "https",
              packageURL.user == nil, packageURL.password == nil,
              let origin = HGPluginPackage.normalizedOrigin(packageURL.absoluteString),
              allowedOrigins.isEmpty || allowedOrigins.contains(origin)
        else {
            throw EngineError.invalidConfig("更新包地址不合法，已保留旧版")
        }
        return try await fetcher.fetch(packageURL, allowedOrigins: allowedOrigins)
    }

    func pendingDiff(id: String) -> HGPluginUpdateDiff? {
        try? HGPluginStore.pendingUpdateDiff(id: id, directory: directory)
    }

    /// 用户确认后安装 pending；保留原 SourceConfig 身份与全部用户状态，
    /// 只更新名称。收藏/历史按原 sourceId 继续命中。
    func installPending(config: SourceConfig) throws -> SourceConfig {
        guard let data = HGPluginStore.pendingCandidateData(
            id: config.api, directory: directory) else {
            throw EngineError.invalidConfig("没有待确认的新版，已保留当前版本")
        }
        do {
            let installed = try HGPluginStore.installUpdateCandidate(
                data, expectedId: config.api, directory: directory)
            return preservingIdentity(installed, existing: config)
        } catch {
            recordFailure(id: config.api, error: error)
            throw error
        }
    }

    func declinePending(id: String) {
        let version = state(id: id).pendingVersion ?? pendingDiff(id: id)?.candidateVersion
        HGPluginStore.clearPendingCandidate(id: id, ignoredVersion: version,
                                            directory: directory)
        recordOutcome(id: id, outcome: "ignored", checked: false)
    }

    func rollback(config: SourceConfig) throws -> SourceConfig {
        do {
            let restored = try HGPluginStore.rollback(id: config.api,
                                                      directory: directory)
            return preservingIdentity(restored, existing: config)
        } catch {
            recordFailure(id: config.api, error: error)
            throw error
        }
    }

    private func preservingIdentity(_ installed: SourceConfig,
                                    existing: SourceConfig) -> SourceConfig {
        var updated = existing
        updated.name = installed.name
        updated.kind = .hgPlugin
        updated.api = installed.api
        updated.siteKey = installed.siteKey
        return updated
    }

    private func recordOutcome(id: String, outcome: String, checked: Bool) {
        var state = self.state(id: id)
        state.lastOutcome = outcome
        if checked { state.lastCheckedAt = now() }
        try? HGPluginStore.saveUpdateState(state, id: id, directory: directory)
    }

    private func recordFailure(id: String, error: Error) {
        var state = self.state(id: id)
        state.lastOutcome = "failed"
        state.lastError = Self.safeFailureMessage(error)
        try? HGPluginStore.saveUpdateState(state, id: id, directory: directory)
    }

    private static func safeFailureMessage(_ error: Error) -> String {
        if let engineError = error as? EngineError,
           let description = engineError.errorDescription {
            return description
        }
        // URLError 等底层错误可能带完整 URL（含 ticket），一律收敛。
        return "更新检查失败，已保留当前版本"
    }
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
        return Self.mapAccountItems(json, pluginId: config.api, policy: rt.mediaPolicy)
    }

    func topics(config: SourceConfig) async throws -> [HGTopic] {
        let rt = try runtime(config)
        let json = try await Self.offMain { try rt.call(method: "topics", input: [:]) }
        return Self.mapTopics(json, pluginId: config.api, policy: rt.mediaPolicy)
    }

    func topic(config: SourceConfig, slug: String, page: Int)
        async throws -> (topic: HGTopic?, items: [MediaItem]) {
        let rt = try runtime(config)
        let json = try await Self.offMain {
            try rt.call(method: "topic", input: ["slug": slug, "page": page, "size": 24])
        }
        guard let obj = Self.object(json) else { return (nil, []) }
        let topic = (obj["topic"] as? [String: Any]).flatMap {
            Self.mapTopicObject($0, pluginId: config.api, policy: rt.mediaPolicy)
        }
        let videosJSON = HGHostFetch.jsonString(obj["videos"] ?? [:])
        return (topic, HGPluginEngine.mapItems(videosJSON, pluginId: config.api, policy: rt.mediaPolicy))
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
        return HGPluginEngine.mapItems(json, pluginId: config.api, policy: rt.mediaPolicy)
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

    static func mapTopicObject(_ obj: [String: Any], pluginId: String,
                               policy: HGPluginMediaPolicy) -> HGTopic? {
        guard let slug = obj["slug"] as? String, !slug.isEmpty,
              let title = obj["title"] as? String, !title.isEmpty else { return nil }
        return HGTopic(slug: slug, title: title,
                       cover: HGPluginEngine.markedCover(
                           obj["cover"] as? String ?? "", pluginId: pluginId,
                           policy: policy),
                       intro: obj["intro"] as? String ?? "",
                       videoCount: (obj["video_count"] as? NSNumber)?.intValue ?? 0)
    }

    static func mapTopics(_ json: String, pluginId: String,
                          policy: HGPluginMediaPolicy) -> [HGTopic] {
        guard let obj = object(json),
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { mapTopicObject($0, pluginId: pluginId, policy: policy) }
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
    static func mapAccountItems(_ json: String, pluginId: String,
                                policy: HGPluginMediaPolicy) -> [MediaItem] {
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
                    it["cover"] as? String ?? "", pluginId: pluginId, policy: policy),
                remarks: lastEp > 0 ? "看到第\(lastEp)集"
                    : (episodes > 0 ? "全\(episodes)集" : nil))
        }
    }
}
