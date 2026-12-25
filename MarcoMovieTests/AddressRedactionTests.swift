import XCTest
@testable import MarcoMovie

/// 批次2线A（A13）：地址与日志脱敏回归，全部合成数据。
final class AddressRedactionTests: XCTestCase {

    // MARK: - displayHost 只显 host

    func testDisplayHostStripsPathQueryAndUserinfo() {
        XCTAssertEqual(
            SensitiveDataRedactor.displayHost(
                for: "https://user:pass@sub.example.com:8443/path/list.json?k=private1&ac=list#frag"),
            "sub.example.com:8443")
        XCTAssertEqual(
            SensitiveDataRedactor.displayHost(for: "http://example.com/api?ticket=t-1"),
            "example.com")
    }

    func testDisplayHostNonRemoteFallsBackWithoutEcho() {
        XCTAssertEqual(SensitiveDataRedactor.displayHost(for: nil), "（无远程地址）")
        XCTAssertEqual(SensitiveDataRedactor.displayHost(for: ""), "（无远程地址）")
        XCTAssertEqual(SensitiveDataRedactor.displayHost(for: "csp_ClassName"),
                       "（无远程地址）")
        XCTAssertEqual(SensitiveDataRedactor.displayHost(for: "/local/path/spider.py"),
                       "（无远程地址）")
    }

    // MARK: - 短参数名

    func testShortParamKeysAreSensitive() {
        for key in ["k", "K", "ticket", "Ticket", "__puus", "puus",
                    "SEID", "cid", "uid", "pwd", "code", "auth_key"] {
            XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey(key), key)
        }
        // 普通键不误伤。
        for key in ["ac", "t", "pg", "wd", "siteKey", "monkey", "keyword"] {
            XCTAssertFalse(SensitiveDataRedactor.isSensitiveKey(key), key)
        }
    }

    func testScrubURLDropsShortParamsKeepsNormal() {
        let scrubbed = SensitiveDataRedactor.scrubURLString(
            "https://example.com/list.json?k=private1&ticket=t-2&__puus=p-3&ac=list&pg=1")
        XCTAssertFalse(scrubbed.contains("private1"))
        XCTAssertFalse(scrubbed.contains("t-2"))
        XCTAssertFalse(scrubbed.contains("p-3"))
        XCTAssertTrue(scrubbed.contains("ac=list"))
        XCTAssertTrue(scrubbed.contains("pg=1"))
    }

    // MARK: - 日志文本：HTTP 全 URL host 化 + 短参数遮蔽

    func testLogTextHostifiesFullURLs() {
        let log = "GET http://cdn.example.com:8080/vod/index.m3u8?k=private1&token=t-9 -> 200"
            + " 跳转 https://user:pass@next.example.net/a/b?ticket=t-8。结束"
        let redacted = SensitiveDataRedactor.redactLogText(log)
        XCTAssertTrue(redacted.contains("http://cdn.example.com:8080/…"))
        XCTAssertTrue(redacted.contains("https://next.example.net/…"))
        for secret in ["private1", "t-9", "t-8", "pass@", "index.m3u8", "/a/b"] {
            XCTAssertFalse(redacted.contains(secret), "不应包含 \(secret)")
        }
    }

    func testLogTextMasksShortParamsOutsideURLs() {
        let log = "jar 下载失败 k=private1 ticket=t-2 __puus=p-3 SEID=s-4"
            + " cid=c-5 uid=u-6 pwd=pw-7 code=cd-8 auth_key=ak-9 ac=list"
        let redacted = SensitiveDataRedactor.redactLogText(log)
        for secret in ["private1", "t-2", "p-3", "s-4", "c-5", "u-6",
                       "pw-7", "cd-8", "ak-9"] {
            XCTAssertFalse(redacted.contains(secret), "不应包含 \(secret)")
        }
        XCTAssertTrue(redacted.contains("ac=list"))
    }

    func testLogTextPlainLineUnchanged() {
        XCTAssertEqual(SensitiveDataRedactor.redactLogText("首页加载完成 条目=20"),
                       "首页加载完成 条目=20")
    }

    // MARK: - AppLogger 写入前脱敏

    func testAppLoggerRedactsAtWriteTime() {
        let marker = "redact-probe-\(UUID().uuidString.prefix(8))"
        AppLogger.shared.log("TEST",
            "\(marker) GET https://example.com/api?k=private1&ticket=t-2 失败\n伪造行 k=private2")
        AppLogger.shared.flushSync()
        let text = AppLogger.shared.allText()
        XCTAssertTrue(text.contains(marker))
        XCTAssertFalse(text.contains("private1"))
        XCTAssertFalse(text.contains("private2"))
        XCTAssertFalse(text.contains("t-2"))
        XCTAssertFalse(text.contains("example.com/api"))
    }
}
