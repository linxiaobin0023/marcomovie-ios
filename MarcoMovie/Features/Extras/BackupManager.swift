import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 备份/恢复：导出全部本地数据（源/订阅/收藏/历史/设置）为 JSON 文件，
/// 支持文件分享导出、文件导入恢复，以及 WebDAV（坚果云等）云同步。
/// 对齐安卓版 WebDAV 云同步与配置导入导出。
///
/// 安全口径（P0）：
/// - 导出一律脱敏：设置里的 secret 置空，源 ext/headers、订阅/解析器 URL
///   删 Authorization/Cookie/token 等凭据键与敏感参数。备份仍含源与订阅
///   地址，导出前弹确认框警告不要公开分享。
/// - 加密失败中止导出，绝不回落明文。
/// - WebDAV 强制 https；http 仅限局域网且需二次确认（Basic 密码明文）。
/// - 恢复不导入任何 secret（明文/密文都不覆盖本机）；WebDAV/AI 地址
///   origin 变更时清掉本机对应密码/Key，防备份改 host 投毒窃取本机凭据。
struct BackupPayload: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var sources: [SourceConfig]
    var subscriptions: [SubscriptionRecord]
    var favorites: [FavoriteRecord]
    var history: [HistoryRecord]
    var settings: AppSettings
}

enum BackupManager {
    static func makePayload(store: AppStore) -> BackupPayload {
        sanitized(BackupPayload(sources: store.sources,
                                subscriptions: store.subscriptions,
                                favorites: store.favorites,
                                history: store.history,
                                settings: store.settings))
    }

    /// 导出脱敏：secret 置空 + 删凭据键/敏感参数。encode 前必过，
    /// 任何调用方传入未脱敏 payload 也不会明文外发。
    static func sanitized(_ payload: BackupPayload) -> BackupPayload {
        var copy = payload
        copy.sources = payload.sources.map { source in
            var source = source
            source.api = SensitiveDataRedactor.scrubURLString(source.api)
            source.ext = SensitiveDataRedactor.scrubExtString(source.ext)
            source.jar = source.jar.map(SensitiveDataRedactor.scrubURLString)
            source.headers = SensitiveDataRedactor.scrubHeaders(source.headers)
            return source
        }
        copy.subscriptions = payload.subscriptions.map { subscription in
            var subscription = subscription
            subscription.url = SensitiveDataRedactor.scrubURLString(subscription.url)
            subscription.spiderJar = subscription.spiderJar
                .map(SensitiveDataRedactor.scrubURLString)
            subscription.parses = subscription.parses.map { parse in
                var parse = parse
                parse.url = SensitiveDataRedactor.scrubURLString(parse.url)
                parse.headers = SensitiveDataRedactor.scrubHeaders(parse.headers)
                return parse
            }
            return subscription
        }
        copy.favorites = payload.favorites.map { favorite in
            var favorite = favorite
            favorite.item.posterURL = favorite.item.posterURL
                .map(SensitiveDataRedactor.scrubURLString)
            return favorite
        }
        copy.history = payload.history.map { record in
            var record = record
            record.item.posterURL = record.item.posterURL
                .map(SensitiveDataRedactor.scrubURLString)
            record.episodeURLHint = record.episodeURLHint
                .map(SensitiveDataRedactor.scrubURLString)
            return record
        }
        // 设置 secret 全部置空：跨机密文解不开、明文更不能外发，
        // 恢复后在本机重新填写（恢复也不会导入 secret）。
        copy.settings.webdavPassword = ""
        copy.settings.tmdbAPIKey = ""
        copy.settings.dandanplayAppSecret = ""
        copy.settings.assrtToken = ""
        copy.settings.openSubtitlesApiKey = ""
        copy.settings.openSubtitlesPassword = ""
        copy.settings.aiAPIKey = ""
        // 设置里的三个 URL 同样 scrub：userinfo 与 ?key=/token=
        // 等敏感参数此前原样导出（#10 漏口），地址本身保留可恢复。
        copy.settings.webdavURL =
            SensitiveDataRedactor.scrubURLString(copy.settings.webdavURL)
        copy.settings.aiBaseURL =
            SensitiveDataRedactor.scrubURLString(copy.settings.aiBaseURL)
        copy.settings.updateFeedURL =
            SensitiveDataRedactor.scrubURLString(copy.settings.updateFeedURL)
        return copy
    }

    static func encode(_ payload: BackupPayload) throws -> Data {
        // 加密可用性预检：vault 加密失败直接中止导出，不回落明文。
        _ = try SecretVault.encryptOrThrow("bingtv-backup-export-probe")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(sanitized(payload))
        // 兜底校验：产物若仍含明文 secret（脱敏被绕过/回归），中止导出。
        if AppSettings.storedJSONHasPlaintextSecrets(data) {
            throw BackupError.message("备份脱敏校验未通过，已中止导出，未写出任何文件。")
        }
        return data
    }

    static func decode(_ data: Data) throws -> BackupPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupPayload.self, from: data)
    }

    /// 写到临时文件供分享/保存。
    static func exportFile(store: AppStore) throws -> URL {
        let data = try encode(makePayload(store: store))
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BingTV-backup-\(stamp).json")
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - 恢复

    /// 设置合并（纯函数）：secret 一律保留本机、绝不导入备份里的
    /// （明文 secret 同样不覆盖）；WebDAV/AI 的 origin（scheme+host+port）
    /// 与本机不同则清掉对应密码/Key 与账号，防改 host 后把本机凭据
    /// 发给备份里写的新地址。返回合并结果与已清除项说明。
    static func mergedSettings(incoming: AppSettings,
                               local: AppSettings) -> (settings: AppSettings, cleared: [String]) {
        var merged = incoming
        var cleared: [String] = []
        // 导入的服务地址先 scrub userinfo/敏感参数，防备份把凭据
        // 嵌进地址里随恢复落盘/外发。
        merged.webdavURL =
            SensitiveDataRedactor.scrubURLString(merged.webdavURL)
        merged.aiBaseURL =
            SensitiveDataRedactor.scrubURLString(merged.aiBaseURL)
        merged.updateFeedURL =
            SensitiveDataRedactor.scrubURLString(merged.updateFeedURL)
        // 更新 feed 只接受 https：http feed 可被中间人替换成恶意
        // 安装包，备份导入的非 https feed 直接清掉并告知。
        let feed = merged.updateFeedURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !feed.isEmpty,
           URL(string: feed)?.scheme?.lowercased() != "https" {
            merged.updateFeedURL = ""
            cleared.append("非 https 的更新 feed 地址")
        }
        // secret 全部保留本机。
        merged.webdavPassword = local.webdavPassword
        merged.tmdbAPIKey = local.tmdbAPIKey
        merged.dandanplayAppSecret = local.dandanplayAppSecret
        merged.assrtToken = local.assrtToken
        merged.openSubtitlesApiKey = local.openSubtitlesApiKey
        merged.openSubtitlesPassword = local.openSubtitlesPassword
        merged.aiAPIKey = local.aiAPIKey
        // 账号与 secret 成对：本机有 secret 时账号也保留本机，避免错配。
        if !local.dandanplayAppSecret.isEmpty {
            merged.dandanplayAppId = local.dandanplayAppId
        }
        if !local.openSubtitlesPassword.isEmpty || !local.openSubtitlesApiKey.isEmpty {
            merged.openSubtitlesUsername = local.openSubtitlesUsername
        }
        // 改 host 投毒防护：地址 origin 变了，本机凭据不能跟着去新地址。
        if origin(of: merged.webdavURL) != origin(of: local.webdavURL),
           !local.webdavPassword.isEmpty || !local.webdavUsername.isEmpty {
            merged.webdavPassword = ""
            merged.webdavUsername = ""
            cleared.append("WebDAV 账号与应用密码")
        }
        if origin(of: merged.aiBaseURL) != origin(of: local.aiBaseURL),
           !local.aiAPIKey.isEmpty {
            merged.aiAPIKey = ""
            cleared.append("AI API Key")
        }
        if local.hasCompletedOnboarding { merged.hasCompletedOnboarding = true }
        return (merged, cleared)
    }

    /// URL 的 origin 标识（scheme://host:port，小写）；空/非法地址返回原串小写，
    /// 与任何真实 origin 都不相等，同样触发清凭据。
    private static func origin(of raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty else {
            return trimmed.lowercased()
        }
        let port = components.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    /// 恢复预览（确认前展示）：将新增的源/订阅（源可执行脚本
    /// 代码，必须让用户看清来源）、设置里的服务地址变更尤其
    /// updateFeed（决定后续安装包来源）。地址展示前先 scrub，
    /// 预览本身不泄凭据。纯函数便于单测。
    static func restorePreviewText(payload: BackupPayload,
                                   local: AppSettings,
                                   existingSourceIds: Set<UUID>,
                                   existingSubscriptionIds: Set<UUID>) -> String {
        let newSources = payload.sources.filter {
            !existingSourceIds.contains($0.id)
        }
        let newSubs = payload.subscriptions.filter {
            !existingSubscriptionIds.contains($0.id)
        }
        func host(_ raw: String) -> String {
            URLComponents(string: SensitiveDataRedactor.scrubURLString(raw))?
                .host ?? "（无地址）"
        }
        var lines: [String] = []
        lines.append("将新增源 \(newSources.count) 个、订阅 \(newSubs.count) 条、收藏 \(payload.favorites.count) 条、历史 \(payload.history.count) 条（已存在的按 id 跳过，不清空现有数据）。")
        if !newSources.isEmpty {
            let names = newSources.prefix(8).map {
                "\($0.name)（\(host($0.api))）"
            }.joined(separator: "、")
            lines.append("新源：\(names)\(newSources.count > 8 ? " 等" : "")。源可执行脚本代码，只恢复你信任的备份。")
        }
        if !newSubs.isEmpty {
            let hosts = newSubs.prefix(5).map { host($0.url) }
                .joined(separator: "、")
            lines.append("新订阅地址：\(hosts)。")
        }
        let incoming = payload.settings
        func change(_ label: String, _ new: String, _ old: String) {
            let scrubbed = SensitiveDataRedactor.scrubURLString(new)
            if scrubbed != SensitiveDataRedactor.scrubURLString(old) {
                lines.append("\(label)将改为：\(scrubbed.isEmpty ? "（空）" : scrubbed)")
            }
        }
        change("WebDAV 地址", incoming.webdavURL, local.webdavURL)
        change("AI 接口地址", incoming.aiBaseURL, local.aiBaseURL)
        change("更新 feed 地址", incoming.updateFeedURL, local.updateFeedURL)
        lines.append("密码/API Key 不随备份导入，保留本机原值；服务地址变更时对应本机凭据会被清除。")
        return lines.joined(separator: "\n")
    }

    /// 恢复：合并导入（按 id 去重，备份优先），不清空现有数据。
    @MainActor
    static func restore(_ payload: BackupPayload, into store: AppStore) -> String {
        var addedSources = 0
        var addedSubscriptions = 0
        var addedFavorites = 0
        var addedHistory = 0
        var cleared: [String] = []
        // performBatch：全部导入合并为一次落盘。
        store.performBatch {
            // 备份内若有存量重复 UUID 先迁移重分配，否则第二行
            // 会被下面按 id 去重跳过、永远恢复不进来；同时按内容
            // 身份去重，避免重复导入同一份旧备份反复追加副本。
            let payloadSources = SourceIdentityMigration.normalize(
                sources: payload.sources, currentId: nil).sources
            struct SourceContentKey: Hashable {
                let subscriptionId: UUID?
                let siteKey: String?
                let name: String
                let api: String
                let ext: String?
                let kind: SourceKind
                init(_ s: SourceConfig) {
                    subscriptionId = s.subscriptionId
                    siteKey = s.siteKey
                    name = s.name
                    api = s.api
                    ext = s.ext
                    kind = s.kind
                }
            }
            var existingContentKeys = Set(store.sources.map(SourceContentKey.init))
            for source in payloadSources
            where store.source(byId: source.id) == nil {
                let contentKey = SourceContentKey(source)
                if existingContentKeys.insert(contentKey).inserted {
                    store.addSource(source); addedSources += 1
                }
            }
            // 订阅必须一并恢复，否则源的 subscriptionId 成孤儿、无法刷新/删除订阅。
            for subscription in payload.subscriptions
            where store.subscription(byId: subscription.id) == nil {
                store.importSubscription(subscription); addedSubscriptions += 1
            }
            let existingFavKeys = Set(store.favorites.map { "\($0.sourceId)|\($0.item.id)" })
            for favorite in payload.favorites
            where !existingFavKeys.contains("\(favorite.sourceId)|\(favorite.item.id)") {
                store.importFavorite(favorite); addedFavorites += 1
            }
            let existingHistoryKeys = Set(store.history.map { "\($0.sourceId)|\($0.item.id)" })
            for record in payload.history
            where !existingHistoryKeys.contains("\(record.sourceId)|\(record.item.id)") {
                store.importHistory(record); addedHistory += 1
            }
            let merge = mergedSettings(incoming: payload.settings, local: store.settings)
            cleared = merge.cleared
            store.saveSettings(merge.settings)
        }
        AppLogger.shared.log("BACKUP", "恢复完成 sources=+\(addedSources) favorites=+\(addedFavorites) history=+\(addedHistory) cleared=\(cleared.count)")
        var message = "恢复完成：新增源 \(addedSources) 个、订阅 \(addedSubscriptions) 条、收藏 \(addedFavorites) 条、历史 \(addedHistory) 条，设置已应用（密码/Key 不随备份导入，保留本机原值）。"
        if !cleared.isEmpty {
            message += "\n因备份中的服务地址与本机不同，已清除\(cleared.joined(separator: "、"))，请重新填写后再同步/调用。"
        }
        return message
    }

    // MARK: - WebDAV 同步

    enum WebDAVSecurity: Equatable {
        case secure
        /// http + 局域网地址：需用户二次确认后才可继续。
        case insecureLAN(host: String)
        /// http + 公网地址：直接拒绝。
        case insecurePublic(host: String)
        case invalid
    }

    static func webDAVSecurity(urlString: String) -> WebDAVSecurity {
        let base = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return .invalid
        }
        switch scheme {
        case "https":
            return .secure
        case "http":
            return isLANHost(host) ? .insecureLAN(host: host) : .insecurePublic(host: host)
        default:
            return .invalid
        }
    }

    /// 局域网/本机地址判定：localhost、.local、单标签内网名、私有网段、
    /// 链路本地、CGNAT（Tailscale 等组网）、IPv6 本机/链路本地/ULA。
    static func isLANHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".local") || !host.contains(".") {
            return true
        }
        if host.contains(":") { // IPv6
            return host == "::1" || host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb")
                || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254):
            return true
        case (172, 16...31), (100, 64...127):
            return true
        default:
            return false
        }
    }

    /// 校验并构造 WebDAV 备份文件 URL。https 直接通过；http 仅局域网且
    /// allowInsecureLAN（用户二次确认）时通过，公网 http 一律拒绝，
    /// 避免 Basic 密码与备份内容明文上网。
    static func validatedWebDAVFileURL(urlString: String,
                                       allowInsecureLAN: Bool) throws -> URL {
        let base = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        switch webDAVSecurity(urlString: base) {
        case .invalid:
            throw BackupError.message("请先填写 WebDAV 地址（如坚果云 https://dav.jianguoyun.com/dav/MarcoMovie/）")
        case .insecurePublic(let host):
            throw BackupError.message("WebDAV 地址 \(host) 使用 http 明文，账号密码与备份会明文传输，已拒绝。请改用 https 地址。")
        case .insecureLAN(let host) where !allowInsecureLAN:
            throw BackupError.message("WebDAV 地址 \(host) 为局域网 http 明文，需确认后才能继续。")
        case .secure, .insecureLAN:
            break
        }
        guard var components = URLComponents(string: base) else {
            throw BackupError.message("WebDAV 地址不合法，请检查后重试。")
        }
        // 地址里嵌的 userinfo 不带出（凭据只走 Authorization 头）。
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        if !components.path.hasSuffix("/") { components.path += "/" }
        components.path += "marcomovie-backup.json"
        guard let url = components.url else {
            throw BackupError.message("WebDAV 地址不合法，请检查后重试。")
        }
        return url
    }

    private static func webdavRequest(settings: AppSettings, method: String,
                                      allowInsecureLAN: Bool) throws -> URLRequest {
        let url = try validatedWebDAVFileURL(urlString: settings.webdavURL,
                                             allowInsecureLAN: allowInsecureLAN)
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credential = "\(settings.webdavUsername):\(settings.webdavPassword)"
        if let data = credential.data(using: .utf8) {
            request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// 重定向裁决（纯函数）：https 绝不降级 http；局域网 http
    /// 只许跳局域网 http；跨 host 时 Authorization 必须剥离
    /// （Foundation 默认可能带过去，Basic 凭据不能给新 host）。
    /// 返回 nil 表示拒绝该重定向（以 3xx 响应收尾、按失败处理）。
    static func redirectRequest(from original: URL?,
                                to proposed: URLRequest,
                                allowInsecureLAN: Bool) -> URLRequest? {
        guard let target = proposed.url,
              let scheme = target.scheme?.lowercased(),
              let host = target.host, !host.isEmpty else { return nil }
        let fromScheme = original?.scheme?.lowercased()
        switch (fromScheme, scheme) {
        case ("https", "https"):
            break
        case ("http", "https"):
            break // 升级放行
        case ("http", "http") where allowInsecureLAN && isLANHost(host):
            break
        default:
            return nil // https->http 降级 / LAN->公网 / 非 http(s)
        }
        var request = proposed
        if original?.host?.lowercased() != host.lowercased() {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// WebDAV 专用 session：重定向逐跳过 redirectRequest 裁决，
    /// 不用 URLSession.shared 的默认跟随（降级/跨 host 带凭据）。
    private static func webDAVSession(allowInsecureLAN: Bool)
        -> (URLSession, WebDAVRedirectGuard) {
        let guardDelegate = WebDAVRedirectGuard(
            allowInsecureLAN: allowInsecureLAN)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config,
                                 delegate: guardDelegate,
                                 delegateQueue: nil)
        return (session, guardDelegate)
    }

    static func uploadToWebDAV(store: AppStore, allowInsecureLAN: Bool = false) async throws {
        var request = try webdavRequest(settings: store.settings, method: "PUT",
                                        allowInsecureLAN: allowInsecureLAN)
        request.httpBody = try encode(makePayload(store: store))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (session, _) = webDAVSession(allowInsecureLAN: allowInsecureLAN)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw BackupError.message("WebDAV 上传失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)），请检查地址与应用密码。")
        }
        AppLogger.shared.log("BACKUP", "WebDAV 上传成功")
    }

    static func downloadFromWebDAV(store: AppStore, allowInsecureLAN: Bool = false) async throws -> BackupPayload {
        let request = try webdavRequest(settings: store.settings, method: "GET",
                                        allowInsecureLAN: allowInsecureLAN)
        let (session, _) = webDAVSession(allowInsecureLAN: allowInsecureLAN)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackupError.message("WebDAV 下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)），云端可能还没有备份。")
        }
        return try decode(data)
    }
}

/// WebDAV 重定向守卫 delegate：逐跳裁决，拒绝降级/跨域带凭据。
final class WebDAVRedirectGuard: NSObject, URLSessionTaskDelegate {
    let allowInsecureLAN: Bool
    init(allowInsecureLAN: Bool) { self.allowInsecureLAN = allowInsecureLAN }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(BackupManager.redirectRequest(
            from: task.originalRequest?.url ?? response.url,
            to: request, allowInsecureLAN: allowInsecureLAN))
    }
}

enum BackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// 设置页「备份与同步」区块。
struct BackupSection: View {
    @EnvironmentObject private var store: AppStore
    @State private var exportURL: URL? = nil
    @State private var isImporting = false
    @State private var isWorking = false
    @State private var notice: String? = nil
    @State private var errorMessage: String? = nil
    /// 待确认的外发动作（导出文件 / 上传 WebDAV）：先弹脱敏警告确认框。
    @State private var pendingExport: PendingExport? = nil
    /// 局域网 http WebDAV 待二次确认的动作。
    @State private var pendingInsecureWebDAV: PendingWebDAV? = nil
    /// 待确认恢复的备份：先预览（新源/订阅/updateFeed 变更）
    /// 再由用户确认，此前选文件/下载完直接恢复、无预览。
    @State private var pendingRestore: BackupPayload? = nil

    private enum PendingExport { case file, upload }
    private enum PendingWebDAV { case upload, download }

    private static let exportWarning =
        "备份已脱敏：密码、API Key、Authorization/Cookie/token 等凭据不会导出，恢复后需在本机重新填写。\n但备份仍含你的源与订阅地址，请勿公开分享。"

    var body: some View {
        MMFormSection(title: "备份与同步",
                      footer: "备份含源、订阅、收藏、历史与设置，已脱敏（密码/Key/token 不导出）。WebDAV 地址/账号在下方填写（坚果云请用应用密码），须使用 https，局域网 http 需二次确认。") {
            MMActionRow(title: "导出备份文件", systemImage: "square.and.arrow.up") {
                pendingExport = .file
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "从备份文件恢复", systemImage: "square.and.arrow.down") {
                isImporting = true
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "上传到 WebDAV", systemImage: "icloud.and.arrow.up",
                        disabled: isWorking) {
                startWebDAV(.upload)
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "从 WebDAV 恢复", systemImage: "icloud.and.arrow.down",
                        disabled: isWorking) {
                startWebDAV(.download)
            }
            if isWorking {
                MMFormDivider(inset: 56)
                HStack(spacing: 10) {
                    ProgressView()
                    Text("处理中…").foregroundColor(MMDesign.textSecondary)
                }
                .mmFormRow()
            }
        }
        .sheet(item: $exportURL) { url in
            ShareSheet(items: [url])
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                do {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    pendingRestore = try BackupManager.decode(Data(contentsOf: url))
                } catch { errorMessage = "恢复失败：\(error.localizedDescription)" }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .confirmationDialog("导出备份？",
                            isPresented: Binding(get: { pendingExport != nil },
                                                 set: { if !$0 { pendingExport = nil } }),
                            titleVisibility: .visible) {
            Button("导出") {
                let action = pendingExport
                pendingExport = nil
                switch action {
                case .file:
                    do {
                        let url = try BackupManager.exportFile(store: store)
                        // 等确认框关闭动画结束再弹分享面板，避免同帧竞态丢弃 sheet。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            exportURL = url
                        }
                    } catch { errorMessage = error.localizedDescription }
                case .upload:
                    Task { await run {
                        try await BackupManager.uploadToWebDAV(store: store)
                        return "已上传到 WebDAV。"
                    } }
                case nil:
                    break
                }
            }
            Button("取消", role: .cancel) { pendingExport = nil }
        } message: {
            Text(Self.exportWarning)
        }
        .confirmationDialog("局域网 http 明文传输？",
                            isPresented: Binding(get: { pendingInsecureWebDAV != nil },
                                                 set: { if !$0 { pendingInsecureWebDAV = nil } }),
                            titleVisibility: .visible) {
            Button("仍要继续", role: .destructive) {
                let action = pendingInsecureWebDAV
                pendingInsecureWebDAV = nil
                Task { await run {
                    switch action {
                    case .upload:
                        try await BackupManager.uploadToWebDAV(store: store, allowInsecureLAN: true)
                        return "已上传到 WebDAV。"
                    case .download:
                        // 下载后先预览确认，不直接恢复。
                        pendingRestore = try await BackupManager
                            .downloadFromWebDAV(store: store,
                                                allowInsecureLAN: true)
                        return ""
                    case nil:
                        return ""
                    }
                } }
            }
            Button("取消", role: .cancel) { pendingInsecureWebDAV = nil }
        } message: {
            Text("该 WebDAV 地址是局域网 http，账号密码与备份内容将明文传输，同一网络内可被窃听。确认这是你自己的局域网服务再继续。\n" + Self.exportWarning)
        }
        .alert("恢复此备份？",
               isPresented: Binding(get: { pendingRestore != nil },
                                    set: { if !$0 { pendingRestore = nil } })) {
            Button("恢复", role: .destructive) {
                if let payload = pendingRestore {
                    pendingRestore = nil
                    notice = BackupManager.restore(payload, into: store)
                }
            }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: {
            Text(pendingRestore.map {
                BackupManager.restorePreviewText(
                    payload: $0, local: store.settings,
                    existingSourceIds: Set(store.sources.map(\.id)),
                    existingSubscriptionIds: Set(store.subscriptions.map(\.id)))
            } ?? "")
        }
        .alert("备份", isPresented: Binding(get: { notice != nil && !notice!.isEmpty },
                                           set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
        .alert("出错了", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    /// WebDAV 动作入口：https 上传先过脱敏警告确认、恢复直接执行；
    /// 局域网 http 先二次确认；公网 http 直接报错拒绝。
    private func startWebDAV(_ action: PendingWebDAV) {
        switch BackupManager.webDAVSecurity(urlString: store.settings.webdavURL) {
        case .secure:
            if action == .upload {
                pendingExport = .upload
            } else {
                Task { await run {
                    pendingRestore = try await BackupManager
                        .downloadFromWebDAV(store: store)
                    return ""
                } }
            }
        case .insecureLAN:
            pendingInsecureWebDAV = action
        case .insecurePublic(let host):
            errorMessage = "WebDAV 地址 \(host) 使用 http 明文，账号密码与备份会明文传输，已拒绝。请改用 https 地址。"
        case .invalid:
            errorMessage = "请先填写 WebDAV 地址（如坚果云 https://dav.jianguoyun.com/dav/MarcoMovie/）"
        }
    }

    private func run(_ work: () async throws -> String) async {
        isWorking = true
        defer { isWorking = false }
        do { notice = try await work() }
        catch { errorMessage = error.localizedDescription }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
