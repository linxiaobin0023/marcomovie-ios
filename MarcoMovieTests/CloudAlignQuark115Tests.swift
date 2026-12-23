import XCTest
@testable import MarcoMovie

/// 夸克/UC/115 安卓对齐的纯函数单测（mock JSON 全假值，无真实凭据）。
/// 网络顺序/真机扫码不在此覆盖，边界见提交报告。
final class CloudAlignQuark115Tests: XCTestCase {

    // MARK: supportsBrowse

    func testUcSupportsBrowse() {
        XCTAssertTrue(CloudProviderKind.uc.supportsBrowse)
        for kind in CloudProviderKind.allCases {
            XCTAssertTrue(kind.supportsBrowse, "\(kind) 应支持浏览")
        }
    }

    // MARK: 115 Cookie 解析（data.cookie 三必填 + jar 兜底）

    func test115LoginCookieFromJsonObject() {
        let json: [String: Any] = ["state": "1", "data": ["cookie": [
            "CID": "cid-fake", "SEID": "seid-fake",
            "UID": "uid-fake", "KID": "kid-fake",
        ]]]
        XCTAssertEqual(
            CloudPanPure.pan115LoginCookie(json: json, jarCookie: ""),
            "CID=cid-fake; SEID=seid-fake; UID=uid-fake; KID=kid-fake")
    }

    func test115LoginCookieKidOptional() {
        let json: [String: Any] = ["state": 1, "data": ["cookie": [
            "CID": "c", "SEID": "s", "UID": "u",
        ]]]
        XCTAssertEqual(
            CloudPanPure.pan115LoginCookie(json: json, jarCookie: ""),
            "CID=c; SEID=s; UID=u")
    }

    func test115LoginCookieMissingRequiredReturnsNil() {
        let json: [String: Any] = ["state": "1", "data": ["cookie": [
            "CID": "c", "UID": "u",
        ]]]
        XCTAssertNil(CloudPanPure.pan115LoginCookie(json: json, jarCookie: ""))
    }

    func test115LoginCookieJarFillsMissingAndJsonWins() {
        let json: [String: Any] = ["state": "1", "data": ["cookie": [
            "CID": "json-cid", "UID": "json-uid",
        ]]]
        let jar = "CID=jar-cid; SEID=jar-seid; UID=jar-uid; KID=jar-kid"
        XCTAssertEqual(
            CloudPanPure.pan115LoginCookie(json: json, jarCookie: jar),
            "CID=json-cid; SEID=jar-seid; UID=json-uid; KID=jar-kid")
    }

    func test115LoginCookieJarOnlyFallback() {
        let jar = "UID=u1; CID=c1; SEID=s1"
        XCTAssertEqual(
            CloudPanPure.pan115LoginCookie(json: ["state": "1", "data": [:]],
                                           jarCookie: jar),
            "CID=c1; SEID=s1; UID=u1")
    }

    func test115LoginDecisionValidatesHttpAndState() {
        let good: [String: Any] = ["state": true, "data": ["cookie": [
            "CID": "c", "SEID": "s", "UID": "u",
        ]]]
        XCTAssertEqual(
            CloudPanPure.decide115Login(httpStatus: 200, json: good,
                                        jarCookie: ""),
            .cookie("CID=c; SEID=s; UID=u"))
        if case .failure = CloudPanPure.decide115Login(
            httpStatus: 500, json: good, jarCookie: "") {
        } else {
            XCTFail("HTTP 非 200 应失败")
        }
        let badState: [String: Any] = ["state": "0", "msg": "fake-error",
                                       "data": ["cookie": [
                                        "CID": "c", "SEID": "s", "UID": "u",
                                       ]]]
        if case .failure(let message) = CloudPanPure.decide115Login(
            httpStatus: 200, json: badState, jarCookie: "") {
            XCTAssertTrue(message.contains("fake-error"))
        } else {
            XCTFail("state != 1 应失败")
        }
    }

    // MARK: 115 轮询状态判定

    func test115PollWaitingScannedConfirmed() {
        XCTAssertEqual(
            CloudPanPure.decide115Poll(
                httpStatus: 200,
                json: ["state": "1", "code": 0, "data": ["status": 0]]),
            .waiting)
        XCTAssertEqual(
            CloudPanPure.decide115Poll(
                httpStatus: 200,
                json: ["state": 1, "data": ["status": "1"]]),
            .scanned)
        XCTAssertEqual(
            CloudPanPure.decide115Poll(
                httpStatus: 200,
                json: ["state": true, "data": ["status": 2]]),
            .confirmed)
    }

    func test115PollEmptyDataCodeZeroWaits() {
        XCTAssertEqual(
            CloudPanPure.decide115Poll(
                httpStatus: 200, json: ["state": "1", "code": 0]),
            .waiting)
        XCTAssertEqual(
            CloudPanPure.decide115Poll(
                httpStatus: 200,
                json: ["state": "1", "code": 0, "data": [:]]),
            .waiting)
        if case .failure = CloudPanPure.decide115Poll(
            httpStatus: 200, json: ["state": "1", "code": 99]) {
        } else {
            XCTFail("data 空且 code 非 0 应报错")
        }
    }

    func test115PollExpiredAndCancelledMerged() {
        for status in [-1, -2] {
            XCTAssertEqual(
                CloudPanPure.decide115Poll(
                    httpStatus: 200,
                    json: ["state": "1", "data": ["status": status]]),
                .expired("本次授权已取消或过期，请刷新二维码"))
        }
    }

    func test115PollUnknownStatusFails() {
        if case .failure(let message) = CloudPanPure.decide115Poll(
            httpStatus: 200,
            json: ["state": "1", "data": ["status": 7]]) {
            XCTAssertTrue(message.contains("115 返回了未知的扫码状态"))
            XCTAssertTrue(message.contains("status=7"))
        } else {
            XCTFail("未知 status 应报错，不装等待")
        }
    }

    func test115PollValidatesHttpAndState() {
        if case .failure(let message) = CloudPanPure.decide115Poll(
            httpStatus: 503, json: ["state": "1", "data": ["status": 0]]) {
            XCTAssertTrue(message.contains("HTTP 503"))
        } else {
            XCTFail("HTTP 非 200 应报错")
        }
        if case .failure = CloudPanPure.decide115Poll(
            httpStatus: 200, json: ["state": "0", "data": ["status": 0]]) {
        } else {
            XCTFail("state != 1 应报错")
        }
        if case .failure = CloudPanPure.decide115Poll(
            httpStatus: 200, json: nil) {
        } else {
            XCTFail("无 JSON 应报错")
        }
    }

    // MARK: 115 二维码域名校验 / token 解析

    func test115QRCodeURLValidation() {
        XCTAssertNotNil(CloudPanPure.validated115QRCodeURL(
            "https://115.com/scan/dg-fake"))
        XCTAssertNotNil(CloudPanPure.validated115QRCodeURL(
            "https://qrcodeapi.115.com/api/fake"))
        XCTAssertNil(CloudPanPure.validated115QRCodeURL(
            "http://115.com/scan/dg-fake"))
        XCTAssertNil(CloudPanPure.validated115QRCodeURL(
            "https://evil115.com/scan/dg-fake"))
        XCTAssertNil(CloudPanPure.validated115QRCodeURL(
            "https://115.com.evil.example/scan/dg-fake"))
        XCTAssertNil(CloudPanPure.validated115QRCodeURL(nil))
        XCTAssertNil(CloudPanPure.validated115QRCodeURL("not a url"))
    }

    func test115QRContentPrefersServerThenLocal() {
        XCTAssertEqual(
            CloudPanPure.pan115QRContent(
                data: ["qrcode": "https://qrcodeapi.115.com/fake-qr"],
                uid: "uid-fake"),
            "https://qrcodeapi.115.com/fake-qr")
        XCTAssertEqual(
            CloudPanPure.pan115QRContent(data: [:], uid: "uid-fake"),
            "https://115.com/scan/dg-uid-fake")
        XCTAssertEqual(
            CloudPanPure.pan115QRContent(
                data: ["qrcode": "https://evil.example/qr"], uid: "uid-fake"),
            "https://115.com/scan/dg-uid-fake")
    }

    func test115TokenParse() {
        let json: [String: Any] = ["state": "1", "data": [
            "uid": "uid-fake", "time": 1_700_000_000, "sign": "sign-fake",
            "qrcode": "https://115.com/scan/dg-uid-fake",
        ]]
        let token = CloudPanPure.parse115Token(httpStatus: 200, json: json)
        XCTAssertEqual(token?.uid, "uid-fake")
        XCTAssertEqual(token?.time, 1_700_000_000)
        XCTAssertEqual(token?.qrContent, "https://115.com/scan/dg-uid-fake")
        XCTAssertNil(CloudPanPure.parse115Token(httpStatus: 500, json: json))
        var badState = json
        badState["state"] = "0"
        XCTAssertNil(CloudPanPure.parse115Token(httpStatus: 200,
                                                json: badState))
    }

    // MARK: 夸克/UC v2/play 转码解析

    func testV2PlayPicksHighestResolution() {
        let json: [String: Any] = ["code": 0, "data": ["video_list": [
            ["resolution": "low", "url": "https://cdn.example/low.m3u8"],
            ["resolution": "4k", "url": "https://cdn.example/4k.m3u8"],
            ["resolution": "high", "url": "https://cdn.example/high.m3u8"],
            ["resolution": "super", "url": "https://cdn.example/super.m3u8"],
        ]]]
        let best = CloudPanPure.bestTranscodeOption(json: json)
        XCTAssertEqual(best?.resolution, "4k")
        XCTAssertEqual(best?.url, "https://cdn.example/4k.m3u8")
    }

    func testV2PlayNestedVideoInfoAndDataArray() {
        let nested: [String: Any] = ["data": ["play_list": [
            ["resolution": "720p",
             "video_info": ["url": "https://cdn.example/720.m3u8"]],
            ["resolution": "1080p",
             "video_info": ["play_url": "https://cdn.example/1080.m3u8"]],
        ]]]
        XCTAssertEqual(CloudPanPure.bestTranscodeOption(json: nested)?.url,
                       "https://cdn.example/1080.m3u8")

        let arrayForm: [String: Any] = ["data": [
            ["resolution": "normal", "download_url": "https://cdn.example/n.mp4"],
            ["resolution": "2k", "download_url": "https://cdn.example/2k.mp4"],
        ]]
        XCTAssertEqual(CloudPanPure.bestTranscodeOption(json: arrayForm)?.url,
                       "https://cdn.example/2k.mp4")
    }

    func testV2PlaySkipsInvalidURLsAndEmpty() {
        let json: [String: Any] = ["data": ["video_list": [
            ["resolution": "4k", "url": ""],
            ["resolution": "4k", "url": "not-a-url"],
            ["resolution": "low", "url": "https://cdn.example/low.m3u8"],
        ]]]
        XCTAssertEqual(CloudPanPure.bestTranscodeOption(json: json)?.url,
                       "https://cdn.example/low.m3u8")
        XCTAssertNil(CloudPanPure.bestTranscodeOption(json: ["code": 23018]))
        XCTAssertNil(CloudPanPure.bestTranscodeOption(json: nil))
    }

    func testResolutionRankOrdering() {
        let order = ["low", "normal", "high", "super", "2k", "4k"]
            .map { CloudPanPure.resolutionRank($0, height: nil) }
        XCTAssertEqual(order, order.sorted())
        XCTAssertEqual(Set(order).count, order.count)
        XCTAssertGreaterThan(
            CloudPanPure.resolutionRank("", height: 1080),
            CloudPanPure.resolutionRank("", height: 720))
    }

    // MARK: 失效判定

    func testQuarkAuthFailure() {
        XCTAssertTrue(CloudPanPure.isQuarkAuthFailure(
            httpStatus: 401, code: nil, status: nil))
        XCTAssertTrue(CloudPanPure.isQuarkAuthFailure(
            httpStatus: 200, code: 31001, status: nil))
        XCTAssertTrue(CloudPanPure.isQuarkAuthFailure(
            httpStatus: 200, code: nil, status: 401))
        XCTAssertFalse(CloudPanPure.isQuarkAuthFailure(
            httpStatus: 403, code: 23018, status: 403))
        XCTAssertFalse(CloudPanPure.isQuarkAuthFailure(
            httpStatus: 200, code: 0, status: nil))
    }

    func testUcAuthFailure() {
        XCTAssertTrue(CloudPanPure.isUcAuthFailure(
            httpStatus: 401, code: nil, status: nil, message: nil))
        XCTAssertTrue(CloudPanPure.isUcAuthFailure(
            httpStatus: 403, code: nil, status: nil, message: nil))
        XCTAssertTrue(CloudPanPure.isUcAuthFailure(
            httpStatus: 200, code: nil, status: 403, message: nil))
        for code in [31001, 40100, 41001] {
            XCTAssertTrue(CloudPanPure.isUcAuthFailure(
                httpStatus: 200, code: code, status: nil, message: nil))
        }
        for message in ["用户未登录", "登录失效，请重新登录", "invalid token"] {
            XCTAssertTrue(CloudPanPure.isUcAuthFailure(
                httpStatus: 200, code: 1, status: nil, message: message))
        }
        XCTAssertFalse(CloudPanPure.isUcAuthFailure(
            httpStatus: 200, code: 23018, status: nil, message: "文件过大"))
        XCTAssertFalse(CloudPanPure.isUcAuthFailure(
            httpStatus: 500, code: 1, status: 500, message: "服务繁忙"))
    }

    func testErrorTextCarriesStatusAndCode() {
        let text = CloudPanPure.errorText(
            "夸克获取直链失败", httpStatus: 400, code: 23018,
            status: 400, message: "fake message")
        XCTAssertTrue(text.contains("HTTP 400"))
        XCTAssertTrue(text.contains("code 23018"))
        XCTAssertTrue(text.contains("status 400"))
        XCTAssertTrue(text.contains("fake message"))
    }

    // MARK: 分页合并

    func testPaginationMergeDedupes() {
        let page1 = (1...50).map {
            CloudItem(id: "f\($0)", name: "file\($0).mkv", isFolder: false)
        }
        let page2 = [CloudItem(id: "f50", name: "dup.mkv", isFolder: false),
                     CloudItem(id: "f51", name: "file51.mkv", isFolder: false)]
        let merged = CloudPanPure.mergePage(existing: page1, newPage: page2)
        XCTAssertEqual(merged.count, 51)
        XCTAssertEqual(merged.last?.id, "f51")
        XCTAssertEqual(merged[49].name, "file50.mkv")
    }

    func testShouldFetchNextPage() {
        XCTAssertTrue(CloudPanPure.shouldFetchNextPage(
            lastPageCount: 50, fetchedPages: 1,
            collectedCount: 50, total: 120))
        XCTAssertFalse(CloudPanPure.shouldFetchNextPage(
            lastPageCount: 20, fetchedPages: 3,
            collectedCount: 120, total: 120))
        XCTAssertFalse(CloudPanPure.shouldFetchNextPage(
            lastPageCount: 50, fetchedPages: 20,
            collectedCount: 1000, total: 5000))
        XCTAssertFalse(CloudPanPure.shouldFetchNextPage(
            lastPageCount: 50, fetchedPages: 2,
            collectedCount: 100, total: 100))
        XCTAssertTrue(CloudPanPure.shouldFetchNextPage(
            lastPageCount: 50, fetchedPages: 2,
            collectedCount: 100, total: nil))
    }

    // MARK: UC Cookie 准备 / ticket / ownerId

    func testPreparedUcCookieDropsPuusWithoutPus() {
        XCTAssertEqual(
            CloudPanPure.preparedUcCookie("__puus=puus-fake; __kp=kp-fake"),
            "__kp=kp-fake")
        XCTAssertEqual(
            CloudPanPure.preparedUcCookie(
                "__pus=pus-fake; __puus=puus-fake"),
            "__pus=pus-fake; __puus=puus-fake")
        XCTAssertEqual(
            CloudPanPure.preparedUcCookie("__pus=; __puus=puus-fake"),
            "")
    }

    func testValidServiceTicket() {
        XCTAssertEqual(CloudPanPure.validServiceTicket("Abc123-._~+/=%"),
                       "Abc123-._~+/=%")
        XCTAssertNil(CloudPanPure.validServiceTicket("short"))
        XCTAssertNil(CloudPanPure.validServiceTicket("has space ticket"))
        XCTAssertNil(CloudPanPure.validServiceTicket("semi;colon-ticket"))
        XCTAssertNil(CloudPanPure.validServiceTicket(
            String(repeating: "a", count: 4097)))
        XCTAssertNil(CloudPanPure.validServiceTicket(nil))
    }

    func testOwnerIds() {
        XCTAssertEqual(
            CloudPanPure.quarkOwnerId(json: ["data": ["uid": "12345"]]),
            "quark:uid:12345")
        XCTAssertEqual(
            CloudPanPure.quarkOwnerId(
                json: ["data": ["uid": "0", "member_id": 6789]]),
            "quark:uid:6789")
        XCTAssertNil(CloudPanPure.quarkOwnerId(json: ["data": [:]]))
        XCTAssertEqual(
            CloudPanPure.ucOwnerId(json: ["data": ["uid": 4242]]),
            "uc:uid:4242")
        XCTAssertNil(CloudPanPure.ucOwnerId(json: ["data": ["uid": "0"]]))
    }
}
