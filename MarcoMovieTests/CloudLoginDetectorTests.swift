import XCTest
@testable import MarcoMovie

final class CloudLoginDetectorTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CloudLoginDetector.resetSessionForTests()
    }

    private func defaults() -> UserDefaults {
        let suite = "cloud-login-tests-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    // MARK: msg 分类

    func testClassifyLoginRequired() {
        XCTAssertEqual(CloudLoginDetector.classify(message: "请先登录夸克网盘"), .loginRequired)
        // 王二小花卷真实 msg（2026-12-22 模拟器实测）
        XCTAssertEqual(CloudLoginDetector.classify(message: "[quark](auth) 还没有配置夸克 Cookie，请先去配置中心登录夸克"), .loginRequired)
        XCTAssertEqual(CloudLoginDetector.classify(message: "未获取到cookie，请扫码登录"), .loginRequired)
        XCTAssertEqual(CloudLoginDetector.classify(message: "请填写Cookie"), .loginRequired)
        XCTAssertEqual(CloudLoginDetector.classify(message: "no cookie"), .loginRequired)
    }

    func testClassifyExpiredBeatsLoginRequired() {
        XCTAssertEqual(CloudLoginDetector.classify(message: "夸克cookie已过期，请重新登录"),
                       .credentialExpired)
        XCTAssertEqual(CloudLoginDetector.classify(message: "百度登录失效"), .credentialExpired)
        XCTAssertEqual(CloudLoginDetector.classify(message: "BDUSS失效"), .credentialExpired)
    }

    func testClassifyNotLoginIssue() {
        XCTAssertEqual(CloudLoginDetector.classify(message: "非会员限速"), .notLoginIssue)
        XCTAssertEqual(CloudLoginDetector.classify(message: "分享已失效"), .notLoginIssue)
        XCTAssertEqual(CloudLoginDetector.classify(message: "操作频繁，请稍后再试"), .notLoginIssue)
        XCTAssertEqual(CloudLoginDetector.classify(message: "提取码错误"), .notLoginIssue)
    }

    func testClassifyUnknown() {
        XCTAssertEqual(CloudLoginDetector.classify(message: "解析失败"), .unknown)
        XCTAssertEqual(CloudLoginDetector.classify(message: ""), .unknown)
        XCTAssertEqual(CloudLoginDetector.classify(message: nil), .unknown)
    }

    // MARK: provider 推断

    func testInferFromMessage() {
        XCTAssertEqual(CloudLoginDetector.inferProvider(fromText: "请先登录夸克"), .quark)
        XCTAssertEqual(CloudLoginDetector.inferProvider(fromText: "UC网盘未登录"), .uc)
        XCTAssertEqual(CloudLoginDetector.inferProvider(fromText: "百度网盘cookie失效"), .baidu)
        XCTAssertEqual(CloudLoginDetector.inferProvider(fromText: "115网盘请扫码"), .pan115)
        XCTAssertEqual(CloudLoginDetector.inferProvider(fromText: "阿里云盘refresh_token失效"), .aliyun)
        XCTAssertNil(CloudLoginDetector.inferProvider(fromText: "请先登录"))
    }

    func testInferFromURLHint() {
        XCTAssertEqual(CloudLoginDetector.inferFromURLHint("https://pan.quark.cn/s/abc"), .quark)
        XCTAssertEqual(CloudLoginDetector.inferFromURLHint("https://drive.uc.cn/s/abc"), .uc)
        XCTAssertEqual(CloudLoginDetector.inferFromURLHint("https://pan.baidu.com/s/1abc"), .baidu)
        XCTAssertEqual(CloudLoginDetector.inferFromURLHint("https://www.115.com/s/abc"), .pan115)
        XCTAssertEqual(CloudLoginDetector.inferFromURLHint("https://www.alipan.com/s/abc"), .aliyun)
        XCTAssertNil(CloudLoginDetector.inferFromURLHint("https://cdn.example.com/a.mp4"))
    }

    func testInferFromLineNameAndProxy() {
        XCTAssertEqual(CloudLoginDetector.inferFromLineName("夸克4K"), .quark)
        XCTAssertEqual(CloudLoginDetector.inferFromLineName("UC"), .uc)
        XCTAssertEqual(CloudLoginDetector.inferFromLineName("百度"), .baidu)
        XCTAssertEqual(CloudLoginDetector.inferFromProxyURL(
            "http://127.0.0.1:9978/proxy?do=quark&id=abc"), .quark)
        XCTAssertEqual(CloudLoginDetector.inferFromProxyURL(
            "http://127.0.0.1:9978/proxy?do=uc&id=abc"), .uc)
        XCTAssertNil(CloudLoginDetector.inferFromProxyURL(
            "http://127.0.0.1:9978/proxy?do=push&id=abc"))
    }

    func testInferPriorityMessageBeatsLineName() {
        let provider = CloudLoginDetector.inferProvider(
            message: "UC网盘未登录", urlHint: "https://pan.quark.cn/s/x",
            lineName: "夸克", flag: nil, proxyURL: nil)
        XCTAssertEqual(provider, .uc)
    }

    // MARK: 三重门

    func testPromptWhenNoAccountAndLoginMessage() {
        let error = EngineError.cloudLoginRequired(provider: .quark, message: "请先登录夸克")
        let prompt = CloudLoginDetector.prompt(
            error: error, lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults())
        XCTAssertEqual(prompt?.provider, .quark)
        XCTAssertEqual(prompt?.isExpired, false)
    }

    func testPromptWhenNoAccountGenericFailureOnPanLine() {
        // 无账号 + 线路名可推断 + 播放失败（空 url）→ 弹窗。
        let episode = PlayEpisode(id: "1", title: "第1集",
                                  urlHint: "https://drive.uc.cn/s/abc", flag: "UC")
        let prompt = CloudLoginDetector.prompt(
            error: EngineError.emptyResult("CSP play 没有返回有效的 HTTP(S) 地址"),
            lineName: "UC", episode: episode,
            sourceId: "s1", accounts: [], defaults: defaults())
        XCTAssertEqual(prompt?.provider, .uc)
    }

    func testNoPromptWhenAccountExistsAndGenericFailure() {
        let accounts = [CloudAccount(kind: .quark, name: "夸克",
                                     secrets: ["cookie": "__pus=x"])]
        let prompt = CloudLoginDetector.prompt(
            error: EngineError.emptyResult("空"),
            lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: accounts, defaults: defaults())
        XCTAssertNil(prompt)
    }

    func testPromptExpiredWhenAccountExists() {
        let accounts = [CloudAccount(kind: .baidu, name: "百度",
                                     secrets: ["cookie": "BDUSS=x"])]
        let error = EngineError.cloudLoginRequired(provider: .baidu, message: "百度登录失效")
        let prompt = CloudLoginDetector.prompt(
            error: error, lineName: "百度", episode: nil,
            sourceId: "s1", accounts: accounts, defaults: defaults())
        XCTAssertEqual(prompt?.provider, .baidu)
        XCTAssertEqual(prompt?.isExpired, true)
    }

    func testNoPromptForMemberOrShareExpired() {
        let prompt = CloudLoginDetector.prompt(
            error: EngineError.emptyResult("夸克分享已失效"),
            lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults())
        XCTAssertNil(prompt)
    }

    func testNoPromptWhenProviderUnknown() {
        let prompt = CloudLoginDetector.prompt(
            error: EngineError.cloudLoginRequired(provider: nil, message: "请先登录"),
            lineName: "线路一", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults())
        XCTAssertNil(prompt)
    }

    func testCooldownAndSessionShown() {
        let defaults = defaults()
        let error = EngineError.cloudLoginRequired(provider: .quark, message: "请先登录夸克")
        let first = CloudLoginDetector.prompt(
            error: error, lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults)
        XCTAssertNotNil(first)
        CloudLoginDetector.recordDeclined(first!, defaults: defaults)
        // 同源冷却内不再弹；换源同会话也不弹（同 provider 只弹一次）。
        XCTAssertNil(CloudLoginDetector.prompt(
            error: error, lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults))
        XCTAssertNil(CloudLoginDetector.prompt(
            error: error, lineName: "夸克", episode: nil,
            sourceId: "s2", accounts: [], defaults: defaults))
        // 成功清冷却+会话标记后可再弹。
        CloudLoginDetector.recordSuccess(provider: .quark, defaults: defaults)
        XCTAssertNotNil(CloudLoginDetector.prompt(
            error: error, lineName: "夸克", episode: nil,
            sourceId: "s1", accounts: [], defaults: defaults))
    }

    func testCooldownExpiresAfterSevenDays() {
        let defaults = defaults()
        let prompt = CloudLoginDetector.Prompt(
            provider: .uc, message: "", sourceId: "s1", isExpired: false)
        let declinedAt = Date(timeIntervalSince1970: 1_000_000)
        CloudLoginDetector.recordDeclined(prompt, now: declinedAt, defaults: defaults)
        CloudLoginDetector.resetSessionForTests()
        let error = EngineError.cloudLoginRequired(provider: .uc, message: "UC网盘未登录")
        XCTAssertNil(CloudLoginDetector.prompt(
            error: error, lineName: "UC", episode: nil, sourceId: "s1",
            accounts: [], now: declinedAt.addingTimeInterval(6 * 24 * 3600),
            defaults: defaults))
        XCTAssertNotNil(CloudLoginDetector.prompt(
            error: error, lineName: "UC", episode: nil, sourceId: "s1",
            accounts: [], now: declinedAt.addingTimeInterval(8 * 24 * 3600),
            defaults: defaults))
    }

    // MARK: 引擎错误卡按钮

    func testEngineErrorProvider() {
        XCTAssertEqual(CloudLoginDetector.engineErrorProvider(
            lineName: "线路一", episode: nil,
            proxyURL: "http://127.0.0.1:9978/proxy?do=quark&id=x",
            accounts: []), .quark)
        let accounts = [CloudAccount(kind: .quark, name: "夸克",
                                     secrets: ["cookie": "__pus=x"])]
        XCTAssertNil(CloudLoginDetector.engineErrorProvider(
            lineName: "夸克", episode: nil, proxyURL: nil, accounts: accounts))
    }

    // MARK: msg 透传（CSP / JS 解析）

    func testCspParsePlayMsgBecomesCloudLoginRequired() {
        let episode = PlayEpisode(id: "1", title: "第1集", urlHint: "id1", flag: "夸克")
        XCTAssertThrowsError(try CspResultParser.parsePlay(
            json: #"{"parse":0,"url":"","msg":"请先登录夸克网盘"}"#,
            episode: episode)) { error in
            guard case EngineError.cloudLoginRequired(let provider, let message) = error else {
                return XCTFail("应抛 cloudLoginRequired，实际 \(error)")
            }
            XCTAssertEqual(provider, .quark)
            XCTAssertEqual(message, "请先登录夸克网盘")
        }
    }

    func testCspParsePlayNonLoginMsgPreserved() {
        let episode = PlayEpisode(id: "1", title: "第1集", urlHint: "id1", flag: "夸克")
        XCTAssertThrowsError(try CspResultParser.parsePlay(
            json: #"{"parse":0,"url":"","msg":"分享已失效"}"#,
            episode: episode)) { error in
            XCTAssertEqual(error.localizedDescription, "结果为空：分享已失效")
        }
    }

    func testJsParsePlayMsgBecomesCloudLoginRequired() {
        let config = SourceConfig(name: "测试", kind: .quickJS, api: "https://example.com/a.js")
        let episode = PlayEpisode(id: "1", title: "第1集",
                                  urlHint: "https://drive.uc.cn/s/abc", flag: "UC")
        XCTAssertThrowsError(try JSEngine.parsePlayResult(
            json: #"{"parse":0,"url":"","msg":"未获取到cookie"}"#,
            config: config, episode: episode)) { error in
            guard case EngineError.cloudLoginRequired(let provider, _) = error else {
                return XCTFail("应抛 cloudLoginRequired，实际 \(error)")
            }
            XCTAssertEqual(provider, .uc)
        }
    }

    // MARK: UC 桥接

    func testUcBridgeExtract() {
        let accounts = [CloudAccount(kind: .uc, name: "UC 网盘",
                                     secrets: ["cookie": "__pus=uc-secret"])]
        let extracted = CspCloudCookieBridge.extractSecrets(from: accounts)
        XCTAssertEqual(extracted["uc"], "__pus=uc-secret")
    }
}
