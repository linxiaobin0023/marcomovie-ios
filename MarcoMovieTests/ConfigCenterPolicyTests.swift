import XCTest
@testable import MarcoMovie

final class ConfigCenterPolicyTests: XCTestCase {

    private func csp(_ name: String, enabled: Bool = true) -> SourceConfig {
        var source = SourceConfig(name: name, kind: .cspJar,
                                  api: "csp_Test")
        source.enabled = enabled
        return source
    }

    func testDetectsConfigCenterNames() {
        XCTAssertTrue(ConfigCenterPolicy.isConfigCenter(csp("🐮配置｜中心🐮")))
        XCTAssertTrue(ConfigCenterPolicy.isConfigCenter(csp("🐮我的｜网盘🐮")))
        XCTAssertTrue(ConfigCenterPolicy.isConfigCenter(csp("配置中心")))
        XCTAssertTrue(ConfigCenterPolicy.isConfigCenter(csp("牛虎配置中心")))
    }

    func testRejectsOrdinarySources() {
        XCTAssertFalse(ConfigCenterPolicy.isConfigCenter(csp("🐮免费分享🐮")))
        XCTAssertFalse(ConfigCenterPolicy.isConfigCenter(csp("网盘影视大全")))
        XCTAssertFalse(ConfigCenterPolicy.isConfigCenter(
            SourceConfig(name: "配置中心", kind: .httpCms,
                         api: "https://example.com")))
    }

    func testDetectedSkipsDisabled() {
        let sources = [csp("配置｜中心"), csp("我的｜网盘", enabled: false),
                       csp("普通源")]
        XCTAssertEqual(ConfigCenterPolicy.detected(in: sources).count, 1)
    }

    func testProviderStatusUsesBridgeSecrets() {
        let accounts = [
            CloudAccount(kind: .quark, name: "夸克",
                         secrets: ["cookie": "x"]),
            CloudAccount(kind: .baidu, name: "百度",
                         secrets: ["cookie": "  "])
        ]
        let status = ConfigCenterPolicy.providerStatus(accounts: accounts)
        XCTAssertEqual(status.count, 5)
        XCTAssertTrue(status.first { $0.kind == .quark }?.configured == true)
        XCTAssertTrue(status.first { $0.kind == .baidu }?.configured == false)
        XCTAssertTrue(status.first { $0.kind == .pan115 }?.configured == false)
    }
}
