import Foundation

// MARK: - 阿里云盘
//
// 扫码：passport.aliyundrive.com 生成二维码 → 轮询 query.do，
// 确认后 bizExt（base64）里含 pds_login_result.refreshToken。
// 文件：auth.aliyundrive.com/v2/account/token 刷新 access_token，
// api.aliyundrive.com/adrive/v3/file/list 浏览，
// /v2/file/get_download_url 取直链（带 Referer 播放）。

enum AliyunPan {
    private static let apiBase = "https://api.aliyundrive.com"

    static func startQRLogin() async throws -> QRLoginSession {
        let url = "https://passport.aliyundrive.com/newlogin/qrcode/generate.do"
            + "?appName=aliyundrive&fromSite=52&appEntrance=web&isMobile=false"
            + "&lang=zh_CN&returnUrl=&bizParams=&_bx-v=2.2.3"
        let resp = try await CloudHTTP.request(url, headers: ["Referer": "https://www.aliyundrive.com/"])
        guard let content = resp.json?.dict("content")?.dict("data"),
              let codeContent = content.str("codeContent"),
              let t = content.int64("t"), let ck = content.str("ck") else {
            throw CloudError.message("阿里云盘二维码生成失败")
        }
        return QRLoginSession(qrContent: codeContent, qrImageURL: nil,
                              context: ["t": String(t), "ck": ck])
    }

    /// 轮询一次。confirmed 时 secrets 含 refreshToken。
    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let resp = try await CloudHTTP.request(
            "https://passport.aliyundrive.com/newlogin/qrcode/query.do?appName=aliyundrive&fromSite=52",
            method: "POST",
            headers: ["Referer": "https://www.aliyundrive.com/"],
            formBody: ["t": session.context["t"] ?? "", "ck": session.context["ck"] ?? ""])
        guard let data = resp.json?.dict("content")?.dict("data") else {
            throw CloudError.message("扫码状态查询失败")
        }
        switch data.str("qrCodeStatus") ?? "" {
        case "NEW":
            return (.waiting, nil)
        case "SCANED":
            return (.scanned, nil)
        case "EXPIRED", "CANCELED":
            return (.expired, nil)
        case "CONFIRMED":
            guard let bizExt = data.str("bizExt"),
                  let decoded = Data(base64Encoded: bizExt),
                  let json = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any],
                  let refresh = json.dict("pds_login_result")?.str("refreshToken") else {
                throw CloudError.message("扫码确认后未拿到 refresh_token，可改用手动粘贴")
            }
            return (.confirmed, ["refreshToken": refresh])
        default:
            return (.waiting, nil)
        }
    }

    /// 用 refresh_token 换 access_token + drive_id（写回 secrets）。
    static func refreshSession(secrets: [String: String]) async throws -> [String: String] {
        guard let refresh = secrets["refreshToken"], !refresh.isEmpty else {
            throw CloudError.notLoggedIn
        }
        let resp = try await CloudHTTP.request(
            "https://auth.aliyundrive.com/v2/account/token", method: "POST",
            jsonBody: ["grant_type": "refresh_token", "refresh_token": refresh])
        guard resp.status == 200, let json = resp.json,
              let access = json.str("access_token") else {
            throw CloudError.notLoggedIn
        }
        var updated = secrets
        updated["accessToken"] = access
        if let newRefresh = json.str("refresh_token") { updated["refreshToken"] = newRefresh }
        if let driveId = json.str("default_drive_id") { updated["driveId"] = driveId }
        if let userName = json.str("user_name") { updated["userName"] = userName }
        return updated
    }

    private static func headers(secrets: [String: String]) -> [String: String] {
        ["Authorization": "Bearer \(secrets["accessToken"] ?? "")",
         "Referer": "https://www.aliyundrive.com/",
         "x-canary": "client=web,app=adrive,version=v4.1.0"]
    }

    /// parentId 为空 = 根目录 "root"。
    static func browse(account: CloudAccount, parentId: String?)
        async throws -> (items: [CloudItem], updatedSecrets: [String: String]?) {
        var secrets = account.secrets
        var updated: [String: String]?
        if secrets["accessToken"] == nil || secrets["driveId"] == nil {
            secrets = try await refreshSession(secrets: secrets)
            updated = secrets
        }
        let resp = try await CloudHTTP.request(
            "\(apiBase)/adrive/v3/file/list", method: "POST", headers: headers(secrets: secrets),
            jsonBody: ["drive_id": secrets["driveId"] ?? "",
                       "parent_file_id": parentId ?? "root",
                       "limit": 200, "order_by": "name", "order_direction": "ASC",
                       "fields": "*", "url_expire_sec": 14400])
        if resp.status == 401 {
            secrets = try await refreshSession(secrets: secrets)
            updated = secrets
            return (try await listOnce(secrets: secrets, parentId: parentId), updated)
        }
        guard resp.status == 200, let json = resp.json else {
            throw CloudError.http(resp.status, resp.json?.str("message") ?? "阿里云盘加载失败")
        }
        return (parseList(json: json), updated)
    }

    private static func listOnce(secrets: [String: String], parentId: String?) async throws -> [CloudItem] {
        let resp = try await CloudHTTP.request(
            "\(apiBase)/adrive/v3/file/list", method: "POST", headers: headers(secrets: secrets),
            jsonBody: ["drive_id": secrets["driveId"] ?? "",
                       "parent_file_id": parentId ?? "root",
                       "limit": 200, "order_by": "name", "order_direction": "ASC", "fields": "*"])
        guard resp.status == 200, let json = resp.json else {
            throw CloudError.http(resp.status, "阿里云盘加载失败")
        }
        return parseList(json: json)
    }

    static func parseList(json: [String: Any]) -> [CloudItem] {
        json.array("items").compactMap { item in
            guard let id = item.str("file_id"), let name = item.str("name") else { return nil }
            return CloudItem(id: id, name: name,
                             isFolder: item.str("type") == "folder",
                             size: item.int64("size"),
                             thumbnailURL: item.str("thumbnail"))
        }
    }

    static func playURL(account: CloudAccount, item: CloudItem)
        async throws -> (result: PlayResult, updatedSecrets: [String: String]?) {
        var secrets = account.secrets
        var updated: [String: String]?
        if secrets["accessToken"] == nil || secrets["driveId"] == nil {
            secrets = try await refreshSession(secrets: secrets)
            updated = secrets
        }
        var resp = try await CloudHTTP.request(
            "\(apiBase)/v2/file/get_download_url", method: "POST", headers: headers(secrets: secrets),
            jsonBody: ["drive_id": secrets["driveId"] ?? "", "file_id": item.id])
        if resp.status == 401 {
            secrets = try await refreshSession(secrets: secrets)
            updated = secrets
            resp = try await CloudHTTP.request(
                "\(apiBase)/v2/file/get_download_url", method: "POST", headers: headers(secrets: secrets),
                jsonBody: ["drive_id": secrets["driveId"] ?? "", "file_id": item.id])
        }
        guard resp.status == 200, let url = resp.json?.str("url") else {
            throw CloudError.http(resp.status, resp.json?.str("message") ?? "获取直链失败")
        }
        return (PlayResult(url: url, headers: [
            "Referer": "https://www.aliyundrive.com/",
            "User-Agent": CloudHTTP.desktopUA,
        ]), updated)
    }
}

// MARK: - 百度网盘
//
// 扫码：passport.baidu.com/v2/api/getqrcode → channel/unicast 长轮询 →
// qrbdusslogin 换 BDUSS/STOKEN Cookie。
// 文件：pan.baidu.com/api/list（需 bdstoken），直链：yunData sign1/sign3
// 计算 sign 后 /api/download?type=dlink。

enum BaiduPan {
    static func startQRLogin() async throws -> QRLoginSession {
        let resp = try await CloudHTTP.request(
            "https://passport.baidu.com/v2/api/getqrcode?lp=pc",
            headers: ["Referer": "https://pan.baidu.com/"])
        guard let json = resp.json, let sign = json.str("sign"),
              let imgurl = json.str("imgurl") else {
            throw CloudError.message("百度网盘二维码生成失败")
        }
        let imageURL = imgurl.hasPrefix("http") ? imgurl : "https://" + imgurl
        return QRLoginSession(qrContent: imageURL, qrImageURL: imageURL,
                              context: ["sign": sign])
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let sign = session.context["sign"] ?? ""
        let resp = try await CloudHTTP.request(
            "https://passport.baidu.com/channel/unicast?channel_id=\(sign)&tpl=netdisk&gid=&callback=",
            headers: ["Referer": "https://pan.baidu.com/"])
        // 响应形如 {"channel_id":"...","errno":0,"v":"{\"status\":0,...}"}
        guard let json = resp.json else { return (.waiting, nil) }
        if json.int("errno") != 0 { return (.expired, nil) }
        guard let vText = json.str("v"),
              let vData = vText.data(using: .utf8),
              let v = (try? JSONSerialization.jsonObject(with: vData)) as? [String: Any] else {
            return (.waiting, nil)
        }
        switch v.int("status") ?? -1 {
        case 0:
            return (.waiting, nil)
        case 1:
            return (.scanned, nil)
        case 2:
            guard let bduss = v.str("bduss") else { throw CloudError.message("扫码确认后未拿到 BDUSS") }
            let login = try await CloudHTTP.request(
                "https://passport.baidu.com/v3/login/main/qrbdusslogin?bduss=\(CloudHTTP.percentEncode(bduss))",
                headers: ["Referer": "https://pan.baidu.com/"])
            var cookie = login.cookieHeader
            if !cookie.contains("BDUSS=") {
                cookie = CloudHTTP.mergeCookies(old: cookie, new: "BDUSS=\(bduss)")
            }
            return (.confirmed, ["cookie": cookie])
        default:
            return (.expired, nil)
        }
    }

    private static func cookie(account: CloudAccount) throws -> String {
        let raw = account.secrets["cookie"] ?? ""
        if raw.isEmpty { throw CloudError.notLoggedIn }
        // 手动粘贴可能只是 BDUSS 值。
        return raw.contains("BDUSS=") ? raw : "BDUSS=\(raw)"
    }

    /// 从网盘首页 yunData 取 bdstoken / sign1 / sign3 / timestamp（内存缓存 20 分钟，避免每次浏览/播放重复下整页 HTML）。
    private static func yunData(cookie: String, forceRefresh: Bool = false) async throws -> [String: String] {
        let cacheKey = cookie
        if !forceRefresh,
           case .fresh(let cached) = LocalCache.shared.lookup(
               namespace: "baidu-yun", key: cacheKey, as: [String: String].self, readDisk: false) {
            return cached
        }
        let resp = try await CloudHTTP.request(
            "https://pan.baidu.com/disk/home",
            headers: ["Cookie": cookie, "Referer": "https://pan.baidu.com/"])
        let html = resp.text
        func field(_ name: String) -> String? {
            // "bdstoken":"xxxx" 或 bdstoken: 'xxxx'
            let patterns = ["\"\(name)\":\"", "\(name):\"\(name == "timestamp" ? "" : "")"]
            for pattern in patterns where !pattern.isEmpty {
                if let range = html.range(of: pattern) {
                    let rest = html[range.upperBound...]
                    if let end = rest.firstIndex(of: "\"") {
                        return String(rest[..<end])
                    }
                }
            }
            return nil
        }
        var result: [String: String] = [:]
        if let value = field("bdstoken") { result["bdstoken"] = value }
        if let value = field("sign1") { result["sign1"] = value }
        if let value = field("sign3") { result["sign3"] = value }
        if let range = html.range(of: "\"timestamp\":") {
            let digits = html[range.upperBound...].prefix { $0.isNumber }
            if !digits.isEmpty { result["timestamp"] = String(digits) }
        }
        if result["bdstoken"] == nil { throw CloudError.notLoggedIn }
        LocalCache.shared.store(result, namespace: "baidu-yun", key: cacheKey,
                                ttl: 1200, staleTTL: 1200, persistToDisk: false)
        return result
    }

    /// parentId 为目录 path，空 = 根 "/"。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        let cookie = try cookie(account: account)
        let dir = parentId ?? "/"
        for attempt in 0..<2 {
            let yun = try await yunData(cookie: cookie, forceRefresh: attempt > 0)
            let url = "https://pan.baidu.com/api/list?dir=\(CloudHTTP.percentEncode(dir))"
                + "&order=name&desc=0&showempty=0&web=1&page=1&num=1000"
                + "&bdstoken=\(yun["bdstoken"] ?? "")&channel=chunlei&app_id=250528&clienttype=0"
            let resp = try await CloudHTTP.request(
                url, headers: ["Cookie": cookie, "Referer": "https://pan.baidu.com/disk/home"])
            guard let json = resp.json else { throw CloudError.http(resp.status, "百度网盘加载失败") }
            if json.int("errno") == 0 {
                return parseList(json: json)
            }
            if attempt == 0 {
                LocalCache.shared.remove(namespace: "baidu-yun", key: cookie)
                continue
            }
            throw CloudError.message("百度网盘加载失败（errno \(json.int("errno") ?? -1)），可能需重新登录")
        }
        throw CloudError.message("百度网盘加载失败")
    }

    static func parseList(json: [String: Any]) -> [CloudItem] {
        json.array("list").compactMap { item in
            guard let name = item.str("server_filename"),
                  let path = item.str("path") else { return nil }
            let thumbs = item.dict("thumbs")
            return CloudItem(id: path, name: name,
                             isFolder: item.int("isdir") == 1,
                             size: item.int64("size"),
                             thumbnailURL: thumbs?.str("url2") ?? thumbs?.str("url1"),
                             playKey: item.str("fs_id") ?? path)
        }
    }

    /// 百度直链签名（yunData sign3 为密钥对 sign1 做 RC4 变体后 base64）。
    static func downloadSign(sign1: String, sign3: String) -> String {
        let key = Array(sign3.utf8)
        let plain = Array(sign1.utf8)
        guard !key.isEmpty else { return "" }
        var box = Array(0...255)
        var j = 0
        for i in 0...255 {
            j = (j + box[i] + Int(key[i % key.count])) % 256
            box.swapAt(i, j)
        }
        var out: [UInt8] = []
        var a = 0, b = 0
        for byte in plain {
            a = (a + 1) % 256
            b = (b + box[a]) % 256
            box.swapAt(a, b)
            out.append(byte ^ UInt8(box[(box[a] + box[b]) % 256]))
        }
        return Data(out).base64EncodedString()
    }

    static func playURL(account: CloudAccount, item: CloudItem) async throws -> PlayResult {
        let cookie = try cookie(account: account)
        for attempt in 0..<2 {
            let yun = try await yunData(cookie: cookie, forceRefresh: attempt > 0)
            guard let sign1 = yun["sign1"], let sign3 = yun["sign3"],
                  let timestamp = yun["timestamp"] else {
                if attempt == 0 {
                    LocalCache.shared.remove(namespace: "baidu-yun", key: cookie)
                    continue
                }
                throw CloudError.message("百度签名参数缺失，请重新登录后再试")
            }
            let sign = downloadSign(sign1: sign1, sign3: sign3)
            let fidlist = CloudHTTP.percentEncode("[\(item.playKey)]")
            let url = "https://pan.baidu.com/api/download?sign=\(CloudHTTP.percentEncode(sign))"
                + "&timestamp=\(timestamp)&fidlist=\(fidlist)&type=dlink&channel=chunlei"
                + "&app_id=250528&clienttype=0&web=1&bdstoken=\(yun["bdstoken"] ?? "")"
            let resp = try await CloudHTTP.request(
                url, headers: ["Cookie": cookie, "Referer": "https://pan.baidu.com/disk/home"])
            if let json = resp.json, json.int("errno") == 0,
               let dlink = json.array("dlink").first?.str("dlink") {
                return PlayResult(url: dlink, headers: [
                    "User-Agent": "netdisk;P2SP;3.0.0.8;netdisk;11.12.3;ANG-AN00;android-android;10.0;JSbridge4.4.0;jointBridge;1.1.0;",
                    "Referer": "https://pan.baidu.com/",
                ])
            }
            if attempt == 0 {
                LocalCache.shared.remove(namespace: "baidu-yun", key: cookie)
                continue
            }
            throw CloudError.message("获取直链失败（errno \(resp.json?.int("errno") ?? -1)）")
        }
        throw CloudError.message("获取直链失败")
    }
}
