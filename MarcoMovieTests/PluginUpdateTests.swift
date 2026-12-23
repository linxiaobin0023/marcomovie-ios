import XCTest
@testable import MarcoMovie

/// 插件自动更新/回滚单测：全部合成包与 example.com 地址，
/// 不含真实插件、更新地址或凭证。
final class PluginUpdateTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginUpdateTests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    private func package(
        id: String = "com.example.update",
        version: String,
        name: String = "合成插件",
        capabilities: [String: Bool] = ["home": true, "search": true],
        origins: [String] = ["https://api.example.com"],
        mediaOrigins: [String] = ["https://img.example.com"],
        channels: [[String: String]] = [["id": "main", "label": "主频道"]],
        updateURL: String? = "https://updates.example.com/plugin.json",
        code: String = "module.exports={home:function(){return {items:[]};}};"
    ) -> Data {
        var manifest: [String: Any] = [
            "id": id,
            "name": name,
            "version": version,
            "author": "test",
            "network": [
                "origins": origins,
                "mediaOrigins": mediaOrigins,
                "releaseOrigins": ["https://updates.example.com"],
            ],
            "capabilities": capabilities,
            "catalog": ["channels": channels],
        ]
        if let updateURL {
            manifest["update"] = ["url": updateURL]
        }
        let object: [String: Any] = [
            "schemaVersion": 1,
            "manifest": manifest,
            "code": code,
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private final class FakeFetcher: HGPluginUpdateFetching {
        var responses: [String: Data] = [:]
        var requestedURLs: [String] = []

        func fetch(_ url: URL, allowedOrigins: Set<String>) async throws -> Data {
            requestedURLs.append(url.absoluteString)
            guard let data = responses[url.absoluteString] else {
                throw EngineError.network("synthetic missing response")
            }
            return data
        }
    }

    func testVersionComparisonRules() {
        XCTAssertEqual(HGPluginVersion.compare("1.10.0", "1.9.9"), .orderedDescending)
        XCTAssertEqual(HGPluginVersion.compare("v1.2", "1.2.0"), .orderedSame)
        XCTAssertEqual(HGPluginVersion.compare("1.0.0-alpha.2", "1.0.0-alpha.10"),
                       .orderedAscending)
        XCTAssertEqual(HGPluginVersion.compare("1.0.0-alpha", "1.0.0"),
                       .orderedAscending)
        XCTAssertEqual(HGPluginVersion.compare("1.0.0+build.9", "1.0.0+build.1"),
                       .orderedSame)
        XCTAssertEqual(HGPluginVersion.compare("2026.01.02", "2025.12.31"),
                       .orderedDescending)
        XCTAssertEqual(HGPluginVersion.compare("1.2b", "1.2a"), .orderedDescending)
        XCTAssertFalse(HGPluginVersion.isNewer(candidate: "", than: "0.0.1"))
        XCTAssertTrue(HGPluginVersion.isNewer(candidate: "0.0.1", than: ""))
        XCTAssertFalse(HGPluginVersion.isNewer(candidate: "1.0.0", than: "1.0.0"))
        XCTAssertFalse(HGPluginVersion.isNewer(candidate: "0.9.0", than: "1.0.0"))
    }

    func testUpdatePreviewDiffCapabilitiesAndOrigins() throws {
        let current = try HGPluginPackage.preview(package(version: "1.0.0"))
        let candidate = try HGPluginPackage.preview(package(
            version: "1.1.0",
            capabilities: ["home": true, "detail": true],
            origins: ["https://api.example.com", "https://api2.example.com/path?x=1"],
            mediaOrigins: ["https://cdn.example.com"],
            channels: [["id": "main", "label": "主频道"],
                       ["id": "new", "label": "新频道"]],
            updateURL: "https://updates.example.com/v2/plugin.json"))
        let diff = HGPluginUpdateDiff.make(current: current, candidate: candidate)
        XCTAssertEqual(diff.addedCapabilities, ["detail"])
        XCTAssertEqual(diff.removedCapabilities, ["search"])
        XCTAssertEqual(diff.addedOrigins, ["https://api2.example.com"])
        XCTAssertEqual(diff.addedMediaOrigins, ["https://cdn.example.com"])
        XCTAssertEqual(diff.removedMediaOrigins, ["https://img.example.com"])
        XCTAssertEqual(diff.addedChannels, ["新频道"])
        XCTAssertEqual(diff.currentUpdateHost, "updates.example.com")
        XCTAssertEqual(diff.candidateUpdateHost, "updates.example.com")
        XCTAssertTrue(diff.hasPermissionChanges)
    }

    func testValidationFailureKeepsCurrentAndPrevious() throws {
        _ = try HGPluginStore.install(package(version: "1.0.0"), directory: directory)
        _ = try HGPluginStore.install(package(version: "1.1.0"), directory: directory)
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: "com.example.update", directory: directory), "1.1.0")
        XCTAssertEqual(HGPluginStore.previousVersion(
            id: "com.example.update", directory: directory), "1.0.0")

        XCTAssertThrowsError(try HGPluginStore.installUpdateCandidate(
            Data(#"{"schemaVersion":1,"manifest":{"id":"com.example.update"},"code":""}"#.utf8),
            expectedId: "com.example.update", directory: directory))
        XCTAssertThrowsError(try HGPluginStore.installUpdateCandidate(
            package(id: "com.example.other", version: "9.0.0"),
            expectedId: "com.example.update", directory: directory))
        XCTAssertThrowsError(try HGPluginStore.installUpdateCandidate(
            package(version: "1.0.0"),
            expectedId: "com.example.update", directory: directory))

        XCTAssertEqual(HGPluginStore.installedVersion(
            id: "com.example.update", directory: directory), "1.1.0")
        XCTAssertEqual(HGPluginStore.previousVersion(
            id: "com.example.update", directory: directory), "1.0.0")
    }

    func testRollbackSwapsSlotsAndSuppressesImmediateReprompt() async throws {
        let fetcher = FakeFetcher()
        fetcher.responses["https://updates.example.com/plugin.json"] =
            package(version: "2.0.0")
        let manager = HGPluginUpdateManager(directory: directory, fetcher: fetcher)
        let installed = try HGPluginStore.install(
            package(version: "1.0.0"), directory: directory)
        var config = installed
        config.order = 7
        config.enabled = false

        let outcome = await manager.check(config: config, force: true)
        guard case .updateAvailable(let diff) = outcome else {
            return XCTFail("expected updateAvailable, got \(outcome)")
        }
        XCTAssertEqual(diff.candidateVersion, "2.0.0")
        // 检查只落 pending，未确认前当前版不变。
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: config.api, directory: directory), "1.0.0")

        let upgraded = try manager.installPending(config: config)
        XCTAssertEqual(upgraded.id, config.id)
        XCTAssertEqual(upgraded.order, 7)
        XCTAssertFalse(upgraded.enabled)
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: config.api, directory: directory), "2.0.0")
        XCTAssertEqual(HGPluginStore.previousVersion(
            id: config.api, directory: directory), "1.0.0")

        let rolledBack = try manager.rollback(config: upgraded)
        XCTAssertEqual(rolledBack.id, config.id)
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: config.api, directory: directory), "1.0.0")
        XCTAssertEqual(HGPluginStore.previousVersion(
            id: config.api, directory: directory), "2.0.0")
        XCTAssertEqual(manager.state(id: config.api).ignoredVersion, "2.0.0")

        // 自动检查不立刻再推刚回滚离开的 2.0.0；手动检查可重新确认。
        let automatic = await manager.check(config: rolledBack, force: false)
        XCTAssertEqual(automatic, .ignored(version: "2.0.0"))
        let manual = await manager.check(config: rolledBack, force: true)
        guard case .updateAvailable = manual else {
            return XCTFail("expected manual updateAvailable, got \(manual)")
        }
    }

    func testStorageAccountAndSourceIdentityPreserved() async throws {
        let fetcher = FakeFetcher()
        fetcher.responses["https://updates.example.com/plugin.json"] =
            package(version: "1.1.0", name: "合成插件新版")
        let manager = HGPluginUpdateManager(directory: directory, fetcher: fetcher)
        var config = try HGPluginStore.install(
            package(version: "1.0.0"), directory: directory)
        config.order = 3

        let storage = HGPluginStorage(id: config.api, directory: directory)
        storage.set(HGPluginStorage.hostTokenKey, "synthetic-token")
        storage.set(HGPluginStorage.hostUserKey, #"{"id":5,"nickname":"合成用户"}"#)
        storage.set("plugin-key", "plugin-value")
        let storageURL = HGPluginStore.storageURL(id: config.api, directory: directory)
        let storageBefore = try Data(contentsOf: storageURL)

        let favorite = FavoriteRecord(
            sourceId: config.id, sourceName: config.name,
            item: MediaItem(id: "42", title: "合成剧"))
        let history = HistoryRecord(
            sourceId: config.id, sourceName: config.name,
            item: MediaItem(id: "42", title: "合成剧"),
            episodeTitle: "第1集", positionSeconds: 12, durationSeconds: 60)

        _ = await manager.check(config: config, force: true)
        let upgraded = try manager.installPending(config: config)
        XCTAssertEqual(upgraded.id, favorite.sourceId)
        XCTAssertEqual(upgraded.id, history.sourceId)
        XCTAssertEqual(upgraded.name, "合成插件新版")
        XCTAssertEqual(try Data(contentsOf: storageURL), storageBefore)
        let reloadedStorage = HGPluginStorage(id: config.api, directory: directory)
        XCTAssertEqual(reloadedStorage.get(HGPluginStorage.hostTokenKey),
                       "synthetic-token")
        XCTAssertEqual(reloadedStorage.get("plugin-key"), "plugin-value")

        let rolledBack = try manager.rollback(config: upgraded)
        XCTAssertEqual(rolledBack.id, config.id)
        XCTAssertEqual(try Data(contentsOf: storageURL), storageBefore)
    }

    func testDowngradeAndSameVersionDoNotPrompt() async throws {
        let fetcher = FakeFetcher()
        let manager = HGPluginUpdateManager(directory: directory, fetcher: fetcher)
        let config = try HGPluginStore.install(
            package(version: "2.0.0"), directory: directory)

        fetcher.responses["https://updates.example.com/plugin.json"] =
            package(version: "1.0.0")
        let downgrade = await manager.check(config: config, force: true)
        XCTAssertEqual(downgrade, .notNewer(version: "1.0.0"))
        XCTAssertNil(manager.pendingDiff(id: config.api))

        fetcher.responses["https://updates.example.com/plugin.json"] =
            package(version: "2.0.0")
        let same = await manager.check(config: config, force: true)
        XCTAssertEqual(same, .upToDate(version: "2.0.0"))
        XCTAssertNil(manager.pendingDiff(id: config.api))
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: config.api, directory: directory), "2.0.0")
    }

    func testNoUpdateAddressAndMetadataFlow() async throws {
        let fetcher = FakeFetcher()
        let manager = HGPluginUpdateManager(directory: directory, fetcher: fetcher)
        let noAddress = try HGPluginStore.install(
            package(id: "com.example.noupdate", version: "1.0.0", updateURL: nil),
            directory: directory)
        let outcome = await manager.check(config: noAddress, force: true)
        XCTAssertEqual(outcome, .noUpdateAddress)
        XCTAssertTrue(fetcher.requestedURLs.isEmpty)

        let config = try HGPluginStore.install(
            package(version: "1.0.0"), directory: directory)
        fetcher.responses["https://updates.example.com/plugin.json"] =
            Data(#"{"version":"1.2.0","packageUrl":"/packages/plugin-1.2.0.json"}"#.utf8)
        fetcher.responses["https://updates.example.com/packages/plugin-1.2.0.json"] =
            package(version: "1.2.0")
        let metadataOutcome = await manager.check(config: config, force: true)
        guard case .updateAvailable(let diff) = metadataOutcome else {
            return XCTFail("expected metadata updateAvailable, got \(metadataOutcome)")
        }
        XCTAssertEqual(diff.candidateVersion, "1.2.0")
        XCTAssertEqual(HGPluginStore.installedVersion(
            id: config.api, directory: directory), "1.0.0")
    }

    func testDeclineSuppressesAutomaticPrompt() async throws {
        let fetcher = FakeFetcher()
        fetcher.responses["https://updates.example.com/plugin.json"] =
            package(version: "1.1.0")
        let manager = HGPluginUpdateManager(directory: directory, fetcher: fetcher)
        let config = try HGPluginStore.install(
            package(version: "1.0.0"), directory: directory)
        _ = await manager.check(config: config, force: true)
        manager.declinePending(id: config.api)
        XCTAssertNil(manager.pendingDiff(id: config.api))
        XCTAssertEqual(manager.state(id: config.api).ignoredVersion, "1.1.0")
        let automatic = await manager.check(config: config, force: false)
        XCTAssertEqual(automatic, .ignored(version: "1.1.0"))
    }
}
