import Foundation

// MARK: - 夸克网盘
//
// 扫码：uop.quark.cn getTokenForQrcodeLogin → 二维码
// https://su.quark.cn/4_eMHBJ?uc_param_str=…&token=…&client_id=532&ssb=weblogin…
// → getServiceTicketByQrcodeToken 轮询（50004001 等待 / 50004002 过期 /
// 2000000 确认）→ account/info + mobileinfo 换 Cookie（与安卓版对齐）。
// 文件：drive-pc.quark.cn/1/clouddrive/file/sort 浏览，
// /file/download 取直链（播放需带 Cookie + Referer）。

enum QuarkPan {
    private static let apiBase = "https://drive-pc.quark.cn/1/clouddrive"
    private static let commonQuery = "pr=ucpro&fr=pc&uc_param_str="

    private static let qrHeaders = [
        "Origin": "https://pan.quark.cn",
        "Referer": "https://pan.quark.cn/",
        "Cache-Control": "no-cache",
    ]

    /// 夸克二维码 URL（与安卓版 quarkQrUrl 完全一致，参数缺一不可，
    /// 旧实现只有 token，扫码确认链路不完整）。
    static func qrURL(token: String) -> String {
        let biz = CloudHTTP.percentEncode(
            "S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0")
        return "https://su.quark.cn/4_eMHBJ"
            + "?uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmt"
            + "&token=\(CloudHTTP.percentEncode(token))&client_id=532&ssb=weblogin"
            + "&uc_biz_str=\(biz)"
    }

    /// 登录 Cookie 是否可用（安卓 isCredentialUsable：__pus 或 __puus 非空，
    /// 匿名 Cookie 不算登录成功）。
    static func isUsableCookie(_ cookie: String) -> Bool {
        for part in cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            for name in ["__pus", "__puus"] where pair.hasPrefix("\(name)=") {
                let value = pair.dropFirst(name.count + 1)
                    .trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return true }
            }
        }
        return false
    }

    static func startQRLogin() async throws -> QRLoginSession {
        let jar = QRLoginCookieJar()
        let url = "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin"
            + "?client_id=532&v=1.2&request_id=\(UUID().uuidString)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true, cookieJar: jar)
        guard resp.json?.int("status") == 2000000,
              let token = resp.json?.dict("data")?.dict("members")?.str("token"),
              !token.isEmpty else {
            throw CloudError.message("夸克二维码生成失败")
        }
        var session = QRLoginSession(qrContent: qrURL(token: token),
                                     qrImageURL: nil, context: ["token": token])
        session.cookieJar = jar
        return session
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        // 已拿到 ticket 时直接重试交换（安卓 cachedTicket），
        // 不再轮询已被消费的二维码 token。
        if let ticket = session.cookieJar.cachedTicket, !ticket.isEmpty {
            return (.confirmed, try await exchange(ticket: ticket, session: session))
        }
        let token = session.context["token"] ?? ""
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let url = "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken"
            + "?client_id=532&v=1.2&token=\(CloudHTTP.percentEncode(token))"
            + "&request_id=\(millis)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true,
                                               cookieJar: session.cookieJar)
        guard let json = resp.json else { return (.waiting, nil) }
        let status = json.int("status") ?? 0
        switch QRLoginState.fromCasStatus(status) {
        case .confirmed:
            guard let ticket = json.dict("data")?.dict("members")?
                    .str("service_ticket"), !ticket.isEmpty else {
                return (.waiting, nil)
            }
            session.cookieJar.cachedTicket = ticket
            return (.confirmed, try await exchange(ticket: ticket, session: session))
        case .expired:
            return (.expired, nil)
        default:
            return (.waiting, nil)
        }
    }

    /// ticket 换登录 Cookie（安卓顺序）：account/info 收 Cookie →
    /// 不可用再 mobileinfo 取 data.__pus 补齐 → 仍不可用抛错，
    /// 上层保留 cachedTicket 下一轮重试交换。
    private static func exchange(ticket: String,
                                 session: QRLoginSession) async throws -> [String: String] {
        let jar = session.cookieJar
        _ = try await CloudHTTP.request(
            "https://pan.quark.cn/account/info?st=\(CloudHTTP.percentEncode(ticket))&lw=scan",
            headers: qrHeaders, forQRLogin: true, cookieJar: jar)
        if !isUsableCookie(jar.cookieHeader) {
            let mobile = try await CloudHTTP.request(
                "https://pan.quark.cn/account/mobileinfo?pr=ucpro&fr=h5"
                    + "&st=\(CloudHTTP.percentEncode(ticket))",
                headers: qrHeaders, forQRLogin: true, cookieJar: jar)
            if let pus = mobile.json?.dict("data")?.str("__pus") {
                jar.put(name: "__pus", value: pus)
            }
        }
        guard isUsableCookie(jar.cookieHeader) else {
            throw CloudError.message("夸克登录未返回有效 Cookie，正在重试交换…")
        }
        return ["cookie": jar.cookieHeader]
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
            // 23018：自有账号大文件（≥~0.24GB）下载接口大小限制。
            // spider 路径靠转存临时目录绕开；自有账号转存路径未接线，
            // 明示残留不半成品（见 docs/subsystems/网盘扫码.md）。
            if resp.json?.int("code") == 23018 {
                throw CloudError.message("夸克大文件直链受限（23018），暂请通过源站夸克线播放")
            }
            throw CloudError.message(resp.json?.str("message") ?? "获取直链失败")
        }
        // 直链只认下载接口下发的 __puus：带账号 cookie 请求 412，
        // 不带头或只带 __puus 才 206（2026-12-23 实测）。
        var playHeaders: [String: String] = [
            "Referer": "https://pan.quark.cn/",
            "User-Agent": CloudHTTP.desktopUA,
        ]
        if let puus = resp.setCookies.compactMap({
            CloudRangeProxy.extractPuus(fromSetCookie: $0)
        }).first ?? CloudRangeProxy.extractPuus(fromCookieHeader: cookie) {
            playHeaders["Cookie"] = puus
        }
        return PlayResult(url: url, headers: playHeaders)
    }
}

// MARK: - 115 网盘
//
// 扫码：qrcodeapi.115.com/api/1.0/web/1.0/token/ 拿 uid/time/sign，
// 二维码 https://115.com/scan/dg-{uid}，/get/status/ 轮询
// （0 等待 / 1 已扫 / 2 确认 / -1 过期 / -2 取消），确认后
// qrcodeapi.115.com/app/1.0/web/1.0/login/qrcode/ 换 Cookie（与安卓一致）。
// 文件：webapi.115.com/files 浏览（cid），/files/download?pickcode= 直链。

enum Pan115 {
    static func startQRLogin() async throws -> QRLoginSession {
        let jar = QRLoginCookieJar()
        let resp = try await CloudHTTP.request(
            "https://qrcodeapi.115.com/api/1.0/web/1.0/token/",
            headers: ["Referer": "https://115.com/"],
            forQRLogin: true, cookieJar: jar)
        guard let data = resp.json?.dict("data"),
              let uid = data.str("uid"), let time = data.int64("time"),
              let sign = data.str("sign") else {
            throw CloudError.message("115 二维码生成失败")
        }
        var session = QRLoginSession(qrContent: "https://115.com/scan/dg-\(uid)",
                                     qrImageURL: nil,
                                     context: ["uid": uid, "time": String(time), "sign": sign])
        session.cookieJar = jar
        return session
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let uid = session.context["uid"] ?? ""
        let url = "https://qrcodeapi.115.com/get/status/?uid=\(uid)"
            + "&time=\(session.context["time"] ?? "")&sign=\(session.context["sign"] ?? "")"
        // 115 status 是长轮询（安卓超时 35s），不能被扫码会话 15s 截断。
        let resp = try await CloudHTTP.request(url, headers: ["Referer": "https://115.com/"],
                                               forQRLogin: true,
                                               cookieJar: session.cookieJar,
                                               timeout: 38)
        guard let json = resp.json else { return (.waiting, nil) }
        switch json.dict("data")?.int("status") ?? json.int("status") ?? 0 {
        case 0:
            return (.waiting, nil)
        case 1:
            return (.scanned, nil)
        case 2:
            // 与安卓一致：qrcodeapi 域名、form 只带 account。
            let login = try await CloudHTTP.request(
                "https://qrcodeapi.115.com/app/1.0/web/1.0/login/qrcode/",
                method: "POST",
                headers: ["Referer": "https://115.com/"],
                formBody: ["account": uid], forQRLogin: true,
                cookieJar: session.cookieJar)
            var cookie = session.cookieJar.cookieHeader
            if login.json?.dict("data") != nil {
                // 部分响应把 cookie 放在 JSON 里。
                let data = login.json?.dict("data") ?? [:]
                for key in ["UID", "CID", "SEID", "KID"] {
                    if let value = data.str(key) {
                        session.cookieJar.put(name: key, value: value)
                    }
                }
                cookie = session.cookieJar.cookieHeader
            }
            guard cookie.contains("UID=") || cookie.contains("CID=")
                    || cookie.contains("SEID=") else {
                throw CloudError.message("115 登录未返回有效 Cookie，正在重试…")
            }
            return (.confirmed, ["cookie": cookie])
        case -1:
            return (.expired, nil)
        case -2:
            return (.cancelled, nil)
        default:
            return (.waiting, nil)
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


// MARK: - UC 网盘（只存 Cookie 供 CSP 源站复用，不做浏览/直链）
//
// 扫码端点 2026-12-22 实测核实（drive.uc.cn 登录页 JS + 接口探活）：
// api.open.uc.cn/cas/ajax/getTokenForQrcodeLogin?client_id=381 → token，
// 二维码 https://su.uc.cn/1_n0ZCv?uc_param_str=…&token=…&client_id=381&uc_biz_str=…，
// getServiceTicketByQrcodeToken 轮询（50004001 等待 / 50004002 过期 /
// 2000000 确认）→ service_ticket → drive.uc.cn/account/mobileinfo 换 Cookie。
// 真实扫码未实测（需用户手机 UC App 确认），二维码生成与轮询形态已验证。

enum UCPan {
    private static let qrHeaders = [
        "Origin": "https://drive.uc.cn",
        "Referer": "https://drive.uc.cn/",
        "Cache-Control": "no-cache",
    ]

    static func startQRLogin() async throws -> QRLoginSession {
        let jar = QRLoginCookieJar()
        let url = "https://api.open.uc.cn/cas/ajax/getTokenForQrcodeLogin"
            + "?client_id=381&v=1.2&request_id=\(UUID().uuidString)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true, cookieJar: jar)
        guard resp.json?.int("status") == 2000000,
              let token = resp.json?.dict("data")?.dict("members")?.str("token"),
              !token.isEmpty else {
            throw CloudError.message("UC 二维码生成失败")
        }
        let biz = CloudHTTP.percentEncode("S:custom|C:titlebar_fix")
        let qr = "https://su.uc.cn/1_n0ZCv"
            + "?uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmt"
            + "&token=\(CloudHTTP.percentEncode(token))&client_id=381&uc_biz_str=\(biz)"
        var session = QRLoginSession(qrContent: qr, qrImageURL: nil,
                                     context: ["token": token])
        session.cookieJar = jar
        return session
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        if let ticket = session.cookieJar.cachedTicket, !ticket.isEmpty {
            return (.confirmed, try await exchange(ticket: ticket, session: session))
        }
        let token = session.context["token"] ?? ""
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let url = "https://api.open.uc.cn/cas/ajax/getServiceTicketByQrcodeToken"
            + "?client_id=381&v=1.2&token=\(CloudHTTP.percentEncode(token))"
            + "&request_id=\(millis)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true,
                                               cookieJar: session.cookieJar)
        guard let json = resp.json else { return (.waiting, nil) }
        let status = json.int("status") ?? 0
        switch QRLoginState.fromCasStatus(status) {
        case .confirmed:
            guard let ticket = json.dict("data")?.dict("members")?
                    .str("service_ticket"), !ticket.isEmpty else {
                return (.waiting, nil)
            }
            session.cookieJar.cachedTicket = ticket
            return (.confirmed, try await exchange(ticket: ticket, session: session))
        case .expired:
            return (.expired, nil)
        default:
            return (.waiting, nil)
        }
    }

    /// ticket 换 Cookie 走安卓验证过的 mobileinfo（旧实现 account/info
    /// 只认 __pus/__kp 且无会话 Cookie 罐，确认后经常换不到）。
    private static func exchange(ticket: String,
                                 session: QRLoginSession) async throws -> [String: String] {
        let jar = session.cookieJar
        let mobile = try await CloudHTTP.request(
            "https://drive.uc.cn/account/mobileinfo?pr=UCBrowser&fr=h5"
                + "&st=\(CloudHTTP.percentEncode(ticket))",
            headers: qrHeaders, forQRLogin: true, cookieJar: jar)
        if let pus = mobile.json?.dict("data")?.str("__pus") {
            jar.put(name: "__pus", value: pus)
        }
        guard QuarkPan.isUsableCookie(jar.cookieHeader) else {
            throw CloudError.message("UC 登录未返回有效 Cookie，正在重试交换…")
        }
        return ["cookie": jar.cookieHeader]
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
        case .uc:
            throw CloudError.message("UC 网盘仅保存 Cookie 供源站复用，不支持在 App 内浏览文件")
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
        case .uc:
            throw CloudError.message("UC 网盘仅保存 Cookie 供源站复用，不支持在 App 内浏览文件")
        }
        if shouldCache {
            LocalCache.shared.store(resolved.result, namespace: "cloud-play", key: cacheKey,
                                    ttl: 240, staleTTL: 240, persistToDisk: false)
        }
        return resolved
    }

    static func startQRLogin(kind: CloudProviderKind) async throws -> QRLoginSession {
        // 网络层瞬时失败（TLS 中断/超时/DNS）有限重试 3 次退避，
        // 每次都是新连接，有机会换出口/命中直连规则；业务错误不重试。
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                switch kind {
                case .aliyun: return try await AliyunPan.startQRLogin()
                case .baidu: return try await BaiduPan.startQRLogin()
                case .quark: return try await QuarkPan.startQRLogin()
                case .pan115: return try await Pan115.startQRLogin()
                case .uc: return try await UCPan.startQRLogin()
                default: throw CloudError.message("该类型不支持扫码登录")
                }
            } catch {
                lastError = error
                guard CloudHTTP.isTransientNetworkError(error), attempt < 2,
                      !Task.isCancelled else { throw error }
                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 800_000_000)
            }
        }
        throw lastError ?? CloudError.message("二维码生成失败")
    }

    static func pollQRLogin(kind: CloudProviderKind, session: QRLoginSession)
        async throws -> (QRLoginState, [String: String]?) {
        switch kind {
        case .aliyun: return try await AliyunPan.pollQRLogin(session: session)
        case .baidu: return try await BaiduPan.pollQRLogin(session: session)
        case .quark: return try await QuarkPan.pollQRLogin(session: session)
        case .pan115: return try await Pan115.pollQRLogin(session: session)
        case .uc: return try await UCPan.pollQRLogin(session: session)
        default: throw CloudError.message("该类型不支持扫码登录")
        }
    }
}
