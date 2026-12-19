import Foundation

/// Emby / Jellyfin / AList 媒体库客户端。
///
/// Emby 与 Jellyfin API 同源：AuthenticateByName 拿 AccessToken，
/// /Users/{id}/Views 与 /Users/{id}/Items 浏览，
/// /Videos/{id}/stream?static=true 直链播放（原画直出，不转码）。
/// AList：/api/auth/login 拿 token，/api/fs/list 浏览，/api/fs/get 取 raw_url。
enum MediaServerClient {

    static func normalizeBase(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.hasPrefix("http://"), !base.hasPrefix("https://") {
            base = "http://" + base
        }
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    // MARK: 登录

    /// 返回更新后的 secrets（token/userId）。密码不落盘，只存 token。
    static func login(kind: CloudProviderKind, serverURL: String,
                      username: String, password: String) async throws -> [String: String] {
        let base = normalizeBase(serverURL)
        switch kind {
        case .emby, .jellyfin:
            let authHeader = "MediaBrowser Client=\"MarcoMovie\", Device=\"iPhone\", DeviceId=\"marcomovie-ios\", Version=\"1.0\""
            let resp = try await CloudHTTP.request(
                "\(base)/Users/AuthenticateByName", method: "POST",
                headers: ["X-Emby-Authorization": authHeader, "Authorization": authHeader],
                jsonBody: ["Username": username, "Pw": password])
            guard resp.status == 200, let json = resp.json,
                  let token = json.str("AccessToken") else {
                throw CloudError.http(resp.status, "登录失败，请检查地址与账号密码")
            }
            let userId = json.dict("User")?.str("Id") ?? ""
            return ["token": token, "userId": userId]
        case .alist:
            if username.isEmpty {
                // 游客模式：直接试列根目录验证可达。
                _ = try await alistList(base: base, token: "", path: "/")
                return ["token": ""]
            }
            let resp = try await CloudHTTP.request(
                "\(base)/api/auth/login", method: "POST",
                jsonBody: ["username": username, "password": password])
            guard let json = resp.json, json.int("code") == 200,
                  let token = json.dict("data")?.str("token") else {
                throw CloudError.message(resp.json?.str("message") ?? "AList 登录失败")
            }
            return ["token": token]
        default:
            throw CloudError.message("该类型不支持账号密码登录")
        }
    }

    // MARK: 浏览

    /// parentId 为空 = 根（媒体库列表 / AList 根目录）。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        let base = normalizeBase(account.serverURL)
        switch account.kind {
        case .emby, .jellyfin:
            return try await embyBrowse(base: base, account: account, parentId: parentId)
        case .alist:
            return try await alistList(base: base, token: account.secrets["token"] ?? "",
                                       path: parentId ?? "/")
        default:
            throw CloudError.message("该类型不是媒体库")
        }
    }

    private static func embyHeaders(account: CloudAccount) -> [String: String] {
        let token = account.secrets["token"] ?? ""
        let auth = "MediaBrowser Client=\"MarcoMovie\", Device=\"iPhone\", DeviceId=\"marcomovie-ios\", Version=\"1.0\", Token=\"\(token)\""
        return ["X-Emby-Authorization": auth, "Authorization": auth, "X-Emby-Token": token]
    }

    private static func embyBrowse(base: String, account: CloudAccount,
                                   parentId: String?) async throws -> [CloudItem] {
        let userId = account.secrets["userId"] ?? ""
        let token = account.secrets["token"] ?? ""
        let url: String
        if let parentId, !parentId.isEmpty {
            url = "\(base)/Users/\(userId)/Items?ParentId=\(CloudHTTP.percentEncode(parentId))"
                + "&SortBy=SortName&SortOrder=Ascending&Fields=PrimaryImageAspectRatio,MediaSources"
                + "&Recursive=false&Limit=500"
        } else {
            url = "\(base)/Users/\(userId)/Views"
        }
        let resp = try await CloudHTTP.request(url, headers: embyHeaders(account: account))
        if resp.status == 401 { throw CloudError.notLoggedIn }
        guard resp.status == 200, let json = resp.json else {
            throw CloudError.http(resp.status, "媒体库加载失败")
        }
        return parseEmbyItems(json: json, base: base, token: token)
    }

    /// 纯解析（单测覆盖）：Items 数组 → CloudItem。
    static func parseEmbyItems(json: [String: Any], base: String, token: String) -> [CloudItem] {
        json.array("Items").compactMap { item in
            guard let id = item.str("Id"), let name = item.str("Name") else { return nil }
            let type = item.str("Type") ?? ""
            let isFolder = item.bool("IsFolder")
                || ["CollectionFolder", "Series", "Season", "BoxSet", "Folder"].contains(type)
            let thumb = "\(base)/Items/\(id)/Images/Primary?maxHeight=450&api_key=\(token)"
            let size = item.array("MediaSources").first?.int64("Size")
            return CloudItem(id: id, name: name, isFolder: isFolder, size: size,
                             thumbnailURL: thumb, mediaType: type)
        }
    }

    private static func alistList(base: String, token: String, path: String) async throws -> [CloudItem] {
        var headers: [String: String] = [:]
        if !token.isEmpty { headers["Authorization"] = token }
        let resp = try await CloudHTTP.request(
            "\(base)/api/fs/list", method: "POST", headers: headers,
            jsonBody: ["path": path, "password": "", "page": 1, "per_page": 0, "refresh": false])
        guard let json = resp.json else { throw CloudError.http(resp.status, "AList 加载失败") }
        if json.int("code") == 401 { throw CloudError.notLoggedIn }
        guard json.int("code") == 200 else {
            throw CloudError.message(json.str("message") ?? "AList 加载失败")
        }
        return parseAListItems(json: json, parentPath: path)
    }

    /// 纯解析（单测覆盖）：data.content → CloudItem，id 为完整路径。
    static func parseAListItems(json: [String: Any], parentPath: String) -> [CloudItem] {
        let parent = parentPath.hasSuffix("/") ? String(parentPath.dropLast()) : parentPath
        return (json.dict("data")?.array("content") ?? []).compactMap { item in
            guard let name = item.str("name") else { return nil }
            let path = parent + "/" + name
            return CloudItem(id: path, name: name, isFolder: item.bool("is_dir"),
                             size: item.int64("size"), thumbnailURL: item.str("thumb"),
                             playKey: path)
        }
    }

    // MARK: 播放直链

    static func playURL(account: CloudAccount, item: CloudItem) async throws -> PlayResult {
        let base = normalizeBase(account.serverURL)
        switch account.kind {
        case .emby, .jellyfin:
            let token = account.secrets["token"] ?? ""
            // static=true 原画直出；mkv 等由播放器自动切 mpv。
            let url = "\(base)/Videos/\(item.id)/stream?static=true&api_key=\(token)"
            return PlayResult(url: url, headers: ["User-Agent": CloudHTTP.desktopUA])
        case .alist:
            var headers: [String: String] = [:]
            if let token = account.secrets["token"], !token.isEmpty {
                headers["Authorization"] = token
            }
            let resp = try await CloudHTTP.request(
                "\(base)/api/fs/get", method: "POST", headers: headers,
                jsonBody: ["path": item.playKey, "password": ""])
            guard let json = resp.json, json.int("code") == 200,
                  let raw = json.dict("data")?.str("raw_url"), !raw.isEmpty else {
                throw CloudError.message(resp.json?.str("message") ?? "获取直链失败")
            }
            return PlayResult(url: raw, headers: ["User-Agent": CloudHTTP.desktopUA])
        default:
            throw CloudError.message("该类型不是媒体库")
        }
    }
}
