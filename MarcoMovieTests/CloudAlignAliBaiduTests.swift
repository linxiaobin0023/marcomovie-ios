import XCTest
@testable import MarcoMovie

/// 线B：百度/阿里按安卓对齐的纯函数单测（全部假值，无凭据）。
final class CloudAlignAliBaiduTests: XCTestCase {

    // MARK: 百度 errno 判定

    func testBaiduAuthErrnoSet() {
        for errno in [-6, 110, 111, -3] {
            XCTAssertTrue(BaiduPan.isAuthErrno(errno), "errno \(errno) 应判失效")
            XCTAssertTrue(BaiduPan.isAuthFailure(status: 200, errno: errno))
        }
        for errno in [0, 1, -1, 31034] {
            XCTAssertFalse(BaiduPan.isAuthErrno(errno), "errno \(errno) 不应判失效")
        }
        XCTAssertFalse(BaiduPan.isAuthErrno(nil))
    }

    func testBaiduAuthFailureByHTTPStatus() {
        XCTAssertTrue(BaiduPan.isAuthFailure(status: 401, errno: 0))
        XCTAssertTrue(BaiduPan.isAuthFailure(status: 403, errno: nil))
        XCTAssertFalse(BaiduPan.isAuthFailure(status: 200, errno: 0))
        XCTAssertFalse(BaiduPan.isAuthFailure(status: 500, errno: nil))
    }

    func testBaiduAuthErrorCarriesErrno() {
        let text = BaiduPan.authError(errno: -6, status: 200).errorDescription ?? ""
        XCTAssertTrue(text.contains("errno=-6"))
        XCTAssertTrue(text.contains("重新扫码登录"))
        let httpText = BaiduPan.authError(errno: nil, status: 403).errorDescription ?? ""
        XCTAssertTrue(httpText.contains("403"))
    }

    func testBaiduExtractErrnoFallsBackToErrorCode() {
        XCTAssertEqual(BaiduPan.extractErrno(json: ["errno": -6]), -6)
        XCTAssertEqual(BaiduPan.extractErrno(json: ["error_code": 110]), 110)
        XCTAssertNil(BaiduPan.extractErrno(json: [:]))
        XCTAssertNil(BaiduPan.extractErrno(json: nil))
    }

    // MARK: 百度 channel_v 双形态

    func testBaiduParseChannelStringForm() {
        let json: [String: Any] = [
            "errno": 0,
            "channel_v": "{\"status\":1,\"v\":\"fake-ticket\"}",
        ]
        let channel = BaiduPan.parseChannel(json)
        XCTAssertEqual(channel?.int("status"), 1)
        XCTAssertEqual(channel?.str("v"), "fake-ticket")
    }

    func testBaiduParseChannelObjectForm() {
        let json: [String: Any] = [
            "errno": 0,
            "channel_v": ["status": 2],
        ]
        XCTAssertEqual(BaiduPan.parseChannel(json)?.int("status"), 2)
    }

    func testBaiduParseChannelVFallbackAndGarbage() {
        let json: [String: Any] = ["errno": 0, "v": "{\"status\":0}"]
        XCTAssertEqual(BaiduPan.parseChannel(json)?.int("status"), 0)
        XCTAssertNil(BaiduPan.parseChannel(["errno": 0, "channel_v": "not-json"]))
        XCTAssertNil(BaiduPan.parseChannel(["errno": 0]))
    }

    // MARK: 百度 filemetas / locatedownload 解析

    func testBaiduParseFilemetas() {
        let json: [String: Any] = [
            "errno": 0,
            "info": [["fs_id": 111, "path": "/电影/a.mkv",
                      "dlink": "https://d.pcs.baidu.com/fake-dlink"]],
        ]
        let parsed = BaiduPan.parseFilemetas(json: json)
        XCTAssertEqual(parsed.dlink, "https://d.pcs.baidu.com/fake-dlink")
        XCTAssertEqual(parsed.path, "/电影/a.mkv")
    }

    func testBaiduParseFilemetasMissingDlink() {
        let json: [String: Any] = ["errno": 0, "info": [["path": "/a.mkv"]]]
        let parsed = BaiduPan.parseFilemetas(json: json)
        XCTAssertNil(parsed.dlink)
        XCTAssertEqual(parsed.path, "/a.mkv")
        XCTAssertNil(BaiduPan.parseFilemetas(json: ["errno": -6]).dlink)
    }

    func testBaiduParseLocatedownloadURL() {
        let json: [String: Any] = [
            "urls": [["url": ""], ["url": "https://cdn.example.com/original.mkv"]],
        ]
        XCTAssertEqual(BaiduPan.parseLocatedownloadURL(json: json),
                       "https://cdn.example.com/original.mkv")
        XCTAssertNil(BaiduPan.parseLocatedownloadURL(json: ["urls": [[String: Any]]()]))
        XCTAssertNil(BaiduPan.parseLocatedownloadURL(json: [:]))
    }

    func testBaiduPlayURLsShape() {
        let meta = BaiduPan.filemetasURL(fsId: "111")
        XCTAssertTrue(meta.contains("/api/filemetas?dlink=1"))
        XCTAssertTrue(meta.contains("fsids=%5B111%5D"))

        let locate = BaiduPan.locatedownloadURL(path: "/电影/a b.mkv")
        XCTAssertTrue(locate.hasPrefix(
            "https://d.pcs.baidu.com/rest/2.0/pcs/file?method=locatedownload"))
        XCTAssertTrue(locate.contains("app_id=250528"))
        XCTAssertTrue(locate.contains("ver=4.0"))
        XCTAssertTrue(locate.contains("path=%2F"))
        XCTAssertFalse(locate.contains(" "))

        let streaming = BaiduPan.streamingURL(path: "/a.mkv")
        XCTAssertTrue(streaming.contains("/api/streaming?"))
        XCTAssertTrue(streaming.contains("type=M3U8_AUTO_1080"))
        XCTAssertTrue(streaming.contains("vip=2"))
    }

    func testBaiduMediaHeadersKeepNetdiskUA() {
        let headers = BaiduPan.mediaHeaders(cookie: "BDUSS=fake")
        XCTAssertEqual(headers["User-Agent"], "netdisk;P2SP;2.2.91.136;android-android")
        XCTAssertTrue((headers["User-Agent"] ?? "").contains("netdisk"))
        XCTAssertEqual(headers["Cookie"], "BDUSS=fake")
        XCTAssertEqual(headers["Referer"], "https://pan.baidu.com/")
    }

    // MARK: 百度列表分页

    func testBaiduListPageURLShape() {
        let url = BaiduPan.listPageURL(dir: "/电影", page: 2)
        XCTAssertTrue(url.contains("order=name&desc=0&start=200&limit=100"))
        XCTAssertTrue(url.contains("web=1&showempty=0"))
        XCTAssertFalse(url.contains("bdstoken"))
        XCTAssertFalse(url.contains("channel="))
        XCTAssertFalse(url.contains("app_id"))
        XCTAssertFalse(url.contains("clienttype"))
    }

    func testBaiduHasMoreForms() {
        XCTAssertTrue(BaiduPan.hasMore(json: ["has_more": 1]))
        XCTAssertTrue(BaiduPan.hasMore(json: ["has_more": true]))
        XCTAssertTrue(BaiduPan.hasMore(json: ["has_more": "1"]))
        XCTAssertFalse(BaiduPan.hasMore(json: ["has_more": 0]))
        XCTAssertFalse(BaiduPan.hasMore(json: [:]))
    }

    func testBaiduMergeListPagesDedupes() {
        let a = CloudItem(id: "/a.mkv", name: "a.mkv", isFolder: false)
        let b = CloudItem(id: "/b.mkv", name: "b.mkv", isFolder: false)
        let merged = BaiduPan.mergeListPages([[a, b], [b, a]])
        XCTAssertEqual(merged.map(\.id), ["/a.mkv", "/b.mkv"])
    }

    func testBaiduUpdatedSecretsOwnerId() {
        let account = CloudAccount(kind: .baidu, name: "百度",
                                   secrets: ["cookie": "BDUSS=fake"])
        XCTAssertEqual(BaiduPan.updatedSecrets(account: account, uk: 12345)?["ownerId"],
                       "baidu:uk:12345")
        XCTAssertNil(BaiduPan.updatedSecrets(account: account, uk: nil))
        XCTAssertNil(BaiduPan.updatedSecrets(account: account, uk: 0))
        let same = CloudAccount(kind: .baidu, name: "百度",
                                secrets: ["cookie": "BDUSS=fake",
                                          "ownerId": "baidu:uk:12345"])
        XCTAssertNil(BaiduPan.updatedSecrets(account: same, uk: 12345))
    }

    func testBaiduExtractUk() {
        XCTAssertEqual(BaiduPan.extractUk(json: ["uk": 999]), 999)
        XCTAssertEqual(BaiduPan.extractUk(json: ["user_info": ["uk": "888"]]), 888)
        XCTAssertNil(BaiduPan.extractUk(json: ["uk": 0]))
        XCTAssertNil(BaiduPan.extractUk(json: nil))
    }

    // MARK: 阿里 drive 选择

    func testAliSelectDrivePriority() {
        let all: [String: Any] = ["resource_drive_id": "r1",
                                  "default_drive_id": "d1",
                                  "backup_drive_id": "b1"]
        XCTAssertEqual(AliyunPan.selectDriveId(json: all), "r1")
        XCTAssertEqual(AliyunPan.selectDriveId(
            json: ["default_drive_id": "d1", "backup_drive_id": "b1"]), "d1")
        XCTAssertEqual(AliyunPan.selectDriveId(
            json: ["backup_drive_id": "b1"]), "b1")
    }

    func testAliSelectDriveSkipsNoIdAndEmpty() {
        let json: [String: Any] = ["resource_drive_id": "NO_ID",
                                   "default_drive_id": "",
                                   "backup_drive_id": "b1"]
        XCTAssertEqual(AliyunPan.selectDriveId(json: json), "b1")
        XCTAssertNil(AliyunPan.selectDriveId(
            json: ["resource_drive_id": "NO_ID", "default_drive_id": "NO_ID"]))
        XCTAssertNil(AliyunPan.selectDriveId(json: [:]))
        XCTAssertFalse(AliyunPan.isValidDriveId("NO_ID"))
        XCTAssertFalse(AliyunPan.isValidDriveId(nil))
        XCTAssertTrue(AliyunPan.isValidDriveId("d1"))
    }

    // MARK: 阿里 bizExt 容错

    private func bizExt(_ jsonText: String) -> String {
        Data(jsonText.utf8).base64EncodedString()
    }

    func testAliBizExtStandard() {
        let ext = bizExt("{\"pds_login_result\":{\"refreshToken\":\"fake-refresh\","
                         + "\"userId\":\"u123\"}}")
        let secrets = AliyunPan.parseBizExtSecrets(ext)
        XCTAssertEqual(secrets?["refreshToken"], "fake-refresh")
        XCTAssertEqual(secrets?["ownerId"], "ali:uid:u123")
        XCTAssertEqual(secrets?["userId"], "u123")
    }

    func testAliBizExtSnakeCaseAndNumericUserId() {
        let ext = bizExt("{\"pds_login_result\":{\"refresh_token\":\"fake-r2\","
                         + "\"user_id\":456}}")
        let secrets = AliyunPan.parseBizExtSecrets(ext)
        XCTAssertEqual(secrets?["refreshToken"], "fake-r2")
        XCTAssertEqual(secrets?["ownerId"], "ali:uid:456")
    }

    func testAliBizExtURLSafeMissingPadding() {
        // 构造含 +/ 的标准 base64，再转 URL-safe 并去掉 padding。
        var raw = bizExt("{\"pds_login_result\":{\"refreshToken\":\"fake>>??~~\","
                         + "\"userId\":\"u9\"}}")
        raw = raw.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let secrets = AliyunPan.parseBizExtSecrets(raw)
        XCTAssertEqual(secrets?["refreshToken"], "fake>>??~~")
        XCTAssertEqual(secrets?["ownerId"], "ali:uid:u9")
    }

    func testAliBizExtNestedJSONStringAndTopLevel() {
        let nested = bizExt("{\"pds_login_result\":"
                            + "\"{\\\"refreshToken\\\":\\\"fake-r3\\\"}\"}")
        XCTAssertEqual(AliyunPan.parseBizExtSecrets(nested)?["refreshToken"],
                       "fake-r3")
        let top = bizExt("{\"refresh_token\":\"fake-r4\",\"user_id\":\"u4\"}")
        XCTAssertEqual(AliyunPan.parseBizExtSecrets(top)?["ownerId"], "ali:uid:u4")
    }

    func testAliBizExtRegexFallbackOnBrokenJSON() {
        // JSON 截断无法解析时正则兜底（明文与 base64 两种形态）。
        let broken = "{\"pds_login_result\":{\"refreshToken\":\"fake-r5\","
            + "\"userId\":\"u5\""
        XCTAssertEqual(AliyunPan.parseBizExtSecrets(broken)?["refreshToken"],
                       "fake-r5")
        XCTAssertEqual(AliyunPan.parseBizExtSecrets(bizExt(broken))?["ownerId"],
                       "ali:uid:u5")
        XCTAssertNil(AliyunPan.parseBizExtSecrets("!!!not-base64!!!"))
        XCTAssertNil(AliyunPan.parseBizExtSecrets(bizExt("{\"foo\":1}")))
    }

    // MARK: 阿里失效判定

    func testAliAuthFailure() {
        XCTAssertTrue(AliyunPan.isAuthFailure(status: 401, json: nil))
        XCTAssertTrue(AliyunPan.isAuthFailure(
            status: 400, json: ["code": "AccessTokenInvalid"]))
        XCTAssertTrue(AliyunPan.isAuthFailure(
            status: 403, json: ["code": "Unauthorized"]))
        XCTAssertTrue(AliyunPan.isAuthFailure(
            status: 403, json: ["code": "AccessDenied"]))
        XCTAssertTrue(AliyunPan.isAuthFailure(
            status: 403, json: ["error_code": "access_denied"]))
        XCTAssertFalse(AliyunPan.isAuthFailure(
            status: 400, json: ["code": "InvalidParameter"]))
        XCTAssertFalse(AliyunPan.isAuthFailure(status: 500, json: nil))
        XCTAssertFalse(AliyunPan.isAuthFailure(status: 200, json: ["code": "ok"]))
    }

    func testAliRefreshAuthFailure() {
        XCTAssertTrue(AliyunPan.isRefreshAuthFailure(
            status: 400, json: ["code": "invalid_grant",
                                "message": "refresh token expired"]))
        XCTAssertTrue(AliyunPan.isRefreshAuthFailure(
            status: 401, json: ["code": "TokenExpired"]))
        XCTAssertTrue(AliyunPan.isRefreshAuthFailure(status: 401, json: nil))
        XCTAssertFalse(AliyunPan.isRefreshAuthFailure(status: 500, json: nil))
        XCTAssertFalse(AliyunPan.isRefreshAuthFailure(
            status: 400, json: ["code": "InvalidParameter"]))
        XCTAssertFalse(AliyunPan.isRefreshAuthFailure(
            status: 200, json: ["code": "invalid_grant"]))
    }

    // MARK: 阿里 marker 分页合并 / body

    func testAliMergeListPagesDedupes() {
        let a = CloudItem(id: "f1", name: "a.mkv", isFolder: false)
        let b = CloudItem(id: "f2", name: "b.mkv", isFolder: false)
        let c = CloudItem(id: "f3", name: "c.mkv", isFolder: false)
        let merged = AliyunPan.mergeListPages([[a, b], [b, c]])
        XCTAssertEqual(merged.map(\.id), ["f1", "f2", "f3"])
    }

    func testAliListRequestBodySlim() {
        let first = AliyunPan.listRequestBody(driveId: "d1", parentId: nil,
                                              marker: nil)
        XCTAssertEqual(first["drive_id"] as? String, "d1")
        XCTAssertEqual(first["parent_file_id"] as? String, "root")
        XCTAssertEqual(first["limit"] as? Int, 100)
        XCTAssertEqual(first["order_by"] as? String, "name")
        XCTAssertEqual(first["order_direction"] as? String, "ASC")
        XCTAssertNil(first["marker"])
        XCTAssertNil(first["fields"])
        XCTAssertNil(first["url_expire_sec"])

        let next = AliyunPan.listRequestBody(driveId: "d1", parentId: "folder1",
                                             marker: "marker-abc")
        XCTAssertEqual(next["parent_file_id"] as? String, "folder1")
        XCTAssertEqual(next["marker"] as? String, "marker-abc")
    }

    // MARK: 阿里会话新鲜度 / 请求头 / 转码解析

    func testAliSessionFreshnessMargin() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(AliyunPan.isSessionFresh(
            expiresAt: now.addingTimeInterval(3600), now: now))
        XCTAssertFalse(AliyunPan.isSessionFresh(
            expiresAt: now.addingTimeInterval(300), now: now))
        XCTAssertFalse(AliyunPan.isSessionFresh(
            expiresAt: now.addingTimeInterval(60), now: now))
        XCTAssertFalse(AliyunPan.isSessionFresh(expiresAt: nil, now: now))
        // expires_in 缺失默认 7200。
        XCTAssertEqual(AliyunPan.sessionExpiry(now: now, expiresIn: nil),
                       now.addingTimeInterval(7200))
        XCTAssertEqual(AliyunPan.sessionExpiry(now: now, expiresIn: 0),
                       now.addingTimeInterval(7200))
        XCTAssertEqual(AliyunPan.sessionExpiry(now: now, expiresIn: 1800),
                       now.addingTimeInterval(1800))
    }

    func testAliDeviceIdShapeAndHeaders() {
        let id = AliyunPan.deviceId(refreshToken: "fake-refresh-token")
        XCTAssertTrue(id.hasPrefix("marco|"))
        XCTAssertEqual(id.count, "marco|".count + 24)
        XCTAssertFalse(id.contains("fake-refresh-token"))
        XCTAssertEqual(id, AliyunPan.deviceId(refreshToken: "fake-refresh-token"))
        XCTAssertNotEqual(id, AliyunPan.deviceId(refreshToken: "other-token"))

        let headers = AliyunPan.apiHeaders(
            secrets: ["refreshToken": "fake-refresh-token",
                      "accessToken": "fake-access"])
        XCTAssertEqual(headers["X-Canary"],
                       "client=Android,app=adrive,version=v4.1.4")
        XCTAssertEqual(headers["x-device-id"], id)
        XCTAssertEqual(headers["Referer"], "https://www.aliyundrive.com/")
        XCTAssertTrue((headers["User-Agent"] ?? "").contains("Windows NT 10.0"))
        XCTAssertTrue((headers["User-Agent"] ?? "").contains("Chrome/126"))
        XCTAssertEqual(headers["Authorization"], "Bearer fake-access")
    }

    func testAliParsePreviewPlayURLPicksHighest() {
        let json: [String: Any] = [
            "video_preview_play_info": [
                "live_transcoding_task_list": [
                    ["template_id": "SD", "url": "https://cdn.example.com/sd.m3u8"],
                    ["template_id": "FHD", "url": "https://cdn.example.com/fhd.m3u8"],
                    ["template_id": "HD", "url": "https://cdn.example.com/hd.m3u8"],
                ],
            ],
        ]
        XCTAssertEqual(AliyunPan.parsePreviewPlayURL(json: json),
                       "https://cdn.example.com/fhd.m3u8")

        let byHeight: [String: Any] = [
            "video_preview_play_info": [
                "live_transcoding_task_list": [
                    ["height": 720, "url": "https://cdn.example.com/720.m3u8"],
                    ["height": 1080, "url": "https://cdn.example.com/1080.m3u8"],
                ],
            ],
        ]
        XCTAssertEqual(AliyunPan.parsePreviewPlayURL(json: byHeight),
                       "https://cdn.example.com/1080.m3u8")
        XCTAssertNil(AliyunPan.parsePreviewPlayURL(json: [:]))
    }
}
