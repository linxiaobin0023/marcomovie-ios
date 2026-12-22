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
        // 参数与安卓版 startAliQr 对齐（_csrf_token / hsbegin 等缺一可能被风控）。
        let jar = QRLoginCookieJar()
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let url = "https://passport.aliyundrive.com/newlogin/qrcode/generate.do"
            + "?appName=aliyun_drive&fromSite=52&appEntrance=web&_csrf_token="
            + "&isMobile=false&lang=zh_CN&returnUrl=&bizParams=&_bx-v=2.2.3"
            + "&hsbegin=\(millis)"
        let resp = try await CloudHTTP.request(
            url, headers: ["Referer": "https://www.aliyundrive.com/"],
            forQRLogin: true, cookieJar: jar)
        guard let content = resp.json?.dict("content")?.dict("data"),
              let codeContent = content.str("codeContent"),
              let t = content.int64("t"), let ck = content.str("ck") else {
            throw CloudError.message("阿里云盘二维码生成失败")
        }
        var session = QRLoginSession(qrContent: codeContent, qrImageURL: nil,
                                     context: ["t": String(t), "ck": ck])
        session.cookieJar = jar
        return session
    }

    /// 轮询一次。confirmed 时 secrets 含 refreshToken。
    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        // form 字段与安卓版 pollAli 对齐（旧实现只有 t/ck）。
        let resp = try await CloudHTTP.request(
            "https://passport.aliyundrive.com/newlogin/qrcode/query.do?appName=aliyun_drive&fromSite=52&_bx-v=2.2.3",
            method: "POST",
            headers: ["Referer": "https://www.aliyundrive.com/"],
            formBody: ["ck": session.context["ck"] ?? "",
                       "t": session.context["t"] ?? "",
                       "appName": "aliyun_drive",
                       "appEntrance": "web",
                       "fromSite": "52",
                       "isMobile": "false",
                       "lang": "zh_CN"],
            forQRLogin: true, cookieJar: session.cookieJar)
        guard let data = resp.json?.dict("content")?.dict("data") else {
            throw CloudError.message("扫码状态查询失败")
        }
        switch data.str("qrCodeStatus") ?? "" {
        case "NEW":
            return (.waiting, nil)
        case "SCANED":
            return (.scanned, nil)
        case "EXPIRED":
            return (.expired, nil)
        case "CANCELED":
            return (.cancelled, nil)
        case "CONFIRMED":
            guard let bizExt = data.str("bizExt"),
                  let decoded = Data(base64Encoded: bizExt),
                  let json = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any],
                  let refresh = json.dict("pds_login_result")?.str("refreshToken"),
                  !refresh.isEmpty else {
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
    private static let qrHeaders = ["Referer": "https://pan.baidu.com/"]

    static func startQRLogin() async throws -> QRLoginSession {
        // 参数与安卓版 startBaiduQr 对齐：gid=UUID、callback=tangram_guid_…、
        // 二维码内容本地拼 wappass wp 链接渲染（不用服务端图片 URL）。
        let jar = QRLoginCookieJar()
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let gid = UUID().uuidString.uppercased()
        let url = "https://passport.baidu.com/v2/api/getqrcode?lp=pc&qrloginfrom=pc"
            + "&gid=\(gid)&callback=tangram_guid_\(millis)&apiver=v3&tt=\(millis)"
            + "&tpl=netdisk&logPage=traceId:pc_loginv5_\(millis),logPage:loginv5&_=\(millis)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true, cookieJar: jar)
        guard let json = resp.json, let sign = json.str("sign"), !sign.isEmpty else {
            throw CloudError.message("百度网盘二维码生成失败")
        }
        let time = json.int64("time") ?? millis / 1000
        let qr = "https://wappass.baidu.com/wp/?qrlogin&t=\(time)&error=0"
            + "&sign=\(CloudHTTP.percentEncode(sign))&cmd=login&lp=pc&adapter=3&qrloginfrom=pc"
        var session = QRLoginSession(qrContent: qr, qrImageURL: nil,
                                     context: ["sign": sign, "gid": gid])
        session.cookieJar = jar
        return session
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        // 已拿到 bduss ticket 时直接重试交换（安卓 cachedTicket）。
        if let ticket = session.cookieJar.cachedTicket, !ticket.isEmpty {
            return (.confirmed, try await exchange(bduss: ticket, session: session))
        }
        let sign = session.context["sign"] ?? ""
        let gid = session.context["gid"] ?? ""
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        // unicast 长轮询参数与安卓对齐，超时 38s（旧实现 15s 截断长轮询，
        // 且 errno/status 映射全错：errno=1 才是等待、status=2 是过期）。
        let url = "https://passport.baidu.com/channel/unicast"
            + "?channel_id=\(CloudHTTP.percentEncode(sign))"
            + "&gid=\(CloudHTTP.percentEncode(gid))"
            + "&tpl=netdisk&_sdkFrom=1&callback=tangram_guid_\(millis)"
            + "&apiver=v3&tt=\(millis)&_=\(millis)"
        let resp = try await CloudHTTP.request(url, headers: qrHeaders,
                                               forQRLogin: true,
                                               cookieJar: session.cookieJar,
                                               timeout: 38)
        guard let json = resp.json else { return (.waiting, nil) }
        // errno=1：等待扫码（长轮询超时返回）；errno=0：channel_v 有状态。
        if json.int("errno") == 1 { return (.waiting, nil) }
        guard json.int("errno") == 0 else { return (.waiting, nil) }
        let channelText = json.str("channel_v") ?? json.str("v") ?? ""
        guard let channelData = channelText.data(using: .utf8),
              let channel = (try? JSONSerialization.jsonObject(with: channelData))
                as? [String: Any] else {
            return (.waiting, nil)
        }
        switch channel.int("status") ?? -1 {
        case 0:
            return (.waiting, nil)
        case 1:
            return (.scanned, nil)
        case 2:
            return (.expired, nil)
        default:
            // status=3 等确认态：v 字段即 bduss ticket。
            guard let bduss = channel.str("v"), !bduss.isEmpty else {
                return (.waiting, nil)
            }
            session.cookieJar.cachedTicket = bduss
            return (.confirmed, try await exchange(bduss: bduss, session: session))
        }
    }

    /// bduss 换完整 Cookie 并校验（安卓顺序）：qrbdusslogin 收
    /// BDUSS/STOKEN/PTOKEN → pan 首页补 Cookie → membership 校验 uk。
    private static func exchange(bduss: String,
                                 session: QRLoginSession) async throws -> [String: String] {
        let jar = session.cookieJar
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let login = try await CloudHTTP.request(
            "https://passport.baidu.com/v3/login/main/qrbdusslogin?v=\(millis)"
                + "&bduss=\(CloudHTTP.percentEncode(bduss))"
                + "&u=\(CloudHTTP.percentEncode("https://pan.baidu.com/disk/home"))"
                + "&loginVersion=v4&qrcode=1&tpl=netdisk&apiver=v3&tt=\(millis)",
            headers: qrHeaders, forQRLogin: true, cookieJar: jar)
        if let sessionJSON = login.json?.dict("data")?.dict("session") {
            if let value = sessionJSON.str("bduss") { jar.put(name: "BDUSS", value: value) }
            if let value = sessionJSON.str("stoken") { jar.put(name: "STOKEN", value: value) }
            if let value = sessionJSON.str("ptoken") { jar.put(name: "PTOKEN", value: value) }
        }
        if jar.value(for: "BDUSS") == nil {
            jar.put(name: "BDUSS", value: bduss)
        }
        // pan 首页补齐 BAIDUID 等 Cookie（失败不阻断，后面 membership 校验兜底）。
        _ = try? await CloudHTTP.request(
            "https://pan.baidu.com/disk/home", headers: qrHeaders,
            forQRLogin: true, cookieJar: jar)
        let info = try await CloudHTTP.request(
            "https://pan.baidu.com/rest/2.0/membership/user/info"
                + "?method=query&clienttype=0&app_id=250528&web=1",
            headers: qrHeaders, forQRLogin: true, cookieJar: jar)
        let errno = info.json?.int("errno") ?? -1
        let uk = info.json?.int64("uk")
            ?? info.json?.dict("user_info")?.int64("uk") ?? 0
        guard errno == 0, uk > 0, let bdussValue = jar.value(for: "BDUSS"),
              bdussValue.count >= 16 else {
            throw CloudError.message("百度账号状态校验未通过（errno=\(errno)），正在重试…")
        }
        return ["cookie": jar.cookieHeader]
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
