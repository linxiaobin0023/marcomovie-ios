import XCTest
@testable import MarcoMovie

/// 备份凭据安全（P0）与订阅跳过提示（P1）回归测试，全部合成数据。
final class BackupSecurityTests: XCTestCase {

    private func makePayload() -> BackupPayload {
        var settings = AppSettings()
        settings.webdavURL = "https://dav.example.com/dav/"
        settings.webdavUsername = "user"
        settings.webdavPassword = "webdav-secret"
        settings.tmdbAPIKey = "tmdb-secret"
        settings.aiAPIKey = "ai-secret"
        settings.assrtToken = "assrt-secret"
        let source = SourceConfig(
            name: "源", kind: .httpCms,
            api: "https://example.com/api?token=api-token&ac=list",
            ext: #"{"url":"https://example.com","token":"ext-token","cookie":"sid=1","nested":{"apiKey":"k"}}"#,
            jar: "https://example.com/spider.jar?sign=jar-sign",
            headers: ["Authorization": "Bearer header-token",
                      "Cookie": "sid=abc",
                      "X-Api-Key": "key-1",
                      "Referer": "https://example.com"])
        let subscription = SubscriptionRecord(
            url: "https://example.com/config.json?token=sub-token",
            name: "订阅",
            spiderJar: "https://example.com/spider.jar?token=jar-token",
            parses: [ParseConfig(name: "解析", type: 1,
                                 url: "https://parse.example.com/?token=parse-token",
                                 headers: ["Authorization": "Bearer p", "Referer": "r"])])
        return BackupPayload(sources: [source], subscriptions: [subscription],
                             favorites: [], history: [], settings: settings)
    }

    func testExportSanitizesSecretsAndCredentialKeys() throws {
        let data = try BackupManager.encode(makePayload())
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["webdav-secret", "tmdb-secret", "ai-secret", "assrt-secret",
                       "api-token", "ext-token", "jar-sign", "header-token",
                       "sid=abc", "key-1", "sub-token", "jar-token", "parse-token"] {
            XCTAssertFalse(text.contains(secret), "导出不应包含 \(secret)")
        }
        // 普通参数与地址保留，备份仍可恢复。
        XCTAssertTrue(text.contains("ac=list"))
        XCTAssertTrue(text.contains("example.com"))
        XCTAssertTrue(text.contains("Referer"))
        let decoded = try BackupManager.decode(data)
        XCTAssertEqual(decoded.settings.webdavPassword, "")
        XCTAssertEqual(decoded.settings.aiAPIKey, "")
        XCTAssertNil(decoded.sources[0].headers["Authorization"])
        XCTAssertNil(decoded.sources[0].headers["Cookie"])
    }

    func testWebDAVRequiresHTTPSExceptConfirmedLAN() throws {
        XCTAssertEqual(BackupManager.webDAVSecurity(urlString: "https://dav.example.com/"),
                       .secure)
        XCTAssertEqual(BackupManager.webDAVSecurity(urlString: "http://dav.example.com/"),
                       .insecurePublic(host: "dav.example.com"))
        XCTAssertEqual(BackupManager.webDAVSecurity(urlString: "http://192.168.1.10:5005/dav/"),
                       .insecureLAN(host: "192.168.1.10"))
        XCTAssertThrowsError(try BackupManager.validatedWebDAVFileURL(
            urlString: "http://dav.example.com/", allowInsecureLAN: true))
        XCTAssertThrowsError(try BackupManager.validatedWebDAVFileURL(
            urlString: "http://192.168.1.10/dav", allowInsecureLAN: false))
        let lan = try BackupManager.validatedWebDAVFileURL(
            urlString: "http://192.168.1.10/dav", allowInsecureLAN: true)
        XCTAssertEqual(lan.absoluteString,
                       "http://192.168.1.10/dav/marcomovie-backup.json")
        // 地址内嵌 userinfo 不带出。
        let https = try BackupManager.validatedWebDAVFileURL(
            urlString: "https://user:pass@dav.example.com/dav/", allowInsecureLAN: false)
        XCTAssertFalse(https.absoluteString.contains("pass"))
    }

    func testRestoreNeverImportsPlaintextSecrets() {
        var local = AppSettings()
        local.webdavURL = "https://dav.example.com/dav/"
        local.webdavPassword = "local-pass"
        local.aiBaseURL = "https://api.example.com/v1"
        local.aiAPIKey = "local-key"
        local.tmdbAPIKey = "local-tmdb"

        var incoming = AppSettings()
        incoming.webdavURL = "https://dav.example.com/dav/"
        incoming.webdavPassword = "attacker-pass"
        incoming.aiBaseURL = "https://api.example.com/v1"
        incoming.aiAPIKey = "attacker-key"
        incoming.tmdbAPIKey = "attacker-tmdb"

        let (merged, cleared) = BackupManager.mergedSettings(incoming: incoming, local: local)
        XCTAssertEqual(merged.webdavPassword, "local-pass")
        XCTAssertEqual(merged.aiAPIKey, "local-key")
        XCTAssertEqual(merged.tmdbAPIKey, "local-tmdb")
        XCTAssertTrue(cleared.isEmpty)
    }

    func testRestoreHostChangeClearsLocalCredentials() {
        var local = AppSettings()
        local.webdavURL = "https://dav.example.com/dav/"
        local.webdavUsername = "user"
        local.webdavPassword = "local-pass"
        local.aiBaseURL = "https://api.example.com/v1"
        local.aiAPIKey = "local-key"

        var incoming = AppSettings()
        incoming.webdavURL = "https://evil.example.net/dav/"
        incoming.aiBaseURL = "http://api.example.com/v1" // 同 host 降级 http 也清

        let (merged, cleared) = BackupManager.mergedSettings(incoming: incoming, local: local)
        XCTAssertEqual(merged.webdavPassword, "")
        XCTAssertEqual(merged.webdavUsername, "")
        XCTAssertEqual(merged.aiAPIKey, "")
        XCTAssertEqual(cleared.count, 2)
    }

    func testLogRedaction() {
        let log = """
        GET https://user:pass@example.com/api?token=abc123&ac=list
        Authorization: Bearer xyz789
        Cookie: sid=secret-cookie
        {"apiKey":"k-123","password":"p-123"} sk-abcdefgh1234
        """
        let redacted = SensitiveDataRedactor.redactLogText(log)
        for secret in ["pass@", "abc123", "xyz789", "secret-cookie",
                       "k-123", "p-123", "sk-abcdefgh1234"] {
            XCTAssertFalse(redacted.contains(secret), "日志脱敏不应包含 \(secret)")
        }
        // A13 后日志完整 URL host 化：路径与普通参数也不入日志。
        XCTAssertTrue(redacted.contains("https://example.com/…"))
        XCTAssertFalse(redacted.contains("ac=list"))
    }

    func testSubscriptionNoticeForLivesAndSkipped() throws {
        // 重复行须复合身份（key+name+api+ext）完全相同才折叠；
        // 同 key 不同 name 是变体（花卷/花卷4K）须保留，见 AdversarialFixTests。
        let json = """
        {
          "sites": [
            { "key": "a", "name": "A", "type": 1, "api": "https://example.com/api" },
            { "key": "a", "name": "A", "type": 1, "api": "https://example.com/api" },
            "not-an-object"
          ],
          "lives": [{ "name": "直播1" }, { "name": "直播2" }],
          "parses": [
            { "name": "ok", "type": 1, "url": "https://parse.example.com/" },
            { "name": "聚合", "type": 2, "url": "https://parse.example.com/" },
            { "name": "坏地址", "type": 1, "url": "not a url" }
          ]
        }
        """
        let parsed = try SubscriptionParser.parse(
            text: json, baseURL: URL(string: "https://example.com/config.json"),
            subscriptionId: UUID())
        XCTAssertEqual(parsed.sites.count, 1)
        XCTAssertEqual(parsed.livesCount, 2)
        XCTAssertEqual(parsed.skippedSiteCount, 2)
        XCTAssertEqual(parsed.skippedParseCount, 2)
        XCTAssertTrue(parsed.noticeSuffix.contains("跳过无法识别的直播 2 组"))
        XCTAssertTrue(parsed.noticeSuffix.contains("跳过无法识别或重复的站点 2 个"))
        XCTAssertTrue(parsed.noticeSuffix.contains("跳过不支持的解析器 2 个"))
    }
}
