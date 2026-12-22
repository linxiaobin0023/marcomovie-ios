import XCTest
@testable import MarcoMovie

final class CloudTests: XCTestCase {

    // MARK: 凭据加密落盘

    func testCloudAccountSecretsEncryptedRoundTrip() throws {
        let account = CloudAccount(kind: .quark, name: "夸克",
                                   secrets: ["cookie": "__pus=secret-value; __kp=abc"])
        let data = try JSONEncoder().encode(account)
        let text = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("secret-value"), "密文不应包含明文凭据")
        XCTAssertTrue(text.contains("enc:v1:"))
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)
        XCTAssertEqual(decoded.secrets["cookie"], "__pus=secret-value; __kp=abc")
        XCTAssertEqual(decoded.kind, .quark)
    }

    func testCloudAccountEmptySecrets() throws {
        let account = CloudAccount(kind: .alist, name: "AList",
                                   serverURL: "http://localhost:5244")
        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)
        XCTAssertTrue(decoded.secrets.isEmpty)
    }

    // MARK: Emby/Jellyfin 解析

    func testParseEmbyItems() {
        let json: [String: Any] = ["Items": [
            ["Id": "1", "Name": "电影库", "Type": "CollectionFolder", "IsFolder": true],
            ["Id": "2", "Name": "沙丘", "Type": "Movie", "IsFolder": false,
             "MediaSources": [["Size": 123456789]]],
            ["Name": "缺 Id 应跳过"],
        ]]
        let items = MediaServerClient.parseEmbyItems(json: json, base: "http://nas:8096", token: "tok")
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertFalse(items[1].isFolder)
        XCTAssertTrue(items[1].isVideo)
        XCTAssertEqual(items[1].size, 123456789)
        XCTAssertTrue(items[1].thumbnailURL?.contains("api_key=tok") == true)
    }

    // MARK: AList 解析

    func testParseAListItems() {
        let json: [String: Any] = ["code": 200, "data": ["content": [
            ["name": "剧集", "is_dir": true, "size": 0],
            ["name": "ep01.mkv", "is_dir": false, "size": 2048, "thumb": "http://x/t.jpg"],
        ]]]
        let items = MediaServerClient.parseAListItems(json: json, parentPath: "/media")
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "/media/剧集")
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].playKey, "/media/ep01.mkv")
        XCTAssertTrue(items[1].isVideo)
    }

    func testNormalizeBase() {
        XCTAssertEqual(MediaServerClient.normalizeBase("192.168.1.10:8096/"),
                       "http://192.168.1.10:8096")
        XCTAssertEqual(MediaServerClient.normalizeBase("https://emby.example.com///"),
                       "https://emby.example.com")
    }

    // MARK: 网盘列表解析

    func testParseAliyunList() {
        let json: [String: Any] = ["items": [
            ["file_id": "f1", "name": "文件夹", "type": "folder"],
            ["file_id": "f2", "name": "movie.mp4", "type": "file", "size": 999,
             "thumbnail": "https://x/t.jpg"],
        ]]
        let items = AliyunPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].size, 999)
    }

    func testParseBaiduList() {
        let json: [String: Any] = ["errno": 0, "list": [
            ["server_filename": "视频", "path": "/视频", "isdir": 1, "fs_id": 111],
            ["server_filename": "a.mkv", "path": "/a.mkv", "isdir": 0, "fs_id": 222,
             "size": 4096, "thumbs": ["url2": "https://x/2.jpg"]],
        ]]
        let items = BaiduPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].playKey, "222")
        XCTAssertEqual(items[1].thumbnailURL, "https://x/2.jpg")
    }

    func testParseQuarkList() {
        let json: [String: Any] = ["code": 0, "data": ["list": [
            ["fid": "a", "file_name": "目录", "dir": true],
            ["fid": "b", "file_name": "b.mp4", "dir": false, "size": 123],
        ]]]
        let items = QuarkPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].size, 123)
    }

    func testParse115List() {
        let json: [String: Any] = ["state": true, "data": [
            ["cid": "100", "n": "电影"],
            ["fid": "200", "n": "c.mkv", "pc": "pick123", "s": 8192],
        ]]
        let items = Pan115.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[0].id, "100")
        XCTAssertEqual(items[1].playKey, "pick123")
    }

    // MARK: 百度签名 / Cookie 合并

    func testBaiduDownloadSignDeterministic() {
        let sign = BaiduPan.downloadSign(sign1: "abc123", sign3: "keykey")
        XCTAssertFalse(sign.isEmpty)
        XCTAssertEqual(sign, BaiduPan.downloadSign(sign1: "abc123", sign3: "keykey"))
        XCTAssertNotEqual(sign, BaiduPan.downloadSign(sign1: "abc124", sign3: "keykey"))
        XCTAssertNotNil(Data(base64Encoded: sign))
    }

    func testMergeCookies() {
        let merged = CloudHTTP.mergeCookies(old: "BDUSS=old; BAIDUID=1",
                                            new: "BDUSS=new; STOKEN=2")
        XCTAssertTrue(merged.contains("BDUSS=new"))
        XCTAssertTrue(merged.contains("BAIDUID=1"))
        XCTAssertTrue(merged.contains("STOKEN=2"))
        XCTAssertFalse(merged.contains("BDUSS=old"))
    }

    func testQRCodeGeneration() {
        XCTAssertNotNil(CloudQRLoginView.makeQRCode("https://115.com/scan/dg-test"))
    }

    // MARK: 扫码网络错误（夸克 TLS 中断回归）

    func testTransientNetworkErrorClassification() {
        XCTAssertTrue(CloudHTTP.isTransientNetworkError(URLError(.timedOut)))
        XCTAssertTrue(CloudHTTP.isTransientNetworkError(URLError(.secureConnectionFailed)))
        XCTAssertTrue(CloudHTTP.isTransientNetworkError(URLError(.dnsLookupFailed)))
        XCTAssertTrue(CloudHTTP.isTransientNetworkError(URLError(.networkConnectionLost)))
        XCTAssertFalse(CloudHTTP.isTransientNetworkError(URLError(.cancelled)))
        XCTAssertFalse(CloudHTTP.isTransientNetworkError(URLError(.badURL)))
        XCTAssertFalse(CloudHTTP.isTransientNetworkError(CloudError.message("夸克二维码生成失败")))
    }

    func testChineseNetworkErrorMessage() {
        let tls = CloudHTTP.chineseMessage(for: URLError(.secureConnectionFailed))
        XCTAssertTrue(tls.contains("安全连接失败"))
        XCTAssertTrue(tls.contains("手动粘贴"))
        XCTAssertFalse(tls.contains("TLS error"))
        let timeout = CloudHTTP.chineseMessage(for: URLError(.timedOut))
        XCTAssertTrue(timeout.contains("网络超时"))
        XCTAssertFalse(timeout.contains("timed out"))
        XCTAssertEqual(CloudHTTP.chineseMessage(for: CloudError.message("夸克二维码生成失败")),
                       "夸克二维码生成失败")
    }

    // MARK: 扫码状态机（安卓对齐）

    func testCasStatusMapping() {
        // 夸克/UC：50004001 等待、50004002 过期（不是已扫码）、2000000 确认。
        XCTAssertEqual(QRLoginState.fromCasStatus(50004001), .waiting)
        XCTAssertEqual(QRLoginState.fromCasStatus(50004002), .expired)
        XCTAssertEqual(QRLoginState.fromCasStatus(2000000), .confirmed)
        XCTAssertEqual(QRLoginState.fromCasStatus(50004003), .waiting)
        XCTAssertEqual(QRLoginState.fromCasStatus(0), .waiting)
    }

    func testQRLoginDecision() {
        XCTAssertEqual(QRLoginDecision.decide(state: .waiting, secrets: nil),
                       .keepPolling)
        XCTAssertEqual(QRLoginDecision.decide(state: .scanned, secrets: nil),
                       .keepPolling)
        // confirmed + 凭据非空 → 保存并关弹窗。
        XCTAssertEqual(QRLoginDecision.decide(
            state: .confirmed, secrets: ["cookie": "__pus=abc"]),
            .saveAndDismiss)
        // confirmed 但凭据为空 → 不卡死，进入可点击刷新态。
        XCTAssertEqual(QRLoginDecision.decide(state: .confirmed, secrets: nil),
                       .failRefreshable)
        XCTAssertEqual(QRLoginDecision.decide(state: .confirmed, secrets: [:]),
                       .failRefreshable)
        XCTAssertEqual(QRLoginDecision.decide(
            state: .confirmed, secrets: ["cookie": "  "]),
            .failRefreshable)
        // expired/cancelled → 遮罩点击刷新。
        XCTAssertEqual(QRLoginDecision.decide(state: .expired, secrets: nil),
                       .expiredRefreshable)
        XCTAssertEqual(QRLoginDecision.decide(state: .cancelled, secrets: nil),
                       .expiredRefreshable)
    }

    func testQRLoginSuccessExitDecision() {
        // sheet 入口（播放弹窗/媒体库添加）保存后 dismiss 关弹窗；
        // 直达页不在 sheet 里 dismiss 是空操作，必须走自定义退出，
        // 否则登录成功后停在二维码页（2026-12-22 用户实测）。
        XCTAssertEqual(QRLoginSuccessExit.decide(hasCustomExit: false),
                       .dismissSheet)
        XCTAssertEqual(QRLoginSuccessExit.decide(hasCustomExit: true),
                       .customExit)
        XCTAssertEqual(QRLoginSuccessExit.successDisplayDelay, 0.8,
                       accuracy: 0.001)
        // 保存中/已成功后不再显示取消按钮。
        XCTAssertTrue(QRLoginSuccessExit.showsCancel(
            saving: false, succeeded: false))
        XCTAssertFalse(QRLoginSuccessExit.showsCancel(
            saving: true, succeeded: false))
        XCTAssertFalse(QRLoginSuccessExit.showsCancel(
            saving: false, succeeded: true))
    }

    func testQRLoginPollingRhythm() {
        XCTAssertEqual(QRLoginPolling.delay(isFirstPoll: true), 1.5)
        XCTAssertEqual(QRLoginPolling.delay(isFirstPoll: false), 3)
        XCTAssertEqual(QRLoginPolling.foregroundDelay, 0.08, accuracy: 0.001)
        XCTAssertEqual(QRLoginPolling.sessionTTL, 300)
    }

    func testQRLoginSessionLocalExpiry() {
        var session = QRLoginSession(qrContent: "x", qrImageURL: nil, context: [:])
        XCTAssertFalse(session.isLocallyExpired())
        session.createdAt = Date().addingTimeInterval(-301)
        XCTAssertTrue(session.isLocallyExpired())
    }

    func testQuarkQRURLMatchesAndroid() {
        let url = QuarkPan.qrURL(token: "tok en/+")
        XCTAssertTrue(url.hasPrefix("https://su.quark.cn/4_eMHBJ?"))
        XCTAssertTrue(url.contains(
            "uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmt"))
        XCTAssertTrue(url.contains("token=tok%20en%2F%2B"))
        XCTAssertTrue(url.contains("client_id=532"))
        XCTAssertTrue(url.contains("ssb=weblogin"))
        XCTAssertTrue(url.contains("uc_biz_str=S%3Acustom"))
        XCTAssertTrue(url.contains("OPT%3ASAREA%400"))
    }

    func testQuarkUsableCookie() {
        XCTAssertTrue(QuarkPan.isUsableCookie("__pus=abc; __kp=1"))
        XCTAssertTrue(QuarkPan.isUsableCookie("__puus=abc"))
        XCTAssertFalse(QuarkPan.isUsableCookie("__kp=1; __kps=2"))
        XCTAssertFalse(QuarkPan.isUsableCookie("__pus=; __kp=1"))
        XCTAssertFalse(QuarkPan.isUsableCookie(""))
    }

    func testQRLoginCookieJar() {
        let jar = QRLoginCookieJar()
        jar.absorb(cookieHeader: "BAIDUID=1; BDUSS=old")
        jar.absorb(cookieHeader: "BDUSS=new; STOKEN=s")
        XCTAssertEqual(jar.value(for: "BDUSS"), "new")
        XCTAssertEqual(jar.value(for: "BAIDUID"), "1")
        jar.put(name: "PTOKEN", value: "p")
        XCTAssertEqual(jar.value(for: "PTOKEN"), "p")
        jar.put(name: "EMPTY", value: "")
        XCTAssertNil(jar.value(for: "EMPTY"))
        XCTAssertNil(jar.cachedTicket)
        jar.cachedTicket = "ticket-1"
        XCTAssertEqual(jar.cachedTicket, "ticket-1")
    }
}
