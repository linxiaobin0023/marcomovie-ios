import XCTest
@testable import MarcoMovie

final class CspImportTests: XCTestCase {
    func testParseFlagNeverReturnsDirectPlayback() {
        let episode = PlayEpisode(id: "1", title: "1", urlHint: "page")
        for value in ["1", "\"1\""] {
            let json = #"{"parse":\#(value),"url":"https://example.com/watch/1"}"#
            XCTAssertThrowsError(try CspResultParser.parsePlay(json: json, episode: episode)) { error in
                XCTAssertTrue(error.localizedDescription.contains("parse=1"))
            }
        }
    }

    func testSiteJarOverridesBothURLAndDigest() throws {
        let digest = "0123456789ABCDEF0123456789ABCDEF"
        let text = """
        { "spider": "./shared.jar;md5;\(digest)", "sites": [
          { "key": "one", "type": 3, "api": "csp_A" },
          { "key": "two", "type": 3, "api": "csp_B", "jar": "other.jar" }
        ] }
        """
        let parsed = try SubscriptionParser.parse(text: text, baseURL: URL(string: "https://example.com/t/config"),
                                                  subscriptionId: UUID())
        XCTAssertEqual(parsed.sites[0].jar, "https://example.com/t/shared.jar")
        XCTAssertEqual(parsed.sites[0].jarMD5, digest.lowercased())
        XCTAssertEqual(parsed.sites[1].jar, "https://example.com/t/other.jar")
        XCTAssertNil(parsed.sites[1].jarMD5)
        let old = try JSONEncoder().encode(parsed.sites[1])
        XCTAssertNil(try JSONDecoder().decode(SourceConfig.self, from: old).jarMD5)
    }

    func testNativeLibrariesOutsideLibDirectoryAreRejected() async throws {
        let data = directory(["classes10.dex", "classes.dex", "classes2.dex", "classesTest.dex",
                              "assets/guard.so", "lib/x86/library.so"])
        let manifest = try DexConversionPipeline.probeManifest(jarData: data)
        XCTAssertEqual(manifest.dexEntries, ["classes.dex", "classes2.dex", "classes10.dex"])
        XCTAssertEqual(manifest.nativeLibraries, ["assets/guard.so", "lib/x86/library.so"])
        let config = SourceConfig(name: "native", kind: .cspJar, api: "csp_Test", jar: "file:///native.jar")
        let runtime = Runtime()
        let engine = CspEngine(runtime: runtime)
        do {
            _ = try await engine.prepareJar(config: config, data: data)
            XCTFail("应拒绝含 .so 的插件")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("needsNative"))
        }
        do {
            _ = try await engine.home(config: config)
            XCTFail("导入失败后应向站点返回原始错误")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("needsNative"))
        }
        XCTAssertEqual(runtime.conversions, 0)
    }

    func testImportDeduplicationCacheReuseAndSpiderLifecycle() async throws {
        let data = directory(["classes.dex", UUID().uuidString])
        let digest = DexConversionPipeline.md5Hex(of: data)
        let dir = try DexConversionPipeline.jarDirectory(md5: digest)
        defer { try? FileManager.default.removeItem(at: dir) }
        var site = SourceConfig(name: "A", kind: .cspJar, api: "csp_A", jar: "file:///test.jar", jarMD5: digest)
        let runtime = Runtime()
        let engine = CspEngine(runtime: runtime)
        do {
            _ = try await engine.home(config: site)
            XCTFail("未导入时不应在调用路径下载或转换")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("尚未导入"))
        }
        let initial = site
        async let first = engine.prepareJar(config: initial, data: data)
        async let second = engine.prepareJar(config: initial, data: data)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.convertedJar, b.convertedJar)
        let home = try await engine.home(config: site)
        XCTAssertEqual(home.categories.first?.id, "movies")
        XCTAssertEqual(home.items.first?.id, "film")
        _ = try await engine.home(config: site)
        XCTAssertEqual(runtime.created, 1)
        site.ext = "new"
        _ = try await engine.home(config: site)
        XCTAssertEqual(runtime.created, 2)
        XCTAssertEqual(runtime.destroyed, ["1"])
        engine.release(sourceID: site.id)

        let restored = CspEngine(runtime: runtime)
        await restored.prepareJars(for: [site])
        _ = try await restored.home(config: site)
        XCTAssertEqual(runtime.destroyed, ["1", "2"])
        XCTAssertEqual(runtime.conversions, 1)
        do {
            _ = try await restored.prepareJar(config: site, data: Data())
            XCTFail("MD5 不符应中止导入")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("MD5"))
        }
        XCTAssertNotNil(try DexConversionPipeline.cached(md5: digest))
    }

    func testWorkerSkipsExpiredCalls() async throws {
        let permit = DispatchSemaphore(value: 0)
        CspWorker.enqueue { _ = permit.wait(timeout: .now() + 2) }
        do {
            try await CspWorker.run(timeout: 0.05, stage: "排队") { XCTFail("超时后不应再执行 JNI") }
            XCTFail("应放弃等待")
        } catch let timeout as CspWorker.Timeout {
            XCTAssertFalse(timeout.started)
        }
        permit.signal()
        try await CspWorker.run(timeout: 2, stage: "恢复") {}
    }

    // probeManifest 只解析 ZIP 中央目录。这里构造文件名记录和 EOCD，转换器用测试替身。
    private func directory(_ names: [String]) -> Data {
        var bytes = Data()
        for name in names {
            var header = Data(repeating: 0, count: 46)
            header[0..<4] = Data([0x50, 0x4B, 1, 2])
            header[28] = UInt8(name.utf8.count)
            bytes.append(header)
            bytes.append(contentsOf: name.utf8)
        }
        var end = Data(repeating: 0, count: 22)
        end[0..<4] = Data([0x50, 0x4B, 5, 6])
        end[8] = UInt8(names.count)
        end[10] = UInt8(names.count)
        end[12] = UInt8(truncatingIfNeeded: bytes.count)
        end[13] = UInt8(bytes.count >> 8)
        return bytes + end
    }

    private final class Runtime: JvmRuntime {
        var conversions = 0
        var created = 0
        var destroyed: [String] = []
        let isStarted = true
        func start(javaHome: URL, hostJar: URL, workDir: URL) throws {}
        func missingClassReport() -> [String] { [] }

        func convertDex(jarFile: URL, dexEntries: [String], outputJar: URL) throws -> String {
            conversions += 1
            try Data("mock".utf8).write(to: outputJar)
            return #"{"classCount":1}"#
        }

        func createSpider(convertedJar: URL, className: String, ext: String?) throws -> String {
            created += 1
            return String(created)
        }

        func invokeSpider(handle: String, method: String, argsJSON: String) throws -> String {
            if method == "homeContent" { return #"{"class":[{"type_id":"movies","type_name":"电影"}]}"# }
            XCTAssertEqual(method, "homeVideoContent")
            return #"{"list":[{"vod_id":"film","vod_name":"影片"}]}"#
        }

        func destroySpider(handle: String) { destroyed.append(handle) }
    }
}
