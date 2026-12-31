import Foundation

/// 源分发索引（index.json）：作者把源包与索引放到 https 静态托管，
/// 用户在「源仓库」填索引地址，勾选后逐个下载、静态预览、确认安装。
///
/// 格式：
/// {
///   "schemaVersion": 1,
///   "name": "我的源仓库",
///   "sources": [
///     {"id": "local.converted.xxx", "name": "示例源", "version": "1.0.0",
///      "packageUrl": "sources/example.json",
///      "updateUrl": "https://example.com/sources/example.json",
///      "description": "…", "kind": "film"}
///   ]
/// }
/// packageUrl 可相对索引地址；索引与包地址只接受 https
/// （与插件自动更新同口径，http 明示拒绝/跳过并警告，不静默）。
struct SourceIndexEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let version: String
    let packageURL: URL
    let updateURL: URL?
    let description: String
    /// film / short-drama / custom-json 等作者标注，可空。
    let kind: String

    var kindDisplayName: String? {
        switch kind {
        case "film", "cms-json": return "影视接口"
        case "short-drama": return "短剧"
        case "custom-json": return "自定义 JSON"
        case "": return nil
        default: return kind
        }
    }
}

struct SourceIndex: Equatable {
    let name: String
    let entries: [SourceIndexEntry]
    /// 被跳过条目的原因（http 包地址、缺字段等），界面明示。
    let warnings: [String]
}

enum SourceIndexError: Error, LocalizedError {
    case invalidIndexURL(String)
    case unsupported(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidIndexURL(let message):
            return "索引地址不合法：\(message)"
        case .unsupported(let message):
            return "索引格式不支持：\(message)"
        case .network(let message):
            return "拉取索引失败：\(message)"
        }
    }
}

/// 已装版本与索引版本的对比状态。
enum SourceIndexUpdateStatus: Equatable {
    case notInstalled
    case upToDate(installed: String)
    case updateAvailable(installed: String, latest: String)
    case installedNewer(installed: String, latest: String)

    var displayText: String {
        switch self {
        case .notInstalled: return "未安装"
        case .upToDate(let installed): return "已安装 \(installed)"
        case .updateAvailable(let installed, let latest):
            return "可更新 \(installed) → \(latest)"
        case .installedNewer(let installed, let latest):
            return "已安装 \(installed)（高于索引 \(latest)）"
        }
    }

    var isUpdateAvailable: Bool {
        if case .updateAvailable = self { return true }
        return false
    }
}

enum SourceIndexParser {
    static let maxIndexBytes = 2 * 1024 * 1024
    static let maxPackageBytes = 8 * 1024 * 1024

    /// 分发链路地址校验（纯逻辑）：仅公网 https，拒绝 http、userinfo 与本机/局域网/保留地址。
    static func isAllowedDistributionURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty,
              !HGPluginMediaPolicy.isPrivateOrLocalHost(host) else {
            return false
        }
        return true
    }

    /// 索引地址校验：只允许公网 https。http 与私网/本机地址明示拒绝。
    static func validatedIndexURL(_ raw: String) throws -> URL {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw SourceIndexError.invalidIndexURL("请输入完整的索引地址")
        }
        guard url.scheme?.lowercased() == "https" else {
            throw SourceIndexError.invalidIndexURL(
                "索引地址必须是 https（http 已拒绝）")
        }
        guard !HGPluginMediaPolicy.isPrivateOrLocalHost(host) else {
            throw SourceIndexError.invalidIndexURL(
                "索引地址不能指向本机或局域网地址")
        }
        return url
    }

    static func parse(data: Data, indexURL: URL) throws -> SourceIndex {
        guard let root = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            throw SourceIndexError.unsupported("索引不是 JSON 对象")
        }
        if let schema = (root["schemaVersion"] as? NSNumber)?.intValue,
           schema != 1 {
            throw SourceIndexError.unsupported(
                "schemaVersion \(schema)（仅支持 1）")
        }
        guard let rawSources = root["sources"] as? [[String: Any]] else {
            throw SourceIndexError.unsupported("索引缺 sources 数组")
        }
        var entries: [SourceIndexEntry] = []
        var warnings: [String] = []
        var seenIDs = Set<String>()
        for (index, raw) in rawSources.enumerated() {
            let label = (raw["name"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "第 \(index + 1) 条"
            guard let id = (raw["id"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty,
                  let name = (raw["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  let packageText = (raw["packageUrl"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !packageText.isEmpty else {
                warnings.append("「\(label)」缺 id / name / packageUrl，已跳过。")
                continue
            }
            guard seenIDs.insert(id).inserted else {
                warnings.append("「\(name)」id 与前面重复，已跳过。")
                continue
            }
            guard let packageURL = resolve(packageText, relativeTo: indexURL) else {
                warnings.append("「\(name)」packageUrl 无法解析，已跳过。")
                continue
            }
            guard packageURL.scheme?.lowercased() == "https" else {
                warnings.append("「\(name)」packageUrl 不是 https，已跳过（分发只接受 https）。")
                continue
            }
            guard isAllowedDistributionURL(packageURL) else {
                warnings.append("「\(name)」packageUrl 指向本机或局域网地址，已跳过。")
                continue
            }
            var updateURL: URL?
            if let updateText = (raw["updateUrl"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !updateText.isEmpty {
                if let resolved = resolve(updateText, relativeTo: indexURL),
                   isAllowedDistributionURL(resolved) {
                    updateURL = resolved
                } else {
                    warnings.append("「\(name)」updateUrl 不是合法公网 https，已忽略该更新地址。")
                }
            }
            entries.append(SourceIndexEntry(
                id: id,
                name: name,
                version: versionText(raw["version"]),
                packageURL: packageURL,
                updateURL: updateURL,
                description: (raw["description"] as? String) ?? "",
                kind: (raw["kind"] as? String) ?? ""))
        }
        let name = (root["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SourceIndex(
            name: (name?.isEmpty == false) ? name! : (indexURL.host ?? "源仓库"),
            entries: entries,
            warnings: warnings)
    }

    /// 相对地址按索引地址解析（同目录/子目录/根路径/协议相对）。
    static func resolve(_ text: String, relativeTo indexURL: URL) -> URL? {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("//") { candidate = "https:" + candidate }
        guard let url = URL(string: candidate, relativeTo: indexURL)?.absoluteURL,
              url.host != nil, url.user == nil, url.password == nil else {
            return nil
        }
        return url
    }

    private static func versionText(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber:
            return number.stringValue
        default:
            return ""
        }
    }

    static func updateStatus(entry: SourceIndexEntry,
                             installedVersion: String?) -> SourceIndexUpdateStatus {
        guard let installedVersion, !installedVersion.isEmpty else {
            return .notInstalled
        }
        switch HGPluginVersion.compare(entry.version, installedVersion) {
        case .orderedDescending:
            return .updateAvailable(installed: installedVersion,
                                    latest: entry.version)
        case .orderedSame:
            return .upToDate(installed: installedVersion)
        case .orderedAscending:
            return .installedNewer(installed: installedVersion,
                                   latest: entry.version)
        }
    }

    /// 有界公网 HTTPS 下载（供索引与源包拉取共用）：
    /// - 入口与每一跳 30x 重定向均校验公网 https（拒绝降级 http 与私网/本机 IP）；
    /// - 跨 host 重定向剥离 Cookie/Authorization；
    /// - 流式检查字节数，超 maxBytes 立即取消任务，防大流先读满内存 OOM。
    static func downloadBoundedHTTPS(
        url: URL,
        maxBytes: Int,
        timeout: TimeInterval = 30,
        headers: [String: String] = ["Accept": "application/json"]
    ) async throws -> (data: Data, statusCode: Int) {
        guard isAllowedDistributionURL(url) else {
            throw SourceIndexError.invalidIndexURL("仅允许公网 https 地址")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(HTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            return try await BoundedHTTPDownloader.download(
                request: request,
                maxBytes: maxBytes,
                requestTimeout: timeout,
                resourceTimeout: max(timeout * 2, 60)
            ) { response, newRequest in
                guard let targetURL = newRequest.url,
                      SourceIndexParser.isAllowedDistributionURL(targetURL) else {
                    return nil
                }
                if let prevURL = response.url {
                    return CloudRedirectPolicy.sanitizedRedirectRequest(newRequest, from: prevURL)
                }
                return newRequest
            }
        } catch BoundedHTTPDownloadError.redirectRejected {
            throw SourceIndexError.network("重定向地址不安全（仅允许公网 https）")
        } catch BoundedHTTPDownloadError.sizeLimitExceeded {
            throw SourceIndexError.network("响应体积超过安全上限，已中止下载")
        }
    }

    /// 拉取并解析索引（fetcher 可注入供单测）。
    static func fetch(indexURLString: String,
                      fetcher: ((URL) async throws -> Data)? = nil)
        async throws -> (index: SourceIndex, indexURL: URL) {
        let indexURL = try validatedIndexURL(indexURLString)
        let fetch = fetcher ?? { url in
            let (data, statusCode) = try await downloadBoundedHTTPS(
                url: url,
                maxBytes: maxIndexBytes,
                headers: ["Accept": "application/json"])
            guard (200...299).contains(statusCode) else {
                throw SourceIndexError.network(
                    PluginImportFetchPolicy.errorText(
                        statusCode: statusCode, body: data))
            }
            return data
        }
        let data: Data
        do {
            data = try await fetch(indexURL)
        } catch let error as SourceIndexError {
            throw error
        } catch {
            throw SourceIndexError.network("请检查索引地址与网络后重试")
        }
        guard data.count <= maxIndexBytes else {
            throw SourceIndexError.network("索引文件过大，已拒绝加载")
        }
        return (try parse(data: data, indexURL: indexURL), indexURL)
    }
}
