import Foundation

// MARK: - 夸克网盘
//
// 扫码：uop.quark.cn getTokenForQrcodeLogin → 二维码
// https://su.quark.cn/4_eMHBJ?token=… → getServiceTicketByQrcodeToken
// 轮询（status 2000000 成功）→ pan.quark.cn/account/info?st= 换 Cookie。
// 文件：drive-pc.quark.cn/1/clouddrive/file/sort 浏览，
// /file/download 取直链（播放需带 Cookie + Referer）。

enum QuarkPan {
    private static let apiBase = "https://drive-pc.quark.cn/1/clouddrive"
    private static let commonQuery = "pr=ucpro&fr=pc&uc_param_str="

    static func startQRLogin() async throws -> QRLoginSession {
        let url = "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin"
            + "?client_id=532&v=1.2&request_id=\(UUID().uuidString)"
        let resp = try await CloudHTTP.request(url, headers: ["Referer": "https://pan.quark.cn/"])
        guard let token = resp.json?.dict("data")?.dict("members")?.str("token") else {
            throw CloudError.message("夸克二维码生成失败")
        }
        return QRLoginSession(qrContent: "https://su.quark.cn/4_eMHBJ?token=\(token)",
                              qrImageURL: nil, context: ["token": token])
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let token = session.context["token"] ?? ""
        let url = "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken"
            + "?client_id=532&v=1.2&token=\(token)&request_id=\(UUID().uuidString)"
        let resp = try await CloudHTTP.request(url, headers: ["Referer": "https://pan.quark.cn/"])
        guard let json = resp.json else { return (.waiting, nil) }
        let status = json.int("status") ?? 0
        if status == 2000000,
           let ticket = json.dict("data")?.dict("members")?.str("service_ticket") {
            let info = try await CloudHTTP.request(
                "https://pan.quark.cn/account/info?st=\(CloudHTTP.percentEncode(ticket))&lw=scan",
                headers: ["Referer": "https://pan.quark.cn/"])
            let cookie = info.cookieHeader
            guard cookie.contains("__pus") || cookie.contains("__kp") || !cookie.isEmpty else {
                throw CloudError.message("扫码确认后未拿到 Cookie，可改用手动粘贴")
            }
            return (.confirmed, ["cookie": cookie])
        }
        // 50004001 等待扫码 / 50004002 已扫码待确认 / 50004003 过期（以实测为准，兜底 waiting）
        switch status {
        case 50004002: return (.scanned, nil)
        case 50004003, 50004004: return (.expired, nil)
        default: return (.waiting, nil)
        }
    }

    private static func cookie(account: CloudAccount) throws -> String {
        let cookie = account.secrets["cookie"] ?? ""
        if cookie.isEmpty { throw CloudError.notLoggedIn }
        return cookie
    }

    private static func headers(cookie: String) -> [String: String] {
        ["Cookie": cookie, "Referer": "https://pan.quark.cn/"]
    }

    /// parentId 为 pdir_fid，空 = 根 "0"。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        let cookie = try cookie(account: account)
        let url = "\(apiBase)/file/sort?\(commonQuery)&pdir_fid=\(parentId ?? "0")"
            + "&_page=1&_size=200&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,file_name:asc"
        let resp = try await CloudHTTP.request(url, headers: headers(cookie: cookie))
        guard let json = resp.json else { throw CloudError.http(resp.status, "夸克加载失败") }
        if json.int("code") != 0 {
            if json.int("code") == 31001 || resp.status == 401 { throw CloudError.notLoggedIn }
            throw CloudError.message(json.str("message") ?? "夸克加载失败")
        }
        return parseList(json: json)
    }

    static func parseList(json: [String: Any]) -> [CloudItem] {
        (json.dict("data")?.array("list") ?? []).compactMap { item in
            guard let fid = item.str("fid"), let name = item.str("file_name") else { return nil }
            return CloudItem(id: fid, name: name,
                             isFolder: item.bool("dir"),
                             size: item.int64("size"),
                             thumbnailURL: item.str("thumbnail") ?? item.str("preview_url"))
        }
    }

    static func playURL(account: CloudAccount, item: CloudItem) async throws -> PlayResult {
        let cookie = try cookie(account: account)
        let resp = try await CloudHTTP.request(
            "\(apiBase)/file/download?\(commonQuery)", method: "POST",
            headers: headers(cookie: cookie),
            jsonBody: ["fids": [item.id]])
        guard let json = resp.json, json.int("code") == 0,
              let url = json.array("data").first?.str("download_url") else {
            throw CloudError.message(resp.json?.str("message") ?? "获取直链失败")
        }
        return PlayResult(url: url, headers: [
            "Cookie": cookie,
            "Referer": "https://pan.quark.cn/",
            "User-Agent": CloudHTTP.desktopUA,
        ])
    }
}

// MARK: - 115 网盘
//
// 扫码：qrcodeapi.115.com/api/1.0/web/1.0/token/ 拿 uid/time/sign，
// 二维码 https://115.com/scan/dg-{uid}，/get/status/ 轮询
// （0 等待 / 1 已扫 / 2 确认 / -1 过期 / -2 取消），确认后
// passportapi.115.com/app/1.0/web/1.0/login/qrcode/ 换 Cookie。
// 文件：webapi.115.com/files 浏览（cid），/files/download?pickcode= 直链。

enum Pan115 {
    static func startQRLogin() async throws -> QRLoginSession {
        let resp = try await CloudHTTP.request(
            "https://qrcodeapi.115.com/api/1.0/web/1.0/token/",
            headers: ["Referer": "https://115.com/"])
        guard let data = resp.json?.dict("data"),
              let uid = data.str("uid"), let time = data.int64("time"),
              let sign = data.str("sign") else {
            throw CloudError.message("115 二维码生成失败")
        }
        return QRLoginSession(qrContent: "https://115.com/scan/dg-\(uid)",
                              qrImageURL: nil,
                              context: ["uid": uid, "time": String(time), "sign": sign])
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let uid = session.context["uid"] ?? ""
        let url = "https://qrcodeapi.115.com/get/status/?uid=\(uid)"
            + "&time=\(session.context["time"] ?? "")&sign=\(session.context["sign"] ?? "")"
        let resp = try await CloudHTTP.request(url, headers: ["Referer": "https://115.com/"])
        guard let json = resp.json else { return (.waiting, nil) }
        switch json.dict("data")?.int("status") ?? json.int("status") ?? 0 {
        case 0:
            return (.waiting, nil)
        case 1:
            return (.scanned, nil)
        case 2:
            let login = try await CloudHTTP.request(
                "https://passportapi.115.com/app/1.0/web/1.0/login/qrcode/",
                method: "POST",
                headers: ["Referer": "https://115.com/"],
                formBody: ["account": uid, "app": "web"])
            var cookie = login.cookieHeader
            if cookie.isEmpty, let data = login.json?.dict("data") {
                // 部分响应把 cookie 放在 JSON 里。
                let parts = ["UID", "CID", "SEID"].compactMap { key -> String? in
                    data.str(key).map { "\(key)=\($0)" }
                }
                cookie = parts.joined(separator: "; ")
            }
            guard !cookie.isEmpty else {
                throw CloudError.message("扫码确认后未拿到 Cookie，可改用手动粘贴")
            }
            return (.confirmed, ["cookie": cookie])
        case -1:
            return (.expired, nil)
        default:
            return (.cancelled, nil)
        }
    }

    private static func cookie(account: CloudAccount) throws -> String {
        let cookie = account.secrets["cookie"] ?? ""
        if cookie.isEmpty { throw CloudError.notLoggedIn }
        return cookie
    }

    /// parentId 为 cid，空 = 根 "0"。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        let cookie = try cookie(account: account)
        let cid = parentId ?? "0"
        let url = "https://webapi.115.com/files?aid=1&cid=\(cid)&offset=0&limit=1000"
            + "&show_dir=1&format=json&fc_mix=0&natsort=1&count_folders=1"
        let resp = try await CloudHTTP.request(
            url, headers: ["Cookie": cookie, "Referer": "https://115.com/"])
        guard let json = resp.json else { throw CloudError.http(resp.status, "115 加载失败") }
        if json.bool("state") == false {
            throw CloudError.message(json.str("error") ?? "115 加载失败，可能需重新登录")
        }
        return parseList(json: json)
    }

    static func parseList(json: [String: Any]) -> [CloudItem] {
        json.array("data").compactMap { item in
            // 文件夹：cid + n；文件：fid + n + pc(pickcode) + s(size)
            guard let name = item.str("n") else { return nil }
            if let cid = item.str("cid"), item.str("fid") == nil {
                return CloudItem(id: cid, name: name, isFolder: true)
            }
            guard let fid = item.str("fid") else { return nil }
            return CloudItem(id: fid, name: name, isFolder: false,
                             size: item.int64("s"),
                             thumbnailURL: item.str("u"),
                             playKey: item.str("pc") ?? fid)
        }
    }

    static func playURL(account: CloudAccount, item: CloudItem) async throws -> PlayResult {
        let cookie = try cookie(account: account)
        let resp = try await CloudHTTP.request(
            "https://webapi.115.com/files/download?pickcode=\(CloudHTTP.percentEncode(item.playKey))",
            headers: ["Cookie": cookie, "Referer": "https://115.com/"])
        guard let json = resp.json, json.bool("state"),
              let url = json.str("file_url") else {
            throw CloudError.message(resp.json?.str("msg") ?? "获取直链失败")
        }
        return PlayResult(url: url, headers: [
            "Cookie": cookie,
            "Referer": "https://115.com/",
            "User-Agent": CloudHTTP.desktopUA,
        ])
    }
}

// MARK: - 统一分发

enum CloudService {
    static func browse(account: CloudAccount, parentId: String?)
        async throws -> (items: [CloudItem], updatedSecrets: [String: String]?) {
        switch account.kind {
        case .emby, .jellyfin, .alist:
            return (try await MediaServerClient.browse(account: account, parentId: parentId), nil)
        case .aliyun:
            return try await AliyunPan.browse(account: account, parentId: parentId)
        case .baidu:
            return (try await BaiduPan.browse(account: account, parentId: parentId), nil)
        case .quark:
            return (try await QuarkPan.browse(account: account, parentId: parentId), nil)
        case .pan115:
            return (try await Pan115.browse(account: account, parentId: parentId), nil)
        }
    }

    static func playURL(account: CloudAccount, item: CloudItem, bypassCache: Bool = false)
        async throws -> (result: PlayResult, updatedSecrets: [String: String]?) {
        let shouldCache = account.kind != .emby && account.kind != .jellyfin
        let cacheKey = "\(account.id.uuidString)::\(item.id)::\(item.playKey)"
        if shouldCache && !bypassCache,
           case .fresh(let cached) = LocalCache.shared.lookup(
               namespace: "cloud-play", key: cacheKey, as: PlayResult.self, readDisk: false) {
            return (cached, nil)
        }
        let resolved: (result: PlayResult, updatedSecrets: [String: String]?)
        switch account.kind {
        case .emby, .jellyfin, .alist:
            resolved = (try await MediaServerClient.playURL(account: account, item: item), nil)
        case .aliyun:
            resolved = try await AliyunPan.playURL(account: account, item: item)
        case .baidu:
            resolved = (try await BaiduPan.playURL(account: account, item: item), nil)
        case .quark:
            resolved = (try await QuarkPan.playURL(account: account, item: item), nil)
        case .pan115:
            resolved = (try await Pan115.playURL(account: account, item: item), nil)
        }
        if shouldCache {
            LocalCache.shared.store(resolved.result, namespace: "cloud-play", key: cacheKey,
                                    ttl: 240, staleTTL: 240, persistToDisk: false)
        }
        return resolved
    }

    static func startQRLogin(kind: CloudProviderKind) async throws -> QRLoginSession {
        switch kind {
        case .aliyun: return try await AliyunPan.startQRLogin()
        case .baidu: return try await BaiduPan.startQRLogin()
        case .quark: return try await QuarkPan.startQRLogin()
        case .pan115: return try await Pan115.startQRLogin()
        default: throw CloudError.message("该类型不支持扫码登录")
        }
    }

    static func pollQRLogin(kind: CloudProviderKind, session: QRLoginSession)
        async throws -> (QRLoginState, [String: String]?) {
        switch kind {
        case .aliyun: return try await AliyunPan.pollQRLogin(session: session)
        case .baidu: return try await BaiduPan.pollQRLogin(session: session)
        case .quark: return try await QuarkPan.pollQRLogin(session: session)
        case .pan115: return try await Pan115.pollQRLogin(session: session)
        default: throw CloudError.message("该类型不支持扫码登录")
        }
    }
}
