import XCTest
@testable import MarcoMovie

/// 崩溃哨兵防误隔离（2026-12-22 花卷实测：装新版 terminate 时
/// createSpider 在途，旧逻辑永久黑名单且弹窗只有「好」）。
final class CspCrashGuardTests: XCTestCase {

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "csp-crash-guard-\(UUID().uuidString)")!
    }

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("csp-guard-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testLegacyPermanentBlacklistMigratedAway() {
        let defaults = defaults()
        defaults.set(DexConversionPipeline.converterVersion,
                     forKey: "cspCrashBlacklistVersion")
        defaults.set(["csp_AiNewHuaJuanGuard"], forKey: "cspCrashBlacklist")
        CspCrashGuard.checkOnLaunch(defaults: defaults, directory: tempDir())
        XCTAssertNil(defaults.stringArray(forKey: "cspCrashBlacklist"))
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_AiNewHuaJuanGuard", defaults: defaults))
    }

    func testFirstResidualIsProbationNotQuarantine() {
        let defaults = defaults()
        let now = Date()
        CspCrashGuard.recordResidual(api: "csp_X", method: "createSpider",
                                     now: now, defaults: defaults)
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_X", now: now, defaults: defaults))
    }

    func testSecondResidualQuarantinesThenExpires() {
        let defaults = defaults()
        let now = Date()
        CspCrashGuard.recordResidual(api: "csp_X", method: "play",
                                     now: now, defaults: defaults)
        CspCrashGuard.recordResidual(api: "csp_X", method: "play",
                                     now: now.addingTimeInterval(60),
                                     defaults: defaults)
        XCTAssertTrue(CspCrashGuard.isQuarantined(
            api: "csp_X", now: now.addingTimeInterval(120),
            defaults: defaults))
        let afterExpiry = now.addingTimeInterval(
            60 + CspCrashGuard.quarantineDuration + 1)
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_X", now: afterExpiry, defaults: defaults))
    }

    func testManualClearAndSuccessResetStrikes() {
        let defaults = defaults()
        let now = Date()
        CspCrashGuard.recordResidual(api: "csp_X", method: "play",
                                     now: now, defaults: defaults)
        CspCrashGuard.recordResidual(api: "csp_X", method: "play",
                                     now: now, defaults: defaults)
        XCTAssertTrue(CspCrashGuard.isQuarantined(
            api: "csp_X", now: now, defaults: defaults))
        CspCrashGuard.clearQuarantine(api: "csp_X", defaults: defaults)
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_X", now: now, defaults: defaults))
        // 成功清观察：之后一次残留只记观察，不直接隔离。
        CspCrashGuard.recordSuccess(api: "csp_X", defaults: defaults)
        CspCrashGuard.recordResidual(api: "csp_X", method: "play",
                                     now: now, defaults: defaults)
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_X", now: now, defaults: defaults))
    }

    func testConcurrentMarkersIndependent() {
        let dir = tempDir()
        let first = CspCrashGuard.begin(
            api: "csp_A", name: "A", method: "home", directory: dir)
        let second = CspCrashGuard.begin(
            api: "csp_B", name: "B", method: "play", directory: dir)
        CspCrashGuard.end(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        CspCrashGuard.clearAllMarkers(directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testResidualMarkerOnLaunchRecordsProbation() {
        let defaults = defaults()
        defaults.set(DexConversionPipeline.converterVersion,
                     forKey: "cspCrashBlacklistVersion")
        let dir = tempDir()
        _ = CspCrashGuard.begin(api: "csp_X", name: "X",
                                method: "createSpider", directory: dir)
        CspCrashGuard.checkOnLaunch(defaults: defaults, directory: dir)
        XCTAssertFalse(CspCrashGuard.isQuarantined(
            api: "csp_X", defaults: defaults))
        // 哨兵已消费清除。
        let remaining = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remaining.isEmpty)
    }
}
