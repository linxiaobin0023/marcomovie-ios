import Foundation

// MARK: - 夸克网盘
//
// 扫码：uop.quark.cn getTokenForQrcodeLogin → 二维码
// https://su.quark.cn/4_eMHBJ?uc_param_str=…&token=…&client_id=532&ssb=weblogin…
// → getServiceTicketByQrcodeToken 轮询（50004001 等待 / 50004002 过期 /
// 2000000 确认）→ account/info + mobileinfo 换 Cookie（与安卓版对齐，已实测
// 扫码+原画可播，勿改坏）；交换后补安卓本体两步：mobileinfo 取
// serviceTicket、member 探针取 ownerId（均 best-effort，不阻断登录）。
// 文件：drive-pc.quark.cn/1/clouddrive/file/sort 分页浏览（_size=50），
// /file/download 取原画直链（只带 __puus，实测 412 结论不改），
// 失败/23018 时 file/v2/play 转码档位兜底。

enum QuarkPan {
    private static let apiBase = "https://drive-pc.quark.cn/1/clouddrive"
    private static let commonQuery = "pr=ucpro&fr=pc&uc_param_str="
    /// 安卓本体桌面端形态 UA（浏览/member/v2play 用；download 原画
    /// 已验通路径保持原请求头不动）。
    private static let electronUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) quark-cloud-drive/2.5.20 "
        + "Chrome/120.0.0.0 Safari/537.36 Electron/28.0.0"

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
        // 安卓本体交换后两步（best-effort：取不到不阻断已验通的登录，
        // 安卓 member 取不到用派生 ID，iOS 直接不存 owner）。
        // mobileTicket 与本次 Cookie 绑定：secrets 必须整包替换保存
        // （上层 saveCloudSecretsAndSync 即整包替换），禁止把旧账号的
        // mobileTicket/ownerId 与新 Cookie 混用，防串号。
        let verifiedCookie = jar.cookieHeader
        var secrets: [String: String] = [:]
        if let mobileTicket = await fetchMobileTicket(jar: jar) {
            secrets["mobileTicket"] = mobileTicket
        }
        // 探针响应可能下发匿名 Set-Cookie 把 jar 刷成不可用，
        // 每步后回灌已验通 Cookie 保底，后续探针与落盘都不受影响。
        if !isUsableCookie(jar.cookieHeader) {
            jar.absorb(cookieHeader: verifiedCookie)
        }
        if let ownerId = await fetchOwnerId(jar: jar) {
            secrets["ownerId"] = ownerId
        }
        if !isUsableCookie(jar.cookieHeader) {
            jar.absorb(cookieHeader: verifiedCookie)
        }
        // 两步收集的 Set-Cookie 已进 jar；若被刷成不可用则回退已验通 Cookie。
        secrets["cookie"] = isUsableCookie(jar.cookieHeader)
            ? jar.cookieHeader : verifiedCookie
        return secrets
    }

    /// 安卓 fetchQuarkMobileTicket：带登录 Cookie 调
    /// account/mobileinfo?pr=ucpro&fr=h5，失败再 fr=pc，各 6.5s，
    /// 取 data.serviceTicket（长度/字符集校验）并收集 Set-Cookie。
    private static func fetchMobileTicket(jar: QRLoginCookieJar) async -> String? {
        for fr in ["h5", "pc"] {
            let resp = try? await CloudHTTP.request(
                "https://pan.quark.cn/account/mobileinfo?pr=ucpro&fr=\(fr)",
                headers: qrHeaders, forQRLogin: true, cookieJar: jar,
                timeout: 6.5)
            guard let resp, resp.status == 200 else { continue }
            let data = resp.json?.dict("data")
            if let ticket = CloudPanPure.validServiceTicket(
                data?.str("serviceTicket") ?? data?.str("service_ticket")) {
                return ticket
            }
        }
        return nil
    }

    /// 安卓 member 探针：取 data.uid（member_id 兜底）存 ownerId。
    /// 探针失败返回 nil，不阻断登录。
    private static func fetchOwnerId(jar: QRLoginCookieJar) async -> String? {
        let url = "\(apiBase)/member?pr=ucpro&fr=pc&uc_param_str="
            + "&fetch_subscribe=true&_ch=home&fetch_identity=true"
        let resp = try? await CloudHTTP.request(
            url,
            headers: ["Cookie": jar.cookieHeader,
                      "Referer": "https://pan.quark.cn/",
                      "User-Agent": electronUA,
                      "Accept": "application/json"],
            forQRLogin: true, cookieJar: jar, timeout: 6.5)
        guard let resp, resp.status == 200 else { return nil }
        return CloudPanPure.quarkOwnerId(json: resp.json)
    }

    private static func cookie(account: CloudAccount) throws -> String {
        let cookie = account.secrets["cookie"] ?? ""
        if cookie.isEmpty { throw CloudError.notLoggedIn }
        return cookie
    }

    /// download 原画已验通路径的请求头，保持不动。
    private static func headers(cookie: String) -> [String: String] {
        ["Cookie": cookie, "Referer": "https://pan.quark.cn/"]
    }

    /// 浏览/member/v2play 请求头：安卓 Electron 桌面端形态。
    private static func apiHeaders(cookie: String) -> [String: String] {
        ["Cookie": cookie,
         "Referer": "https://pan.quark.cn/",
         "User-Agent": electronUA,
         "Accept": "application/json"]
    }

    /// parentId 为 pdir_fid，空 = 根 "0"。
    /// _size=50 翻页拉全（上限 20 页防死循环），与安卓本体一致。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        let cookie = try cookie(account: account)
        var collected: [CloudItem] = []
        var page = 1
        while true {
            let url = "\(apiBase)/file/sort?\(commonQuery)&pdir_fid=\(parentId ?? "0")"
                + "&_page=\(page)&_size=\(CloudPanPure.pageSize)"
                + "&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,file_name:asc"
            let resp = try await CloudHTTP.request(
                url, headers: apiHeaders(cookie: cookie))
            guard let json = resp.json else {
                throw CloudError.http(resp.status, "夸克加载失败")
            }
            if json.int("code") != 0 || resp.status != 200 {
                if CloudPanPure.isQuarkAuthFailure(
                    httpStatus: resp.status, code: json.int("code"),
                    status: json.int("status")) {
                    throw CloudError.notLoggedIn
                }
                throw CloudError.message(CloudPanPure.errorText(
                    "夸克加载失败", httpStatus: resp.status,
                    code: json.int("code"), status: json.int("status"),
                    message: json.str("message")))
            }
            let items = parseList(json: json)
            collected = CloudPanPure.mergePage(existing: collected,
                                               newPage: items)
            let total = json.dict("metadata")?.int("_total")
                ?? json.dict("data")?.dict("metadata")?.int("_total")
                ?? json.dict("data")?.int("total")
            guard CloudPanPure.shouldFetchNextPage(
                lastPageCount: items.count, fetchedPages: page,
                collectedCount: collected.count, total: total) else {
                return collected
            }
            page += 1
        }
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
        if let json = resp.json, json.int("code") == 0,
           let url = json.array("data").first?.str("download_url") {
            // download 成功仍走原画：直链只认下载接口下发的 __puus，
            // 带账号 cookie 请求 412，不带头或只带 __puus 才 206
            // （2026-12-23 实测，结论不改）。
            return PlayResult(
                url: url,
                headers: playHeaders(setCookies: resp.setCookies,
                                     fallbackCookie: cookie))
        }
        // download 失败（含 23018 自有账号大文件大小限制）：
        // 补安卓本体 file/v2/play 转码档位兜底，取最高可用档。
        let downloadCode = resp.json?.int("code")
        let downloadStatus = resp.json?.int("status")
        let outcome = await CloudV2Play.fetchBest(
            url: "\(apiBase)/file/v2/play?pr=ucpro&fr=pc",
            headers: apiHeaders(cookie: cookie), fid: item.id)
        if let option = outcome.option {
            return PlayResult(
                url: option.url,
                headers: playHeaders(setCookies: outcome.setCookies,
                                     fallbackCookie: cookie),
                format: option.url.contains(".m3u8") ? "m3u8" : nil)
        }
        if CloudPanPure.isQuarkAuthFailure(httpStatus: resp.status,
                                           code: downloadCode,
                                           status: downloadStatus)
            || CloudPanPure.isQuarkAuthFailure(
                httpStatus: outcome.httpStatus, code: outcome.code,
                status: outcome.status) {
            throw CloudError.notLoggedIn
        }
        let downloadText = CloudPanPure.errorText(
            downloadCode == 23018 ? "夸克大文件直链受限，转码兜底也失败"
                                  : "夸克获取直链失败",
            httpStatus: resp.status, code: downloadCode,
            status: downloadStatus, message: resp.json?.str("message"))
        throw CloudError.message("\(downloadText)；\(outcome.diagnostic)")
    }

    /// 播放头只带 __puus（优先本次响应下发，其次账号 Cookie 里已有）。
    private static func playHeaders(setCookies: [String],
                                    fallbackCookie: String) -> [String: String] {
        var headers: [String: String] = [
            "Referer": "https://pan.quark.cn/",
            "User-Agent": CloudHTTP.desktopUA,
        ]
        if let puus = setCookies.compactMap({
            CloudRangeProxy.extractPuus(fromSetCookie: $0)
        }).first ?? CloudRangeProxy.extractPuus(fromCookieHeader: fallbackCookie) {
            headers["Cookie"] = puus
        }
        return headers
    }
}

// MARK: - file/v2/play 转码兜底（夸克/UC 共用）

/// v2/play 一次尝试的结果：成功带最高档位，失败带可拼进错误文案的
/// 诊断（HTTP/code/status，不含凭据）。网络错误不抛、收进诊断，
/// 让调用方保留 download 原始错误一并呈现。
struct CloudV2PlayOutcome {
    var option: CloudTranscodeOption? = nil
    var setCookies: [String] = []
    var httpStatus: Int = 0
    var code: Int?
    var status: Int?
    var diagnostic: String = "转码兜底未返回可用档位"
}

enum CloudV2Play {
    static func fetchBest(url: String,
                          headers: [String: String],
                          fid: String) async -> CloudV2PlayOutcome {
        do {
            let resp = try await CloudHTTP.request(
                url, method: "POST", headers: headers,
                jsonBody: ["fid": fid,
                           "resolutions": "normal,low,high,super,2k,4k",
                           "supports": "fmp4,m3u8"])
            var outcome = CloudV2PlayOutcome(
                setCookies: resp.setCookies, httpStatus: resp.status,
                code: resp.json?.int("code"),
                status: resp.json?.int("status"))
            outcome.option = CloudPanPure.bestTranscodeOption(json: resp.json)
            if outcome.option == nil {
                outcome.diagnostic = CloudPanPure.errorText(
                    "转码兜底未返回可用档位", httpStatus: resp.status,
                    code: outcome.code, status: outcome.status,
                    message: resp.json?.str("message"))
            }
            return outcome
        } catch {
            return CloudV2PlayOutcome(
                diagnostic: "转码兜底请求失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 115 网盘
//
// 扫码：qrcodeapi.115.com/api/1.0/web/1.0/token/ 拿 uid/time/sign，
// 二维码优先服务端 data.qrcode（https + 115.com 域名校验），缺失才
// 本地拼 https://115.com/scan/dg-{uid}；/get/status/ 轮询 12s 超时
// （0 等待 / 1 已扫 / 2 确认 / -1 过期 / -2 取消，后两者合并 expired），
// 每步校验 HTTP 200 与 state == "1"，未知 status 明确报错；确认后
// qrcodeapi.115.com/app/1.0/web/1.0/login/qrcode/ 换 Cookie，登录
// Cookie 在 JSON data.cookie 对象（CID/SEID/UID 三必填、KID 可选），
// 会话 Cookie 罐兜底补齐。扫码三步请求头只带 UA（CloudHTTP 注入），
// 不带 Referer（安卓本体口径）。
// 文件：webapi.115.com/files 浏览（cid），/files/download?pickcode= 直链。

enum Pan115 {
    static func startQRLogin() async throws -> QRLoginSession {
        let jar = QRLoginCookieJar()
        let resp = try await CloudHTTP.request(
            "https://qrcodeapi.115.com/api/1.0/web/1.0/token/",
            forQRLogin: true, cookieJar: jar)
        guard let token = CloudPanPure.parse115Token(
            httpStatus: resp.status, json: resp.json) else {
            throw CloudError.message(CloudPanPure.errorText(
                "115 二维码生成失败", httpStatus: resp.status,
                code: resp.json?.int("code"),
                status: resp.json?.int("status"),
                message: resp.json?.str("msg") ?? resp.json?.str("error")
                    ?? resp.json?.str("message")))
        }
        var session = QRLoginSession(
            qrContent: token.qrContent, qrImageURL: nil,
            context: ["uid": token.uid, "time": String(token.time),
                      "sign": token.sign])
        session.cookieJar = jar
        return session
    }

    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        let uid = session.context["uid"] ?? ""
        let url = "https://qrcodeapi.115.com/get/status/?uid=\(uid)"
            + "&time=\(session.context["time"] ?? "")&sign=\(session.context["sign"] ?? "")"
        // 安卓轮询超时 12s；长轮询超时视为仍在等待，不计连续错误
        // （否则等待扫码期间会被误判过期）。
        let resp: CloudHTTP.Response
        do {
            resp = try await CloudHTTP.request(
                url, forQRLogin: true, cookieJar: session.cookieJar,
                timeout: 12)
        } catch let error as URLError where error.code == .timedOut {
            return (.waiting, nil)
        }
        switch CloudPanPure.decide115Poll(httpStatus: resp.status,
                                          json: resp.json) {
        case .waiting:
            return (.waiting, nil)
        case .scanned:
            return (.scanned, nil)
        case .expired:
            // -1/-2 合并 expired，文案「本次授权已取消或过期，请刷新
            // 二维码」由过期遮罩呈现（纯决策里带文案供单测锁定）。
            return (.expired, nil)
        case .failure(let message):
            throw CloudError.message(message)
        case .confirmed:
            // 与安卓一致：qrcodeapi 域名、form 只带 account、只带 UA。
            let login = try await CloudHTTP.request(
                "https://qrcodeapi.115.com/app/1.0/web/1.0/login/qrcode/",
                method: "POST", formBody: ["account": uid],
                forQRLogin: true, cookieJar: session.cookieJar)
            switch CloudPanPure.decide115Login(
                httpStatus: login.status, json: login.json,
                jarCookie: session.cookieJar.cookieHeader) {
            case .cookie(let cookie):
                return (.confirmed, ["cookie": cookie])
            case .failure(let message):
                throw CloudError.message(message)
            }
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


// MARK: - UC 网盘
//
// 扫码端点 2026-12-22 实测核实（drive.uc.cn 登录页 JS + 接口探活）：
// api.open.uc.cn/cas/ajax/getTokenForQrcodeLogin?client_id=381 → token，
// 二维码 https://su.uc.cn/1_n0ZCv?uc_param_str=…&token=…&client_id=381&uc_biz_str=…，
// getServiceTicketByQrcodeToken 轮询（50004001 等待 / 50004002 过期 /
// 2000000 确认）→ service_ticket → drive.uc.cn/account/mobileinfo 换
// Cookie + data.uid 存 ownerId。真实扫码未实测（需用户手机 UC App 确认），
// 二维码生成与轮询形态已验证。
// 浏览/直链按安卓本体接通 pc-api.uc.cn（未真机实测）：prepareUcSession
// 清理残缺 Cookie + config 预热刷新会话，file/sort 分页浏览，
// file/download 原画 + file/v2/play 转码兜底，播放头 Cookie 只带
// __puus（对齐夸克实测口径，UC 未实测）。

enum UCPan {
    private static let apiBase = "https://pc-api.uc.cn/1/clouddrive"
    private static let commonQuery = "pr=UCBrowser&fr=pc"
    /// 安卓本体桌面端形态 UA。
    private static let electronUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) uc-cloud-drive/2.5.20 "
        + "Chrome/120.0.0.0 Safari/537.36 Electron/28.0.0"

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
        var secrets = ["cookie": jar.cookieHeader]
        // ownerId 与本次 Cookie 绑定，整包替换保存防串号（同夸克口径）。
        if let ownerId = CloudPanPure.ucOwnerId(json: mobile.json) {
            secrets["ownerId"] = ownerId
        }
        return secrets
    }

    private static func headers(cookie: String) -> [String: String] {
        ["Cookie": cookie,
         "User-Agent": electronUA,
         "Referer": "https://drive.uc.cn/",
         "Origin": "https://drive.uc.cn",
         "Accept": "application/json"]
    }

    /// 安卓 prepareUcSession：无 __pus 丢弃 __puus；config 预热
    /// GET /1/clouddrive/config 收集 Set-Cookie 刷新会话，变化时
    /// 经 updatedSecrets 回传整包 secrets 落盘。预热失败不阻断
    /// 本体请求（未实测，浏览/直链自身会给出失效判定）。
    private static func prepareSession(account: CloudAccount)
        async throws -> (cookie: String, updatedSecrets: [String: String]?) {
        let raw = account.secrets["cookie"] ?? ""
        if raw.isEmpty { throw CloudError.notLoggedIn }
        var cookie = CloudPanPure.preparedUcCookie(raw)
        if let resp = try? await CloudHTTP.request(
            "\(apiBase)/config?\(commonQuery)",
            headers: headers(cookie: cookie)), resp.status == 200 {
            let refreshed = CloudPanPure.preparedUcCookie(
                CloudHTTP.mergeCookies(old: cookie, new: resp.cookieHeader))
            // 预热把 __pus 刷没时不采纳，避免把已存凭据刷坏落盘。
            if CloudPanPure.cookieValue(cookie, name: "__pus") == nil
                || CloudPanPure.cookieValue(refreshed, name: "__pus") != nil {
                cookie = refreshed
            }
        }
        guard !cookie.isEmpty else { throw CloudError.notLoggedIn }
        var updated: [String: String]?
        if cookie != raw {
            var secrets = account.secrets
            secrets["cookie"] = cookie
            updated = secrets
        }
        return (cookie, updated)
    }

    /// parentId 为 pdir_fid，空 = 根 "0"；_size=50 翻页拉全（上限 20 页）。
    static func browse(account: CloudAccount, parentId: String?)
        async throws -> (items: [CloudItem], updatedSecrets: [String: String]?) {
        let (cookie, updated) = try await prepareSession(account: account)
        var collected: [CloudItem] = []
        var page = 1
        while true {
            let url = "\(apiBase)/file/sort?\(commonQuery)"
                + "&pdir_fid=\(parentId ?? "0")&_page=\(page)"
                + "&_size=\(CloudPanPure.pageSize)"
                + "&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,file_name:asc"
            let resp = try await CloudHTTP.request(
                url, headers: headers(cookie: cookie))
            guard let json = resp.json else {
                throw CloudError.http(resp.status, "UC 加载失败")
            }
            if json.int("code") != 0 || resp.status != 200 {
                if CloudPanPure.isUcAuthFailure(
                    httpStatus: resp.status, code: json.int("code"),
                    status: json.int("status"),
                    message: json.str("message")) {
                    throw CloudError.notLoggedIn
                }
                throw CloudError.message(CloudPanPure.errorText(
                    "UC 加载失败", httpStatus: resp.status,
                    code: json.int("code"), status: json.int("status"),
                    message: json.str("message")))
            }
            // UC file/sort 响应形态与夸克同构（安卓本体同栈），复用解析。
            let items = QuarkPan.parseList(json: json)
            collected = CloudPanPure.mergePage(existing: collected,
                                               newPage: items)
            let total = json.dict("metadata")?.int("_total")
                ?? json.dict("data")?.dict("metadata")?.int("_total")
                ?? json.dict("data")?.int("total")
            guard CloudPanPure.shouldFetchNextPage(
                lastPageCount: items.count, fetchedPages: page,
                collectedCount: collected.count, total: total) else {
                return (collected, updated)
            }
            page += 1
        }
    }

    static func playURL(account: CloudAccount, item: CloudItem)
        async throws -> (result: PlayResult, updatedSecrets: [String: String]?) {
        let (cookie, updated) = try await prepareSession(account: account)
        let resp = try await CloudHTTP.request(
            "\(apiBase)/file/download?\(commonQuery)", method: "POST",
            headers: headers(cookie: cookie),
            jsonBody: ["fids": [item.id]])
        if let json = resp.json, json.int("code") == 0,
           let url = json.array("data").first?.str("download_url") {
            return (PlayResult(
                        url: url,
                        headers: playHeaders(setCookies: resp.setCookies,
                                             fallbackCookie: cookie)),
                    updated)
        }
        // download 失败补 file/v2/play 转码兜底（同夸克口径）。
        let outcome = await CloudV2Play.fetchBest(
            url: "\(apiBase)/file/v2/play?\(commonQuery)",
            headers: headers(cookie: cookie), fid: item.id)
        if let option = outcome.option {
            return (PlayResult(
                        url: option.url,
                        headers: playHeaders(setCookies: outcome.setCookies,
                                             fallbackCookie: cookie),
                        format: option.url.contains(".m3u8") ? "m3u8" : nil),
                    updated)
        }
        if CloudPanPure.isUcAuthFailure(
                httpStatus: resp.status, code: resp.json?.int("code"),
                status: resp.json?.int("status"),
                message: resp.json?.str("message"))
            || CloudPanPure.isUcAuthFailure(
                httpStatus: outcome.httpStatus, code: outcome.code,
                status: outcome.status, message: outcome.diagnostic) {
            throw CloudError.notLoggedIn
        }
        let downloadText = CloudPanPure.errorText(
            "UC 获取直链失败", httpStatus: resp.status,
            code: resp.json?.int("code"), status: resp.json?.int("status"),
            message: resp.json?.str("message"))
        throw CloudError.message("\(downloadText)；\(outcome.diagnostic)")
    }

    /// 播放头 Cookie 只带 __puus（对齐夸克实测口径，UC 未实测标注）。
    private static func playHeaders(setCookies: [String],
                                    fallbackCookie: String) -> [String: String] {
        var headers: [String: String] = [
            "Referer": "https://drive.uc.cn/",
            "User-Agent": electronUA,
        ]
        if let puus = setCookies.compactMap({
            CloudRangeProxy.extractPuus(fromSetCookie: $0)
        }).first ?? CloudRangeProxy.extractPuus(fromCookieHeader: fallbackCookie) {
            headers["Cookie"] = puus
        }
        return headers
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
            return try await BaiduPan.browseWithUpdatedSecrets(account: account, parentId: parentId)
        case .quark:
            return (try await QuarkPan.browse(account: account, parentId: parentId), nil)
        case .pan115:
            return (try await Pan115.browse(account: account, parentId: parentId), nil)
        case .uc:
            return try await UCPan.browse(account: account, parentId: parentId)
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
            resolved = try await BaiduPan.playURLWithUpdatedSecrets(account: account, item: item)
        case .quark:
            resolved = (try await QuarkPan.playURL(account: account, item: item), nil)
        case .pan115:
            resolved = (try await Pan115.playURL(account: account, item: item), nil)
        case .uc:
            resolved = try await UCPan.playURL(account: account, item: item)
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
