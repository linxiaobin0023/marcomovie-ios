import Compression
import Foundation

/// 在线字幕搜索：assrt（射手网）+ OpenSubtitles，均 BYOK（设置页填写，加密落盘）。
///
/// - assrt：GET https://api.assrt.net/v1/sub/search?q=<片名>&token=<token>
///          GET https://api.assrt.net/v1/sub/detail?id=<id>&token=<token>
///          detail 的 filelist 给出文件直链（常见 zip 打包，本地解包取字幕文件）。
/// - OpenSubtitles：GET https://api.opensubtitles.com/api/v1/subtitles?query=&languages=zh-cn,zh-tw,en
///          头 Api-Key + User-Agent「MarcoMovie v1.0」；下载需账号登录换 JWT：
///          POST /login → POST /download {file_id} → link 直链。
enum OnlineSubtitleError: Error, LocalizedError {
    case notConfigured(String)
    case noUsableFile(String)
    case http(String, Int, String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let provider):
            return "未配置 \(provider)（设置 → 弹幕与字幕）"
        case .noUsableFile(let name):
            return "「\(name)」没有可直接加载的字幕文件（可能是 rar 打包）"
        case .http(let provider, let code, let body):
            return "\(provider) HTTP \(code)：\(body.prefix(120))"
        }
    }
}

struct SubtitleSearchHit: Identifiable, Equatable {
    enum Provider: String { case assrt = "assrt", openSubtitles = "OpenSubtitles" }
    let id: String
    let provider: Provider
    let title: String
    let language: String
    /// assrt: 字幕 id；OpenSubtitles: file_id。
    let downloadId: String
}

enum OnlineSubtitleService {
    static var assrtConfigured: Bool {
        !AppStore.shared.settings.assrtToken.trimmingCharacters(in: .whitespaces).isEmpty
    }
    static var openSubtitlesConfigured: Bool {
        !AppStore.shared.settings.openSubtitlesApiKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 双源并发搜索（已配置的源才查），单源失败不影响另一源。
    static func search(keyword: String) async -> [SubtitleSearchHit] {
        async let assrt: [SubtitleSearchHit] = (try? await searchAssrt(keyword: keyword)) ?? []
        async let opensub: [SubtitleSearchHit] = (try? await searchOpenSubtitles(keyword: keyword)) ?? []
        return await assrt + opensub
    }

    /// 下载并返回 (字幕数据, 文件名)，供 SubtitleParser 解析。
    static func download(_ hit: SubtitleSearchHit) async throws -> (data: Data, fileName: String) {
        switch hit.provider {
        case .assrt: return try await downloadAssrt(hit)
        case .openSubtitles: return try await downloadOpenSubtitles(hit)
        }
    }

    // MARK: - assrt

    static func searchAssrt(keyword: String) async throws -> [SubtitleSearchHit] {
        let token = AppStore.shared.settings.assrtToken.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { throw OnlineSubtitleError.notConfigured("assrt Token") }
        var components = URLComponents(string: "https://api.assrt.net/v1/sub/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "cnt", value: "15"),
        ]
        let data = try await HTTPClient.shared.getData(url: components.url!)
        return parseAssrtSearch(data)
    }

    static func parseAssrtSearch(_ data: Data) -> [SubtitleSearchHit] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = obj["sub"] as? [String: Any],
              let subs = sub["subs"] as? [[String: Any]] else { return [] }
        return subs.compactMap { row in
            guard let id = row["id"] as? Int else { return nil }
            let title = (row["native_name"] as? String)
                ?? (row["videoname"] as? String) ?? "字幕 \(id)"
            let lang = ((row["lang"] as? [String: Any])?["desc"] as? String) ?? ""
            return SubtitleSearchHit(id: "assrt-\(id)", provider: .assrt,
                                     title: title, language: lang,
                                     downloadId: String(id))
        }
    }

    private static func downloadAssrt(_ hit: SubtitleSearchHit) async throws -> (Data, String) {
        let token = AppStore.shared.settings.assrtToken.trimmingCharacters(in: .whitespaces)
        var components = URLComponents(string: "https://api.assrt.net/v1/sub/detail")!
        components.queryItems = [
            URLQueryItem(name: "id", value: hit.downloadId),
            URLQueryItem(name: "token", value: token),
        ]
        let data = try await HTTPClient.shared.getData(url: components.url!)
        let files = parseAssrtDetail(data)
        // 优先可直接解析的单文件，其次 zip 包。
        let usable = files.first { isSubtitleFile($0.name) }
            ?? files.first { $0.name.lowercased().hasSuffix(".zip") }
        guard let file = usable, let url = URL(string: file.url) else {
            throw OnlineSubtitleError.noUsableFile(hit.title)
        }
        let payload = try await HTTPClient.shared.getData(url: url)
        if file.name.lowercased().hasSuffix(".zip") {
            guard let extracted = ZipExtractor.extractSubtitle(from: payload) else {
                throw OnlineSubtitleError.noUsableFile(hit.title)
            }
            return extracted
        }
        return (payload, file.name)
    }

    static func parseAssrtDetail(_ data: Data) -> [(name: String, url: String)] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = obj["sub"] as? [String: Any],
              let subs = sub["subs"] as? [[String: Any]],
              let first = subs.first else { return [] }
        if let filelist = first["filelist"] as? [[String: Any]], !filelist.isEmpty {
            return filelist.compactMap { row in
                guard let name = row["f"] as? String, let url = row["url"] as? String
                else { return nil }
                return (name, url)
            }
        }
        if let url = first["url"] as? String {
            return [((url as NSString).lastPathComponent, url)]
        }
        return []
    }

    // MARK: - OpenSubtitles

    private static func openSubtitlesHeaders(token: String? = nil) -> [String: String] {
        var headers = [
            "Api-Key": AppStore.shared.settings.openSubtitlesApiKey
                .trimmingCharacters(in: .whitespaces),
            "User-Agent": "MarcoMovie v1.0",
            "Content-Type": "application/json",
            "Accept": "application/json",
        ]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        return headers
    }

    static func searchOpenSubtitles(keyword: String) async throws -> [SubtitleSearchHit] {
        guard openSubtitlesConfigured else {
            throw OnlineSubtitleError.notConfigured("OpenSubtitles API Key")
        }
        var components = URLComponents(string: "https://api.opensubtitles.com/api/v1/subtitles")!
        components.queryItems = [
            URLQueryItem(name: "query", value: keyword),
            URLQueryItem(name: "languages", value: "zh-cn,zh-tw,en"),
            URLQueryItem(name: "order_by", value: "download_count"),
            URLQueryItem(name: "order_direction", value: "desc"),
        ]
        let data = try await HTTPClient.shared.getData(url: components.url!,
                                                       headers: openSubtitlesHeaders())
        return parseOpenSubtitlesSearch(data)
    }

    static func parseOpenSubtitlesSearch(_ data: Data) -> [SubtitleSearchHit] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let attrs = row["attributes"] as? [String: Any],
                  let files = attrs["files"] as? [[String: Any]],
                  let file = files.first,
                  let fileId = file["file_id"] as? Int else { return nil }
            let title = (attrs["release"] as? String)
                ?? (file["file_name"] as? String) ?? "字幕 \(fileId)"
            let language = attrs["language"] as? String ?? ""
            return SubtitleSearchHit(id: "os-\(fileId)", provider: .openSubtitles,
                                     title: title, language: language,
                                     downloadId: String(fileId))
        }
    }

    private static func downloadOpenSubtitles(_ hit: SubtitleSearchHit) async throws -> (Data, String) {
        guard openSubtitlesConfigured else {
            throw OnlineSubtitleError.notConfigured("OpenSubtitles API Key")
        }
        let settings = AppStore.shared.settings
        var token: String?
        var base = "https://api.opensubtitles.com/api/v1"
        let username = settings.openSubtitlesUsername.trimmingCharacters(in: .whitespaces)
        if !username.isEmpty && !settings.openSubtitlesPassword.isEmpty {
            let loginBody = try JSONSerialization.data(
                withJSONObject: ["username": username, "password": settings.openSubtitlesPassword])
            let loginData = try await postJSON(url: "\(base)/login", body: loginBody,
                                               headers: openSubtitlesHeaders())
            if let obj = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any] {
                token = obj["token"] as? String
                if let host = obj["base_url"] as? String, !host.isEmpty {
                    base = "https://\(host)/api/v1"
                }
            }
        }
        guard let fileId = Int(hit.downloadId) else {
            throw OnlineSubtitleError.noUsableFile(hit.title)
        }
        let body = try JSONSerialization.data(withJSONObject: ["file_id": fileId])
        let data = try await postJSON(url: "\(base)/download", body: body,
                                      headers: openSubtitlesHeaders(token: token))
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = obj["link"] as? String, let url = URL(string: link) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw OnlineSubtitleError.http("OpenSubtitles", 0, message ?? "未返回下载链接（下载需登录账号）")
        }
        let fileName = obj["file_name"] as? String ?? "subtitle.srt"
        let payload = try await HTTPClient.shared.getData(url: url)
        return (payload, fileName)
    }

    private static func postJSON(url: String, body: Data, headers: [String: String]) async throws -> Data {
        guard let parsed = URL(string: url) else {
            throw OnlineSubtitleError.http("OpenSubtitles", 0, "URL 无效")
        }
        var request = URLRequest(url: parsed)
        request.httpMethod = "POST"
        request.httpBody = body
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OnlineSubtitleError.http("OpenSubtitles", http.statusCode,
                                           String(decoding: data, as: UTF8.self))
        }
        return data
    }

    static func isSubtitleFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".srt") || lower.hasSuffix(".ass")
            || lower.hasSuffix(".ssa") || lower.hasSuffix(".vtt")
    }
}

/// 极简 ZIP 读取：定位中央目录，取第一个字幕条目，
/// 支持 stored(0) 与 deflate(8，Compression 框架 raw 解压)。
enum ZipExtractor {
    static func extractSubtitle(from data: Data) -> (data: Data, fileName: String)? {
        let bytes = [UInt8](data)
        guard bytes.count > 22 else { return nil }
        // 找 EOCD（从尾部回扫签名 0x06054b50）
        var eocd = -1
        var i = bytes.count - 22
        while i >= 0 {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                eocd = i; break
            }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }
        let entryCount = u16(eocd + 10)
        var cursor = u32(eocd + 16) // 中央目录偏移
        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else { return nil }
            let method = u16(cursor + 10)
            let compressedSize = u32(cursor + 20)
            let uncompressedSize = u32(cursor + 24)
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let localOffset = u32(cursor + 42)
            let nameStart = cursor + 46
            guard nameStart + nameLength <= bytes.count else { return nil }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            cursor = nameStart + nameLength + extraLength + commentLength
            guard OnlineSubtitleService.isSubtitleFile(name) else { continue }
            // 本地头：跳过 name/extra 到数据区
            guard localOffset + 30 <= bytes.count,
                  bytes[localOffset] == 0x50, bytes[localOffset + 1] == 0x4B else { continue }
            let localNameLength = u16(localOffset + 26)
            let localExtraLength = u16(localOffset + 28)
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else { continue }
            let payload = Data(bytes[dataStart..<(dataStart + compressedSize)])
            let fileName = (name as NSString).lastPathComponent
            if method == 0 {
                return (payload, fileName)
            }
            if method == 8, let inflated = inflate(payload, expectedSize: uncompressedSize) {
                return (inflated, fileName)
            }
        }
        return nil
    }

    private static let maxInflatedBytes = 32 * 1024 * 1024

    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize >= 0, expectedSize <= maxInflatedBytes else { return nil }
        let capacity = min(max(expectedSize, data.count * 4, 65_536), maxInflatedBytes)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, capacity, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written <= maxInflatedBytes else { return nil }
        output.count = written
        return output
    }
}
