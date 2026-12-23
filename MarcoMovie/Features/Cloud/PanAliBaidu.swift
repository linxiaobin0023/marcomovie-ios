import Foundation

// MARK: - 阿里云盘
//
// 扫码：passport.aliyundrive.com 生成二维码 → 轮询 query.do，
// 确认后 bizExt（base64）里含 pds_login_result.refreshToken。
// 文件：auth.aliyundrive.com/v2/account/token 刷新 access_token，
// api.aliyundrive.com/adrive/v3/file/list 浏览（marker 分页），
// /v2/file/get_download_url 取原画直链，失败兜底
// /v2/file/get_video_preview_play_info 转码档位（PlayResult 单 URL，
// 无多线字段，故只做失败兜底、不做备选线）。
// 参数/请求头按安卓本体（NetdiskAuthService/PersonalNetdiskLibrary）对齐。

enum AliyunPan {
    private static let apiBase = "https://api.aliyundrive.com"
    private static let referer = "https://www.aliyundrive.com/"
    /// access_token 提前刷新余量（秒）：到期前 300s 视为不新鲜。
    static let sessionRefreshMargin: TimeInterval = 300
    /// expires_in 缺失/异常时的默认有效期（秒）。
    static let defaultExpiresIn: TimeInterval = 7200
    /// 列表分页上限（100 条/页），防 next_marker 死循环。
    static let maxListPages = 100

    /// 业务接口判定登录失效的内部信号：上层 force 刷新后重试一次，
    /// 二次仍失效才转成用户可见的 notLoggedIn。
    private struct SessionExpiredSignal: Error {}

    // MARK: 扫码

    static func startQRLogin() async throws -> QRLoginSession {
        // 安卓对齐：generate 不带 Referer、不带 bizParams/_bx-v。
        let jar = QRLoginCookieJar()
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let url = "https://passport.aliyundrive.com/newlogin/qrcode/generate.do"
            + "?appName=aliyun_drive&fromSite=52&appEntrance=web&_csrf_token="
            + "&isMobile=false&lang=zh_CN&returnUrl="
            + "&hsbegin=\(millis)"
        let resp = try await CloudHTTP.request(
            url, headers: [:], forQRLogin: true, cookieJar: jar)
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

    /// 轮询一次。confirmed 时 secrets 含 refreshToken（及 ownerId）。
    static func pollQRLogin(session: QRLoginSession) async throws -> (QRLoginState, [String: String]?) {
        // 安卓对齐：query 不带 Referer（_bx-v 保留）。
        let resp = try await CloudHTTP.request(
            "https://passport.aliyundrive.com/newlogin/qrcode/query.do?appName=aliyun_drive&fromSite=52&_bx-v=2.2.3",
            method: "POST",
            headers: [:],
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
                  let secrets = parseBizExtSecrets(bizExt) else {
                throw CloudError.message("扫码确认后未拿到 refresh_token，可改用手动粘贴")
            }
            return (.confirmed, secrets)
        default:
            return (.waiting, nil)
        }
    }

    // MARK: bizExt 容错解析（纯函数）

    /// bizExt → secrets。容错：refreshToken/refresh_token、userId/user_id
    /// 双命名；base64 URL-safe 与缺 padding；percent 编码；pds_login_result
    /// 为嵌套对象或 JSON 字符串；JSON 解析失败时正则兜底。
    /// 拿到 userId 时同时写 ownerId=ali:uid:<id> 与 userId。
    static func parseBizExtSecrets(_ bizExt: String) -> [String: String]? {
        var texts = [bizExt]
        if let pct = bizExt.removingPercentEncoding, pct != bizExt {
            texts.append(pct)
        }
        // 对每个候选文本尝试 base64 解码，解出的明文也纳入候选。
        for text in texts {
            if let decoded = decodeBase64Tolerant(text),
               let plain = String(data: decoded, encoding: .utf8),
               !plain.isEmpty {
                texts.append(plain)
            }
        }
        var dicts: [[String: Any]] = []
        for text in texts {
            if let data = text.data(using: .utf8),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                collectDicts(json, into: &dicts, depth: 0)
            }
        }
        func firstValue(_ keys: [String]) -> String? {
            for dict in dicts {
                for key in keys {
                    if let value = dict.str(key),
                       !value.trimmingCharacters(in: .whitespaces).isEmpty {
                        return value
                    }
                }
            }
            return nil
        }
        var refresh = firstValue(["refreshToken", "refresh_token"])
        var userId = firstValue(["userId", "user_id"])
        if refresh == nil || userId == nil {
            // 正则兜底：JSON 结构异常（截断/混排）时仍能捞字段。
            let joined = texts.joined(separator: "\n")
            if refresh == nil {
                refresh = firstCapture(
                    pattern: "\"refresh_?[Tt]oken\"\\s*:\\s*\"([^\"]+)\"", in: joined)
            }
            if userId == nil {
                userId = firstCapture(
                    pattern: "\"user_?[Ii]d\"\\s*:\\s*\"?([A-Za-z0-9_-]+)\"?", in: joined)
            }
        }
        guard let refresh, !refresh.isEmpty else { return nil }
        var secrets = ["refreshToken": refresh]
        if let userId, !userId.isEmpty {
            secrets["userId"] = userId
            secrets["ownerId"] = "ali:uid:\(userId)"
        }
        return secrets
    }

    /// 递归收集字典，pds_login_result 优先（排在前面先命中）。
    private static func collectDicts(_ dict: [String: Any],
                                     into result: inout [[String: Any]],
                                     depth: Int) {
        guard depth <= 4 else { return }
        if let nested = dict.dict("pds_login_result") {
            result.append(nested)
        } else if let nestedText = dict.str("pds_login_result"),
                  let data = nestedText.data(using: .utf8),
                  let nested = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any] {
            result.append(nested)
        }
        result.append(dict)
        for value in dict.values {
            if let child = value as? [String: Any] {
                collectDicts(child, into: &result, depth: depth + 1)
            } else if let children = value as? [[String: Any]] {
                for child in children {
                    collectDicts(child, into: &result, depth: depth + 1)
                }
            }
        }
    }

    /// base64 容错解码：URL-safe 字符还原、去空白、补 padding。
    static func decodeBase64Tolerant(_ text: String) -> Data? {
        var cleaned = String(text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .filter { !$0.isWhitespace })
        guard !cleaned.isEmpty else { return nil }
        let remainder = cleaned.count % 4
        if remainder == 1 { return nil } // 不可能是合法 base64
        if remainder > 0 {
            cleaned += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: cleaned)
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let value = String(text[range])
        return value.isEmpty ? nil : value
    }

    // MARK: 会话刷新与内存缓存
    //
    // refresh_token 会轮换：刷新成功后旧 token 可能立即作废。现有
    // browse/playURL 以 throws 返回 (结果, updatedSecrets)，业务失败
    // 抛错时 updatedSecrets 随之丢失——若 View 层没来得及落盘，
    // 新 refreshToken 就丢了。故本文件内加内存会话缓存：以旧/新
    // refreshToken 的哈希为键保存最新 secrets，后续调用先认领缓存
    // 里的轮换链，业务失败也不丢（进程内）。跨进程（刷新后未落盘
    // 即被杀）仍依赖 View 层拿到 updatedSecrets 立即落盘，主线另改。

    private static let sessionCacheLock = NSLock()
    private static var sessionCache: [String: [String: String]] = [:]

    /// 缓存键：refreshToken 的哈希（不存明文键、不进日志）。
    private static func cacheKey(forRefreshToken token: String) -> String {
        deviceHash(token)
    }

    private static func storeSessionCache(oldRefresh: String?,
                                          secrets: [String: String]) {
        sessionCacheLock.lock()
        defer { sessionCacheLock.unlock() }
        if let oldRefresh, !oldRefresh.isEmpty {
            sessionCache[cacheKey(forRefreshToken: oldRefresh)] = secrets
        }
        if let newRefresh = secrets["refreshToken"], !newRefresh.isEmpty {
            sessionCache[cacheKey(forRefreshToken: newRefresh)] = secrets
        }
    }

    /// 若缓存里有该 refreshToken 的轮换后继 secrets，认领合并
    /// （缓存覆盖入参，入参独有字段如 ownerId 保留）。
    static func adoptCachedSecrets(_ secrets: [String: String]) -> [String: String] {
        guard let refresh = secrets["refreshToken"], !refresh.isEmpty else {
            return secrets
        }
        sessionCacheLock.lock()
        let cached = sessionCache[cacheKey(forRefreshToken: refresh)]
        sessionCacheLock.unlock()
        guard let cached else { return secrets }
        var merged = secrets
        for (key, value) in cached { merged[key] = value }
        return merged
    }

    /// drive 选择：resource > default > backup，跳过空值与 "NO_ID"。
    static func selectDriveId(json: [String: Any]) -> String? {
        for key in ["resource_drive_id", "default_drive_id", "backup_drive_id"] {
            if let value = json.str(key)?.trimmingCharacters(in: .whitespaces),
               !value.isEmpty, value != "NO_ID" {
                return value
            }
        }
        return nil
    }

    static func isValidDriveId(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces) else {
            return false
        }
        return !value.isEmpty && value != "NO_ID"
    }

    /// 会话到期时刻：expires_in 缺失/非正时默认 7200s。
    static func sessionExpiry(now: Date, expiresIn: TimeInterval?) -> Date {
        let ttl = (expiresIn != nil && expiresIn! > 0) ? expiresIn! : defaultExpiresIn
        return now.addingTimeInterval(ttl)
    }

    /// 是否新鲜：到期前 300s 内视为需刷新。
    static func isSessionFresh(expiresAt: Date?, now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) > sessionRefreshMargin
    }

    private static func secretsExpiry(_ secrets: [String: String]) -> Date? {
        guard let raw = secrets["accessTokenExpiresAt"],
              let epoch = TimeInterval(raw) else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    private static func hasFreshSession(_ secrets: [String: String]) -> Bool {
        guard let access = secrets["accessToken"], !access.isEmpty,
              isValidDriveId(secrets["driveId"]) else { return false }
        return isSessionFresh(expiresAt: secretsExpiry(secrets))
    }

    /// 用 refresh_token 换 access_token + drive_id（写回 secrets，
    /// 含轮换后的新 refreshToken、ownerId、accessTokenExpiresAt）。
    /// 缓存/入参会话仍新鲜且非 force 时直接返回，不发请求。
    /// force 用于业务接口 401 后强制刷新。
    static func refreshSession(secrets input: [String: String],
                               force: Bool = false) async throws -> [String: String] {
        let base = adoptCachedSecrets(input)
        if !force, hasFreshSession(base) { return base }
        guard let refresh = base["refreshToken"], !refresh.isEmpty else {
            throw CloudError.notLoggedIn
        }
        let resp = try await CloudHTTP.request(
            "https://auth.aliyundrive.com/v2/account/token", method: "POST",
            headers: apiHeaders(secrets: base, includeAuth: false),
            jsonBody: ["grant_type": "refresh_token", "refresh_token": refresh])
        guard resp.status == 200, let json = resp.json,
              let access = json.str("access_token"), !access.isEmpty else {
            if isRefreshAuthFailure(status: resp.status, json: resp.json) {
                throw CloudError.message("授权已过期，请重新扫码登录")
            }
            throw CloudError.http(resp.status,
                                  resp.json?.str("message") ?? "阿里云盘授权刷新失败")
        }
        var updated = base
        updated["accessToken"] = access
        if let newRefresh = json.str("refresh_token"), !newRefresh.isEmpty {
            updated["refreshToken"] = newRefresh
        }
        if let driveId = selectDriveId(json: json) {
            updated["driveId"] = driveId
        } else if !isValidDriveId(updated["driveId"]) {
            updated.removeValue(forKey: "driveId")
        }
        if let userName = json.str("user_name") { updated["userName"] = userName }
        if let userId = json.str("user_id") ?? json.str("userId"), !userId.isEmpty {
            updated["userId"] = userId
            updated["ownerId"] = "ali:uid:\(userId)"
        }
        let expiry = sessionExpiry(now: Date(),
                                   expiresIn: json.int64("expires_in").map { TimeInterval($0) })
        updated["accessTokenExpiresAt"] = String(Int64(expiry.timeIntervalSince1970))
        // 先入缓存再做后续校验：即使下面抛错，轮换链也不丢。
        storeSessionCache(oldRefresh: refresh, secrets: updated)
        guard isValidDriveId(updated["driveId"]) else {
            throw CloudError.message("阿里云盘未找到可用云盘空间，请重新扫码登录")
        }
        return updated
    }

    /// 确保会话新鲜；返回 (可用 secrets, 需回传落盘的 updatedSecrets?)。
    private static func ensureSession(secrets input: [String: String])
        async throws -> ([String: String], [String: String]?) {
        let adopted = adoptCachedSecrets(input)
        if hasFreshSession(adopted) {
            return (adopted, adopted == input ? nil : adopted)
        }
        do {
            let refreshed = try await refreshSession(secrets: adopted)
            return (refreshed, refreshed == input ? nil : refreshed)
        } catch {
            // 刷新失败（网络/5xx/授权过期）但手里还有 access_token：
            // 先拿旧 token 试业务接口，401 时上层会 force 刷新并
            // 给出准确失效文案，不因刷新接口抖动直接断浏览/播放。
            if let access = adopted["accessToken"], !access.isEmpty,
               isValidDriveId(adopted["driveId"]) {
                return (adopted, adopted == input ? nil : adopted)
            }
            throw error
        }
    }

    // MARK: 请求头（安卓对齐）

    /// 24 字符哈希（FNV-1a 三种子拼接），由 refreshToken 派生，
    /// 只用于 x-device-id 与缓存键，不落日志。
    static func deviceHash(_ seed: String) -> String {
        let bytes = Array(seed.utf8)
        var result = ""
        for salt: UInt64 in [0xcbf29ce484222325, 0x84222325cbf29ce4, 0x9e3779b97f4a7c15] {
            var hash = salt
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            result += String(String(format: "%016llx", hash).prefix(8))
        }
        return result
    }

    static func deviceId(refreshToken: String) -> String {
        "marco|\(deviceHash(refreshToken))"
    }

    static func apiHeaders(secrets: [String: String],
                           includeAuth: Bool = true) -> [String: String] {
        var headers = [
            "X-Canary": "client=Android,app=adrive,version=v4.1.4",
            "x-device-id": deviceId(refreshToken: secrets["refreshToken"] ?? ""),
            "Referer": referer,
            "User-Agent": CloudHTTP.qrDesktopUA,
        ]
        if includeAuth {
            headers["Authorization"] = "Bearer \(secrets["accessToken"] ?? "")"
        }
        return headers
    }

    // MARK: 失效判定（纯函数）

    /// code 归一化后是否含 token/unauthorized/accessdenied。
    static func isAuthCode(_ code: String?) -> Bool {
        guard let code else { return false }
        let normalized = code.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        return normalized.contains("token")
            || normalized.contains("unauthorized")
            || normalized.contains("accessdenied")
    }

    /// 业务接口失效：HTTP 401，或 code/error_code 含 token 类关键词。
    static func isAuthFailure(status: Int, json: [String: Any]?) -> Bool {
        if status == 401 { return true }
        guard let json else { return false }
        return isAuthCode(json.str("code")) || isAuthCode(json.str("error_code"))
    }

    /// 刷新接口失效：HTTP 400/401 且 code/message 为 token 类
    /// （含 invalid_grant）。5xx 等不判失效，避免误导重扫。
    static func isRefreshAuthFailure(status: Int, json: [String: Any]?) -> Bool {
        guard status == 400 || status == 401 else { return false }
        guard let json else { return status == 401 }
        if isAuthCode(json.str("code")) || isAuthCode(json.str("error_code")) {
            return true
        }
        let text = [json.str("code"), json.str("message")]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        return text.contains("token") || text.contains("invalid_grant")
            || text.contains("unauthorized") || text.contains("accessdenied")
            || text.contains("access_denied")
    }

    // MARK: 浏览（marker 分页）

    /// 列表请求 body（精简字段，安卓对齐）：首屏无 marker。
    static func listRequestBody(driveId: String, parentId: String?,
                                marker: String?) -> [String: Any] {
        var body: [String: Any] = [
            "drive_id": driveId,
            "parent_file_id": parentId ?? "root",
            "limit": 100,
            "order_by": "name",
            "order_direction": "ASC",
        ]
        if let marker, !marker.isEmpty { body["marker"] = marker }
        return body
    }

    /// 分页合并：按 id 去重保序（marker 重叠页不重复出条目）。
    static func mergeListPages(_ pages: [[CloudItem]]) -> [CloudItem] {
        var seen = Set<String>()
        var merged: [CloudItem] = []
        for page in pages {
            for item in page where seen.insert(item.id).inserted {
                merged.append(item)
            }
        }
        return merged
    }

    /// parentId 为空 = 根目录 "root"。
    static func browse(account: CloudAccount, parentId: String?)
        async throws -> (items: [CloudItem], updatedSecrets: [String: String]?) {
        var (secrets, updated) = try await ensureSession(secrets: account.secrets)
        do {
            return (try await listAll(secrets: secrets, parentId: parentId), updated)
        } catch is SessionExpiredSignal {
            secrets = try await refreshSession(secrets: secrets, force: true)
            updated = secrets
            do {
                return (try await listAll(secrets: secrets, parentId: parentId), updated)
            } catch is SessionExpiredSignal {
                throw CloudError.notLoggedIn
            }
        }
    }

    private static func listAll(secrets: [String: String],
                                parentId: String?) async throws -> [CloudItem] {
        var pages: [[CloudItem]] = []
        var marker: String?
        var seenMarkers = Set<String>()
        for _ in 0..<maxListPages {
            let resp = try await CloudHTTP.request(
                "\(apiBase)/adrive/v3/file/list", method: "POST",
                headers: apiHeaders(secrets: secrets),
                jsonBody: listRequestBody(driveId: secrets["driveId"] ?? "",
                                          parentId: parentId, marker: marker))
            if isAuthFailure(status: resp.status, json: resp.json) {
                throw SessionExpiredSignal()
            }
            guard resp.status == 200, let json = resp.json else {
                throw CloudError.http(resp.status,
                                      resp.json?.str("message") ?? "阿里云盘加载失败")
            }
            let pageItems = parseList(json: json)
            pages.append(pageItems)
            guard let next = json.str("next_marker"), !next.isEmpty,
                  next != marker, !seenMarkers.contains(next),
                  !pageItems.isEmpty else { break }
            seenMarkers.insert(next)
            marker = next
        }
        return mergeListPages(pages)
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

    // MARK: 播放（原画优先，转码兜底）

    static func playURL(account: CloudAccount, item: CloudItem)
        async throws -> (result: PlayResult, updatedSecrets: [String: String]?) {
        var (secrets, updated) = try await ensureSession(secrets: account.secrets)
        do {
            return (try await playOnce(secrets: secrets, item: item), updated)
        } catch is SessionExpiredSignal {
            secrets = try await refreshSession(secrets: secrets, force: true)
            updated = secrets
            do {
                return (try await playOnce(secrets: secrets, item: item), updated)
            } catch is SessionExpiredSignal {
                throw CloudError.notLoggedIn
            }
        }
    }

    private static func playOnce(secrets: [String: String],
                                 item: CloudItem) async throws -> PlayResult {
        let driveId = secrets["driveId"] ?? ""
        var downloadStatus = 0
        var downloadMessage: String?
        do {
            let resp = try await CloudHTTP.request(
                "\(apiBase)/v2/file/get_download_url", method: "POST",
                headers: apiHeaders(secrets: secrets),
                jsonBody: ["drive_id": driveId, "file_id": item.id,
                           "expire_sec": 14400])
            if isAuthFailure(status: resp.status, json: resp.json) {
                throw SessionExpiredSignal()
            }
            if resp.status == 200, let url = resp.json?.str("url"), !url.isEmpty {
                return PlayResult(url: url, headers: [
                    "Referer": referer,
                    "User-Agent": CloudHTTP.qrDesktopUA,
                ])
            }
            downloadStatus = resp.status
            downloadMessage = resp.json?.str("message")
        } catch is SessionExpiredSignal {
            throw SessionExpiredSignal()
        } catch {
            downloadMessage = "获取直链失败"
        }
        // 原画失败兜底转码档位（live_transcoding）。
        let preview = try await CloudHTTP.request(
            "\(apiBase)/v2/file/get_video_preview_play_info", method: "POST",
            headers: apiHeaders(secrets: secrets),
            jsonBody: ["drive_id": driveId, "file_id": item.id,
                       "category": "live_transcoding",
                       "get_subtitle_info": true,
                       "url_expire_sec": 14400])
        if isAuthFailure(status: preview.status, json: preview.json) {
            throw SessionExpiredSignal()
        }
        if preview.status == 200, let json = preview.json,
           let url = parsePreviewPlayURL(json: json) {
            return PlayResult(url: url, headers: [
                "Referer": referer,
                "User-Agent": CloudHTTP.qrDesktopUA,
            ], format: "m3u8")
        }
        throw CloudError.http(downloadStatus,
                              downloadMessage
                                ?? preview.json?.str("message")
                                ?? "获取直链失败")
    }

    /// 转码档位解析（纯函数）：live_transcoding_task_list 里取
    /// 最高档位 url（height 优先，其次 template_id 档位名）。
    static func parsePreviewPlayURL(json: [String: Any]) -> String? {
        var tasks: [[String: Any]] = []
        let containers = [json.dict("video_preview_play_info"),
                          json.dict("preview_play_info"), json]
        for container in containers {
            guard let container else { continue }
            tasks += container.array("live_transcoding_task_list")
        }
        var best: (score: Int, url: String)?
        for task in tasks {
            guard let url = task.str("url"), !url.isEmpty else { continue }
            let score: Int
            if let height = task.int64("height"), height > 0 {
                score = Int(height)
            } else {
                switch (task.str("template_id") ?? "").uppercased() {
                case let t where t.contains("FHD") || t.contains("1080"): score = 1080
                case let t where t.contains("HD") || t.contains("720"): score = 720
                case let t where t.contains("SD") || t.contains("480"): score = 480
                case let t where t.contains("LD") || t.contains("360"): score = 360
                default: score = 0
                }
            }
            if best == nil || score > best!.score {
                best = (score, url)
            }
        }
        return best?.url
    }
}

// MARK: - 百度网盘
//
// 扫码：passport.baidu.com/v2/api/getqrcode → channel/unicast 长轮询 →
// qrbdusslogin 换 BDUSS/STOKEN Cookie（主链已与安卓对齐）。
// 列表：pan.baidu.com/api/list（start/limit 分页，不带 bdstoken 等）。
// 直链两步：/api/filemetas?dlink=1 取 dlink → d.pcs.baidu.com
// locatedownload 取原画 urls；失败兜底 /api/streaming 转码线；
// 旧 yunData 签名路径保留作最后兜底（取舍：新路径未真机验证前
// 不删旧路径，代价是兜底时多一次首页 HTML 请求；新路径验证
// 稳定后可删 yunData/downloadSign 一并瘦身）。
// PlayResult 单 URL 无多线字段，故原画/转码只做失败兜底。

enum BaiduPan {
    private static let qrHeaders = ["Referer": "https://pan.baidu.com/"]
    /// 媒体请求 UA（安卓对齐）。加速层 provider 识别靠 "netdisk"
    /// 子串，必须保留；播放头同时带 Cookie + Referer pan.baidu.com/。
    static let mediaUA = "netdisk;P2SP;2.2.91.136;android-android"
    /// 列表分页上限（100 条/页），防 has_more 死循环。
    static let maxListPages = 100

    /// 登录失效内部信号：携带 errno/HTTP 状态，顶层转用户文案。
    private struct AuthSignal: Error {
        var errno: Int?
        var status: Int
    }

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
        guard let channel = parseChannel(json) else {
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
            guard let bduss = channel.str("v") ?? channel.str("bduss")
                    ?? channel.str("ticket"), !bduss.isEmpty else {
                return (.waiting, nil)
            }
            session.cookieJar.cachedTicket = bduss
            return (.confirmed, try await exchange(bduss: bduss, session: session))
        }
    }

    /// channel_v 双形态解析（纯函数）：字符串（JSON 文本）与对象
    /// 形态都认；v 字段同理兜底。字符串里再套一层 JSON 字符串也解。
    static func parseChannel(_ json: [String: Any]) -> [String: Any]? {
        for key in ["channel_v", "v"] {
            if let dict = json.dict(key) { return dict }
            if let text = json.str(key), !text.isEmpty,
               let parsed = parseJSONObjectText(text) {
                return parsed
            }
        }
        return nil
    }

    private static func parseJSONObjectText(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        if let dict = object as? [String: Any] { return dict }
        if let inner = object as? String, inner != text {
            return parseJSONObjectText(inner)
        }
        return nil
    }

    /// bduss 换完整 Cookie 并校验（安卓顺序）：qrbdusslogin 收
    /// BDUSS/STOKEN/PTOKEN → pan 首页补 Cookie → membership 校验 uk。
    /// secrets 同时写 ownerId=baidu:uk:<uk>。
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
        return ["cookie": jar.cookieHeader, "ownerId": "baidu:uk:\(uk)"]
    }

    private static func cookie(account: CloudAccount) throws -> String {
        let raw = account.secrets["cookie"] ?? ""
        if raw.isEmpty { throw CloudError.notLoggedIn }
        // 手动粘贴可能只是 BDUSS 值。
        return raw.contains("BDUSS=") ? raw : "BDUSS=\(raw)"
    }

    // MARK: 失效判定（纯函数）

    /// 登录失效 errno 集合（安卓对齐）。
    static func isAuthErrno(_ errno: Int?) -> Bool {
        guard let errno else { return false }
        return [-6, 110, 111, -3].contains(errno)
    }

    /// 失效判定：errno 在失效集合，或 HTTP 401/403。
    static func isAuthFailure(status: Int, errno: Int?) -> Bool {
        status == 401 || status == 403 || isAuthErrno(errno)
    }

    /// 响应 errno 提取：errno 优先，PCS 接口用 error_code。
    static func extractErrno(json: [String: Any]?) -> Int? {
        json?.int("errno") ?? json?.int("error_code")
    }

    /// 失效文案带 errno（CloudError.notLoggedIn 无 payload，
    /// 故用 message 承载 errno，文案口径与 notLoggedIn 一致）。
    static func authError(errno: Int?, status: Int) -> CloudError {
        if let errno {
            return .message("登录已失效（errno=\(errno)），请重新扫码登录")
        }
        return .message("登录已失效（HTTP \(status)），请重新扫码登录")
    }

    private static func checkAuth(status: Int, json: [String: Any]?) throws {
        let errno = extractErrno(json: json)
        if isAuthFailure(status: status, errno: errno) {
            throw AuthSignal(errno: errno, status: status)
        }
    }

    /// 响应 uk 提取（顶层 uk 或 user_info.uk，数字/字符串都认）。
    static func extractUk(json: [String: Any]?) -> Int64? {
        guard let json else { return nil }
        if let uk = json.int64("uk"), uk > 0 { return uk }
        if let uk = json.dict("user_info")?.int64("uk"), uk > 0 { return uk }
        return nil
    }

    /// uk 变化时生成 updatedSecrets（ownerId=baidu:uk:<uk>），
    /// 无变化返回 nil。
    static func updatedSecrets(account: CloudAccount,
                               uk: Int64?) -> [String: String]? {
        guard let uk, uk > 0 else { return nil }
        let ownerId = "baidu:uk:\(uk)"
        guard account.secrets["ownerId"] != ownerId else { return nil }
        var updated = account.secrets
        updated["ownerId"] = ownerId
        return updated
    }

    static func mediaHeaders(cookie: String) -> [String: String] {
        ["User-Agent": mediaUA,
         "Cookie": cookie,
         "Referer": "https://pan.baidu.com/"]
    }

    // MARK: 浏览（start/limit 分页）

    /// 列表 URL（安卓对齐）：不带 bdstoken/channel/app_id/clienttype。
    static func listPageURL(dir: String, page: Int) -> String {
        "https://pan.baidu.com/api/list?dir=\(CloudHTTP.percentEncode(dir))"
            + "&order=name&desc=0&start=\(page * 100)&limit=100&web=1&showempty=0"
    }

    /// has_more 双形态：数字 1 / 布尔 true / 字符串 "1"。
    static func hasMore(json: [String: Any]) -> Bool {
        if json.bool("has_more") { return true }
        if let value = json.int("has_more") { return value != 0 }
        return json.str("has_more") == "1"
    }

    /// 分页合并：按 id（path）去重保序。
    static func mergeListPages(_ pages: [[CloudItem]]) -> [CloudItem] {
        var seen = Set<String>()
        var merged: [CloudItem] = []
        for page in pages {
            for item in page where seen.insert(item.id).inserted {
                merged.append(item)
            }
        }
        return merged
    }

    /// parentId 为目录 path，空 = 根 "/"。带 updatedSecrets 版本：
    /// 列表响应 uk 写入 ownerId 回传（主线接线 CloudService 后落盘）。
    static func browseWithUpdatedSecrets(account: CloudAccount, parentId: String?)
        async throws -> (items: [CloudItem], updatedSecrets: [String: String]?) {
        let cookie = try cookie(account: account)
        let dir = parentId ?? "/"
        var pages: [[CloudItem]] = []
        var uk: Int64?
        do {
            for page in 0..<maxListPages {
                let resp = try await CloudHTTP.request(
                    listPageURL(dir: dir, page: page),
                    headers: ["Cookie": cookie,
                              "Referer": "https://pan.baidu.com/disk/home"])
                try checkAuth(status: resp.status, json: resp.json)
                guard let json = resp.json else {
                    throw CloudError.http(resp.status, "百度网盘加载失败")
                }
                let errno = extractErrno(json: json) ?? -1
                guard errno == 0 else {
                    throw CloudError.message("百度网盘加载失败（errno \(errno)）")
                }
                if uk == nil { uk = extractUk(json: json) }
                let pageItems = parseList(json: json)
                pages.append(pageItems)
                // has_more 拉全；空页或达上限即停（防死循环，
                // 达上限时返回已拉部分不抛错）。
                guard hasMore(json: json), !pageItems.isEmpty else { break }
            }
        } catch let signal as AuthSignal {
            throw authError(errno: signal.errno, status: signal.status)
        }
        return (mergeListPages(pages), updatedSecrets(account: account, uk: uk))
    }

    /// 旧签名包装（CloudService 现接线）：丢弃 updatedSecrets。
    /// 主线改接 browseWithUpdatedSecrets 后 uk 才能落盘。
    static func browse(account: CloudAccount, parentId: String?) async throws -> [CloudItem] {
        try await browseWithUpdatedSecrets(account: account, parentId: parentId).items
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

    // MARK: 直链（filemetas → locatedownload 原画，转码/旧签名兜底）

    static func filemetasURL(fsId: String) -> String {
        "https://pan.baidu.com/api/filemetas?dlink=1"
            + "&fsids=\(CloudHTTP.percentEncode("[\(fsId)]"))"
    }

    /// filemetas 解析（纯函数）：info[].dlink（及 info[].path）。
    static func parseFilemetas(json: [String: Any]) -> (dlink: String?, path: String?) {
        for info in json.array("info") {
            let dlink = info.str("dlink")
            if let dlink, !dlink.isEmpty {
                return (dlink, info.str("path"))
            }
        }
        return (nil, json.array("info").first?.str("path"))
    }

    static func locatedownloadURL(path: String) -> String {
        "https://d.pcs.baidu.com/rest/2.0/pcs/file?method=locatedownload"
            + "&app_id=250528&ver=4.0&path=\(CloudHTTP.percentEncode(path))"
    }

    /// locatedownload 解析（纯函数）：urls[].url 第一个非空。
    static func parseLocatedownloadURL(json: [String: Any]) -> String? {
        for entry in json.array("urls") {
            if let url = entry.str("url"), !url.isEmpty { return url }
        }
        if let url = json.str("url"), !url.isEmpty { return url }
        return nil
    }

    /// 转码线 URL（M3U8_AUTO_1080）。
    static func streamingURL(path: String) -> String {
        "https://pan.baidu.com/api/streaming?path=\(CloudHTTP.percentEncode(path))"
            + "&app_id=250528&clienttype=0&type=M3U8_AUTO_1080&vip=2"
    }

    /// 带 updatedSecrets 版本：播放链响应 uk 写入 ownerId 回传。
    static func playURLWithUpdatedSecrets(account: CloudAccount, item: CloudItem)
        async throws -> (result: PlayResult, updatedSecrets: [String: String]?) {
        let cookie = try cookie(account: account)
        do {
            let (result, uk) = try await playInternal(cookie: cookie, item: item)
            return (result, updatedSecrets(account: account, uk: uk))
        } catch let signal as AuthSignal {
            throw authError(errno: signal.errno, status: signal.status)
        }
    }

    /// 旧签名包装（CloudService 现接线）：丢弃 updatedSecrets。
    /// 主线改接 playURLWithUpdatedSecrets 后 uk 才能落盘。
    static func playURL(account: CloudAccount, item: CloudItem) async throws -> PlayResult {
        try await playURLWithUpdatedSecrets(account: account, item: item).result
    }

    private static func playInternal(cookie: String, item: CloudItem)
        async throws -> (PlayResult, Int64?) {
        // item.id 为 path、playKey 为 fs_id（parseList 约定）；
        // 历史条目可能互换，按形态识别。
        var path: String? = item.id.hasPrefix("/") ? item.id
            : (item.playKey.hasPrefix("/") ? item.playKey : nil)
        let fsId: String? = item.playKey.allSatisfy({ $0.isNumber }) && !item.playKey.isEmpty
            ? item.playKey
            : (item.id.allSatisfy({ $0.isNumber }) && !item.id.isEmpty ? item.id : nil)
        var uk: Int64?
        var dlink: String?
        var lastErrno: Int?

        // 第一步：filemetas 取 dlink（失效 errno 直接抛，不兜底掩盖）。
        if let fsId {
            do {
                let resp = try await CloudHTTP.request(
                    filemetasURL(fsId: fsId),
                    headers: ["Cookie": cookie,
                              "Referer": "https://pan.baidu.com/disk/home"])
                try checkAuth(status: resp.status, json: resp.json)
                if let json = resp.json {
                    lastErrno = extractErrno(json: json)
                    uk = extractUk(json: json)
                    let parsed = parseFilemetas(json: json)
                    dlink = parsed.dlink
                    if path == nil { path = parsed.path }
                }
            } catch let signal as AuthSignal {
                throw signal
            } catch {
                // 网络层失败不阻断后续 locatedownload/转码/旧签名兜底。
            }
        }

        // 第二步：locatedownload 取原画 urls。
        if let path {
            do {
                let resp = try await CloudHTTP.request(
                    locatedownloadURL(path: path),
                    headers: mediaHeaders(cookie: cookie))
                try checkAuth(status: resp.status, json: resp.json)
                if let json = resp.json {
                    lastErrno = extractErrno(json: json) ?? lastErrno
                    if uk == nil { uk = extractUk(json: json) }
                    if let url = parseLocatedownloadURL(json: json) {
                        return (PlayResult(url: url,
                                           headers: mediaHeaders(cookie: cookie)), uk)
                    }
                }
            } catch let signal as AuthSignal {
                throw signal
            } catch {
                // 网络层失败落 dlink/转码/旧签名兜底。
            }
        }

        // filemetas 的 dlink 本身可播（locatedownload 失败时）。
        if let dlink {
            return (PlayResult(url: dlink,
                               headers: mediaHeaders(cookie: cookie)), uk)
        }

        // 转码线兜底：先验活（200 + m3u8 头）再交付，
        // 验活失败才落到旧签名路径，不把死线交给播放器。
        if let path {
            let url = streamingURL(path: path)
            if let resp = try? await CloudHTTP.request(
                url, headers: mediaHeaders(cookie: cookie)) {
                try checkAuth(status: resp.status, json: resp.json)
                if resp.status == 200, resp.text.contains("#EXTM3U") {
                    return (PlayResult(url: url,
                                       headers: mediaHeaders(cookie: cookie),
                                       format: "m3u8"), uk)
                }
                lastErrno = extractErrno(json: resp.json) ?? lastErrno
            }
        }

        // 最后兜底：旧 yunData 签名路径（取舍见文件头注释）。
        if let fsId {
            let result = try await legacyPlayURL(cookie: cookie, fsId: fsId)
            return (result, uk)
        }
        if let lastErrno {
            throw CloudError.message("获取直链失败（errno \(lastErrno)）")
        }
        throw CloudError.message("获取直链失败")
    }

    // MARK: 旧签名路径（最后兜底，保留待新路径真机验证后删除）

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

    private static func legacyPlayURL(cookie: String, fsId: String) async throws -> PlayResult {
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
            let fidlist = CloudHTTP.percentEncode("[\(fsId)]")
            let url = "https://pan.baidu.com/api/download?sign=\(CloudHTTP.percentEncode(sign))"
                + "&timestamp=\(timestamp)&fidlist=\(fidlist)&type=dlink&channel=chunlei"
                + "&app_id=250528&clienttype=0&web=1&bdstoken=\(yun["bdstoken"] ?? "")"
            let resp = try await CloudHTTP.request(
                url, headers: ["Cookie": cookie, "Referer": "https://pan.baidu.com/disk/home"])
            try checkAuth(status: resp.status, json: resp.json)
            if let json = resp.json, json.int("errno") == 0,
               let dlink = json.array("dlink").first?.str("dlink") {
                return PlayResult(url: dlink, headers: mediaHeaders(cookie: cookie))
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
