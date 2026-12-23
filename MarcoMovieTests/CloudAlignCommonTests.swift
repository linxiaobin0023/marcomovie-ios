import Foundation
import XCTest
@testable import MarcoMovie

/// 线C 网盘共通层安卓对齐单测：纯决策/校验函数，合成数据不触网，
/// 不含任何真实凭据（均为明显假值）。
final class CloudAlignCommonTests: XCTestCase {

    // MARK: 1. 交换失败单独封顶（cachedTicket 不计入轮询 5 次）

    func testPollErrorsCapAtFive() {
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: false,
                                     pollErrors: 4, exchangeErrors: 0),
            .retryPoll(attempt: 4))
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: false,
                                     pollErrors: 5, exchangeErrors: 0),
            .giveUpPoll)
    }

    func testExchangeErrorsNotCappedByPollLimit() {
        // 交换失败第 5 次仍重试（旧实现此处判死逼重扫）。
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: true,
                                     pollErrors: 0, exchangeErrors: 5),
            .retryExchange(attempt: 5))
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: true,
                                     pollErrors: 0, exchangeErrors: 19),
            .retryExchange(attempt: 19))
        // 单独上限 20 次封顶，不无限挂死。
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: true,
                                     pollErrors: 0, exchangeErrors: 20),
            .giveUpExchange)
        XCTAssertEqual(QRPollErrorPolicy.maxExchangeErrors, 20)
    }

    func testErrorCountersDoNotPolluteEachOther() {
        // 交换阶段只看交换计数，轮询计数再高也不判死交换。
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: true,
                                     pollErrors: 99, exchangeErrors: 1),
            .retryExchange(attempt: 1))
        // 普通轮询只看轮询计数。
        XCTAssertEqual(
            QRPollErrorPolicy.decide(hasCachedTicket: false,
                                     pollErrors: 1, exchangeErrors: 99),
            .retryPoll(attempt: 1))
    }

    func testPollErrorPolicyContextAndGiveUp() {
        XCTAssertEqual(QRPollErrorPolicy.retryExchange(attempt: 1).errorContext,
                       .exchange)
        XCTAssertEqual(QRPollErrorPolicy.giveUpExchange.errorContext, .exchange)
        XCTAssertEqual(QRPollErrorPolicy.retryPoll(attempt: 1).errorContext, .poll)
        XCTAssertEqual(QRPollErrorPolicy.giveUpPoll.errorContext, .poll)
        XCTAssertTrue(QRPollErrorPolicy.giveUpPoll.isGiveUp)
        XCTAssertTrue(QRPollErrorPolicy.giveUpExchange.isGiveUp)
        XCTAssertFalse(QRPollErrorPolicy.retryPoll(attempt: 1).isGiveUp)
        XCTAssertFalse(QRPollErrorPolicy.retryExchange(attempt: 1).isGiveUp)
    }

    // MARK: 2. 本地 TTL 兜底（300 软提示 / 900 遮罩 / 交换豁免）

    func testLocalExpirySoftNoticeAndFallback() {
        XCTAssertEqual(QRLocalExpiryPolicy.decide(age: 299, hasCachedTicket: false),
                       .active)
        XCTAssertEqual(QRLocalExpiryPolicy.decide(age: 300, hasCachedTicket: false),
                       .active)
        // 旧 300s 判死点现在只软提示、继续轮询。
        XCTAssertEqual(QRLocalExpiryPolicy.decide(age: 301, hasCachedTicket: false),
                       .softNotice)
        XCTAssertEqual(QRLocalExpiryPolicy.decide(age: 900, hasCachedTicket: false),
                       .softNotice)
        XCTAssertEqual(QRLocalExpiryPolicy.decide(age: 901, hasCachedTicket: false),
                       .expiredFallback)
    }

    func testLocalExpiryNeverKillsExchange() {
        XCTAssertEqual(
            QRLocalExpiryPolicy.decide(age: 10_000, hasCachedTicket: true),
            .active)
    }

    // MARK: 6. 错误文案语境（生成/轮询/交换）

    func testChineseMessageContexts() {
        let generate = CloudHTTP.chineseMessage(
            for: URLError(.timedOut), context: .generate)
        XCTAssertTrue(generate.contains("二维码没生成出来"))
        // 默认语境保持生成（旧调用点兼容）。
        XCTAssertEqual(CloudHTTP.chineseMessage(for: URLError(.timedOut)), generate)

        let poll = CloudHTTP.chineseMessage(
            for: URLError(.timedOut), context: .poll)
        XCTAssertTrue(poll.contains("扫码状态暂时查不到"))
        XCTAssertFalse(poll.contains("没生成出来"))

        let exchange = CloudHTTP.chineseMessage(
            for: URLError(.timedOut), context: .exchange)
        XCTAssertTrue(exchange.contains("已扫码确认"))
        XCTAssertTrue(exchange.contains("登录凭据还没换到"))
        XCTAssertFalse(exchange.contains("没生成出来"))

        let pollOffline = CloudHTTP.chineseMessage(
            for: URLError(.notConnectedToInternet), context: .poll)
        XCTAssertFalse(pollOffline.contains("没生成出来"))
        let exchangeTLS = CloudHTTP.chineseMessage(
            for: URLError(.secureConnectionFailed), context: .exchange)
        XCTAssertTrue(exchangeTLS.contains("安全连接失败"))
        XCTAssertFalse(exchangeTLS.contains("没生成出来"))
        // CloudError 原文透传不受语境影响。
        XCTAssertEqual(
            CloudHTTP.chineseMessage(for: CloudError.message("交换失败提示"),
                                     context: .exchange),
            "交换失败提示")
    }

    // MARK: 3. 手动凭据校验

    private func assertInvalid(_ outcome: ManualCredentialValidator.Outcome,
                               contains fragment: String,
                               file: StaticString = #filePath,
                               line: UInt = #line) {
        switch outcome {
        case .valid(let secrets):
            XCTFail("应校验失败却通过，secrets 键=\(secrets.keys.sorted())",
                    file: file, line: line)
        case .invalid(let message):
            XCTAssertTrue(message.contains(fragment),
                          "文案应含「\(fragment)」，实际：\(message)",
                          file: file, line: line)
        }
    }

    func testManualBaiduValidation() {
        // 裸 BDUSS ≥12 通过；完整 Cookie 通过且原样保存。
        XCTAssertEqual(
            ManualCredentialValidator.validate(kind: .baidu, raw: "fakebduss123456"),
            .valid(secrets: ["cookie": "fakebduss123456"]))
        let cookie = "BDUSS=fakebduss123456; STOKEN=fake"
        XCTAssertEqual(
            ManualCredentialValidator.validate(kind: .baidu, raw: cookie),
            .valid(secrets: ["cookie": cookie]))
        // Cookie: 前缀清洗。
        XCTAssertEqual(
            ManualCredentialValidator.validate(kind: .baidu, raw: "Cookie: \(cookie)"),
            .valid(secrets: ["cookie": cookie]))
        assertInvalid(ManualCredentialValidator.validate(kind: .baidu, raw: "short"),
                      contains: "太短")
        assertInvalid(
            ManualCredentialValidator.validate(kind: .baidu, raw: "BAIDUID=abc; STOKEN=x"),
            contains: "没有 BDUSS")
        assertInvalid(
            ManualCredentialValidator.validate(kind: .baidu, raw: "BDUSS=; STOKEN=x"),
            contains: "BDUSS")
    }

    func testManualAliyunValidationAndExtraction() {
        let token = "fake-refresh-token-0123456789"
        XCTAssertEqual(
            ManualCredentialValidator.validate(kind: .aliyun, raw: token),
            .valid(secrets: ["refreshToken": token]))
        // JSON 包装抽取（含嵌套）。
        XCTAssertEqual(
            ManualCredentialValidator.validate(
                kind: .aliyun,
                raw: "{\"refresh_token\":\"\(token)\"}"),
            .valid(secrets: ["refreshToken": token]))
        XCTAssertEqual(
            ManualCredentialValidator.validate(
                kind: .aliyun,
                raw: "{\"data\":{\"refreshToken\":\"\(token)\"}}"),
            .valid(secrets: ["refreshToken": token]))
        // ali_token= 包装抽取（分号后杂项不带入）。
        XCTAssertEqual(
            ManualCredentialValidator.validate(
                kind: .aliyun, raw: "ali_token=\(token); other=1"),
            .valid(secrets: ["refreshToken": token]))
        assertInvalid(ManualCredentialValidator.validate(kind: .aliyun, raw: "short"),
                      contains: "太短")
        assertInvalid(
            ManualCredentialValidator.validate(kind: .aliyun, raw: "{\"foo\":\"bar\"}"),
            contains: "没找到 refresh_token")
        assertInvalid(
            ManualCredentialValidator.validate(kind: .aliyun, raw: "a=1; b=2"),
            contains: "没找到 refresh_token")
    }

    func testManualQuarkUCValidation() {
        for kind in [CloudProviderKind.quark, .uc] {
            let pus = "__pus=fake-pus-value; __kp=fake"
            XCTAssertEqual(
                ManualCredentialValidator.validate(kind: kind, raw: pus),
                .valid(secrets: ["cookie": pus]))
            let puus = "__puus=fake-puus-value"
            XCTAssertEqual(
                ManualCredentialValidator.validate(kind: kind, raw: puus),
                .valid(secrets: ["cookie": puus]))
            // 匿名/未登录 Cookie（无 __pus/__puus）拒绝。
            assertInvalid(
                ManualCredentialValidator.validate(
                    kind: kind, raw: "__kp=fake; __uid=123"),
                contains: "__pus")
            assertInvalid(
                ManualCredentialValidator.validate(kind: kind, raw: "__pus="),
                contains: "__pus")
            assertInvalid(
                ManualCredentialValidator.validate(kind: kind, raw: "__pus=null"),
                contains: "__pus")
        }
    }

    func testManual115Validation() {
        let full = "UID=fake-uid; CID=fake-cid; SEID=fake-seid"
        XCTAssertEqual(
            ManualCredentialValidator.validate(kind: .pan115, raw: full),
            .valid(secrets: ["cookie": full]))
        // 缺 SEID 文案点名缺项。
        assertInvalid(
            ManualCredentialValidator.validate(
                kind: .pan115, raw: "UID=fake-uid; CID=fake-cid"),
            contains: "SEID")
        assertInvalid(
            ManualCredentialValidator.validate(kind: .pan115, raw: "UID=fake-uid"),
            contains: "CID")
        assertInvalid(
            ManualCredentialValidator.validate(
                kind: .pan115, raw: "UID=; CID=fake-cid; SEID=fake-seid"),
            contains: "UID")
    }

    func testManualCredentialRejectsURLHTMLAndPoison() {
        for kind in [CloudProviderKind.baidu, .aliyun, .quark, .uc, .pan115] {
            assertInvalid(
                ManualCredentialValidator.validate(
                    kind: kind, raw: "https://example.com/login"),
                contains: "链接")
            assertInvalid(
                ManualCredentialValidator.validate(
                    kind: kind, raw: "<html><body>login</body></html>"),
                contains: "网页")
            assertInvalid(
                ManualCredentialValidator.validate(kind: kind, raw: "null"),
                contains: "未登录")
            assertInvalid(
                ManualCredentialValidator.validate(kind: kind, raw: "未登录"),
                contains: "未登录")
            assertInvalid(
                ManualCredentialValidator.validate(kind: kind, raw: "   "),
                contains: "空的")
        }
        // 媒体服务器不走手动凭据。
        assertInvalid(
            ManualCredentialValidator.validate(kind: .emby, raw: "whatever123456"),
            contains: "账号密码")
    }

    func testManualInvalidMessageDoesNotEchoCredential() {
        // 失败文案不回显粘贴内容（凭据不进文案/日志）。
        let secretish = "UID=should-not-appear-123"
        if case .invalid(let message) = ManualCredentialValidator.validate(
            kind: .pan115, raw: secretish) {
            XCTAssertFalse(message.contains("should-not-appear"))
        } else {
            XCTFail("应校验失败")
        }
    }

    // MARK: 4. 同类多账号 upsert（五家更新首个，媒体服务器 append）

    func testUpsertPanUpdatesFirstSameKind() {
        XCTAssertEqual(
            CloudAccountUpsertPolicy.targetIndex(
                existingKinds: [.emby, .quark, .baidu], newKind: .quark),
            1)
        // 已有重复时只更新首个，不动其余。
        XCTAssertEqual(
            CloudAccountUpsertPolicy.targetIndex(
                existingKinds: [.quark, .quark], newKind: .quark),
            0)
        for kind in [CloudProviderKind.aliyun, .baidu, .quark, .uc, .pan115] {
            XCTAssertEqual(
                CloudAccountUpsertPolicy.targetIndex(
                    existingKinds: [kind], newKind: kind),
                0, "\(kind) 应更新首个同类")
        }
    }

    func testUpsertMediaServerAlwaysAppends() {
        for kind in [CloudProviderKind.emby, .jellyfin, .alist] {
            XCTAssertNil(
                CloudAccountUpsertPolicy.targetIndex(
                    existingKinds: [kind, kind], newKind: kind),
                "\(kind) 多服务器应 append")
        }
        // 网盘无同类时 append。
        XCTAssertNil(
            CloudAccountUpsertPolicy.targetIndex(
                existingKinds: [.emby, .baidu], newKind: .quark))
        XCTAssertNil(
            CloudAccountUpsertPolicy.targetIndex(
                existingKinds: [], newKind: .quark))
    }

    // MARK: 5. 跨源重定向剥离 + Content-Range 校验

    func testRedirectSameOriginKeepsSensitiveHeaders() {
        let from = URL(string: "https://pan.example.com/file")!
        let to = URL(string: "https://pan.example.com/cdn/file")!
        XCTAssertFalse(CloudRedirectPolicy.isCrossOrigin(from: from, to: to))
        // 默认端口与大小写归一：显式 443 与隐式同源。
        XCTAssertFalse(CloudRedirectPolicy.isCrossOrigin(
            from: URL(string: "https://PAN.example.com:443/a")!,
            to: URL(string: "https://pan.example.com/b")!))
        let headers = ["Cookie": "a=b", "Authorization": "Bearer fake",
                       "User-Agent": "UA", "Range": "bytes=0-1"]
        XCTAssertEqual(
            CloudRedirectPolicy.sanitizedHeaders(headers, from: from, to: to),
            headers)
    }

    func testRedirectCrossOriginStripsSensitiveHeaders() {
        let from = URL(string: "https://pan.example.com/file")!
        // 子域、异域、https→http 降级、异端口均为跨源。
        for target in ["https://cdn.example.com/file",
                       "https://other.example.net/file",
                       "http://pan.example.com/file",
                       "https://pan.example.com:8443/file"] {
            let to = URL(string: target)!
            XCTAssertTrue(CloudRedirectPolicy.isCrossOrigin(from: from, to: to),
                          target)
            let sanitized = CloudRedirectPolicy.sanitizedHeaders(
                ["Cookie": "a=b", "authorization": "Bearer fake",
                 "User-Agent": "UA", "Referer": "https://pan.example.com/",
                 "Range": "bytes=0-1"],
                from: from, to: to)
            XCTAssertNil(sanitized["Cookie"], target)
            XCTAssertNil(sanitized["authorization"], target)
            XCTAssertEqual(sanitized["User-Agent"], "UA", target)
            XCTAssertEqual(sanitized["Range"], "bytes=0-1", target)
        }
    }

    func testRedirectSanitizedRequest() {
        var request = URLRequest(
            url: URL(string: "https://cdn.example.com/file")!)
        request.setValue("a=b", forHTTPHeaderField: "Cookie")
        request.setValue("Bearer fake", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        let sanitized = CloudRedirectPolicy.sanitizedRedirectRequest(
            request, from: URL(string: "https://pan.example.com/file")!)
        XCTAssertNil(sanitized.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(sanitized.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(sanitized.value(forHTTPHeaderField: "Range"), "bytes=0-1")
        // 同源不剥离。
        let sameOrigin = CloudRedirectPolicy.sanitizedRedirectRequest(
            request, from: URL(string: "https://cdn.example.com/start")!)
        XCTAssertEqual(sameOrigin.value(forHTTPHeaderField: "Cookie"), "a=b")
    }

    func testContentRangeParse() {
        XCTAssertEqual(
            CloudContentRange.parse("bytes 0-99/1000"),
            CloudContentRange.Parsed(start: 0, end: 99, total: 1000))
        XCTAssertEqual(
            CloudContentRange.parse("bytes 100-199/*"),
            CloudContentRange.Parsed(start: 100, end: 199, total: nil))
        XCTAssertNil(CloudContentRange.parse(nil))
        XCTAssertNil(CloudContentRange.parse(""))
        XCTAssertNil(CloudContentRange.parse("bytes */1000"))
        XCTAssertNil(CloudContentRange.parse("0-99/1000"))
        XCTAssertNil(CloudContentRange.parse("bytes 99-0/1000"))
        XCTAssertNil(CloudContentRange.parse("bytes 0-1000/1000"))
    }

    func testContentRangeMatches() {
        let range = ByteRangeSpec(start: 100, end: 199)
        XCTAssertTrue(CloudContentRange.matches(
            header: "bytes 100-199/1000", range: range, totalSize: 1000))
        // 头缺失放行（兼容省略头的 CDN，206+精确长度仍作数）。
        XCTAssertTrue(CloudContentRange.matches(header: nil, range: range))
        XCTAssertTrue(CloudContentRange.matches(header: "", range: range))
        // 起点错位（忽略 Range 回 0 起）拒绝。
        XCTAssertFalse(CloudContentRange.matches(
            header: "bytes 0-99/1000", range: range, totalSize: 1000))
        // 终点不符拒绝。
        XCTAssertFalse(CloudContentRange.matches(
            header: "bytes 100-150/1000", range: range, totalSize: 1000))
        // 总长不符拒绝；总长未知（*）放行。
        XCTAssertFalse(CloudContentRange.matches(
            header: "bytes 100-199/2000", range: range, totalSize: 1000))
        XCTAssertTrue(CloudContentRange.matches(
            header: "bytes 100-199/*", range: range, totalSize: 1000))
        // 畸形头拒绝。
        XCTAssertFalse(CloudContentRange.matches(
            header: "garbage", range: range))
    }
}
