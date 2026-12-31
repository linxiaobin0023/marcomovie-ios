import Foundation
import UIKit
import Network
import XCTest
@testable import MarcoMovie

/// Phase 1 & Phase 2 性能优化回归与基准验证测试：
/// 覆盖 AppLogger、LocalCache/SourceHealthTracker、SecretVault 密文缓存、
/// AppStore 批量合并与 O(1) 索引、SubscriptionParser jarMD5、JSEngine DOM 缓存、
/// NativeMediaProxyServer 原生流转发、
/// NativeJvmRuntime 零二次序列化。
final class PerformanceOptimizationTests: XCTestCase {

    // MARK: - AppLogger 非阻塞批写与环形缓冲

    func testAppLoggerBurstIsNonBlockingAndBounded() {
        let start = CFAbsoluteTimeGetCurrent()
        for i in 0..<1000 {
            AppLogger.shared.log("PERF", "burst-line-\(i)")
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        // 改造前 1000 次同步 write+fsync 需 1500~4000ms；改造后应 < 150ms（通常 < 15ms）
        XCTAssertLessThan(elapsedMs, 250.0, "AppLogger 1000 次日志写入耗时过高：\(elapsedMs)ms")
        XCTAssertLessThanOrEqual(AppLogger.shared.lines.count, 3000)
        AppLogger.shared.flushSync()
        XCTAssertTrue(AppLogger.shared.allText().contains("burst-line-999"))
        print("[BENCH] AppLogger 1000 lines burst = \(String(format: "%.2f", elapsedMs))ms")
    }

    // MARK: - LocalCache SWR 与 SourceHealthTracker

    func testLocalCacheSWRTransitionsAndDiskPersistence() {
        let ns = "perf_test_\(UUID().uuidString)"
        let key = "sample-key"
        struct Payload: Codable, Equatable { let value: String }

        LocalCache.shared.store(
            Payload(value: "hello"),
            namespace: ns,
            key: key,
            ttl: 60,
            staleTTL: 300,
            persistToDisk: true
        )
        let fresh = LocalCache.shared.lookup(namespace: ns, key: key, as: Payload.self)
        if case .fresh(let p) = fresh {
            XCTAssertEqual(p, Payload(value: "hello"))
        } else {
            XCTFail("期望 .fresh，实际 \(fresh)")
        }

        // 写一个已过软 TTL 但仍在 stale 窗口的条目
        LocalCache.shared.store(
            Payload(value: "stale-ok"),
            namespace: ns,
            key: "stale-key",
            ttl: -1,
            staleTTL: 300,
            persistToDisk: false
        )
        let stale = LocalCache.shared.lookup(namespace: ns, key: "stale-key", as: Payload.self, readDisk: false)
        if case .stale(let p) = stale {
            XCTAssertEqual(p, Payload(value: "stale-ok"))
        } else {
            XCTFail("期望 .stale，实际 \(stale)")
        }

        LocalCache.shared.clearNamespace(ns)
    }

    // MARK: - 首页快照 SWR 静默刷新处置（2026-12-31）

    func testHomeSnapshotRefreshPolicy() {
        typealias Policy = HomeSnapshotRefreshPolicy
        // 有快照上屏 + 空结果 -> 保留旧墙
        XCTAssertEqual(Policy.decide(hasDisplayedSnapshot: true,
                                     fetchedItemsEmpty: true,
                                     contentUnchanged: false),
                       .retainDisplayed)
        // 有快照 + 内容未变 -> 只刷时间戳零重排
        XCTAssertEqual(Policy.decide(hasDisplayedSnapshot: true,
                                     fetchedItemsEmpty: false,
                                     contentUnchanged: true),
                       .refreshTimestampOnly)
        // 有快照 + 内容变化 -> 替换
        XCTAssertEqual(Policy.decide(hasDisplayedSnapshot: true,
                                     fetchedItemsEmpty: false,
                                     contentUnchanged: false),
                       .apply)
        // 无快照 -> 一律应用（含空结果走空态）
        XCTAssertEqual(Policy.decide(hasDisplayedSnapshot: false,
                                     fetchedItemsEmpty: true,
                                     contentUnchanged: false),
                       .apply)
        let cats = [MediaCategory(id: "1", name: "电影")]
        let items = [MediaItem(id: "a", title: "甲", posterURL: "https://x/a.jpg")]
        XCTAssertTrue(Policy.contentUnchanged(
            newCategories: cats, newItems: items,
            displayedCategories: cats, displayedItems: items))
        XCTAssertFalse(Policy.contentUnchanged(
            newCategories: cats,
            newItems: [MediaItem(id: "a", title: "甲", posterURL: "https://x/b.jpg",
                                 remarks: "更新至2集")],
            displayedCategories: cats, displayedItems: items))
    }

    // MARK: - 海报按显示尺寸降采样（2026-12-31 三档）

    func testPosterDecodeDownsampledToDisplayTiers() throws {
        // 1200x1800 原图（纯色非黑，避免黑边裁剪干扰尺寸断言）
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        let big = UIGraphicsImageRenderer(
            size: CGSize(width: 1200, height: 1800), format: format).image { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 1800))
        }
        let data = try XCTUnwrap(big.jpegData(compressionQuality: 0.9))
        for (tier, bound) in [(240, 240), (480, 480), (960, 960)] {
            let decoded = try XCTUnwrap(
                PosterImageLoader.decodeDownsampled(data: data, maxPixel: tier))
            let px = CGSize(width: decoded.size.width * decoded.scale,
                            height: decoded.size.height * decoded.scale)
            XCTAssertLessThanOrEqual(max(px.width, px.height),
                                     CGFloat(bound) + 1,
                                     "档位 \(tier) 长边超界: \(px)")
            XCTAssertEqual(px.width / px.height, 2.0 / 3.0, accuracy: 0.02)
        }
        // 小图不放大
        let small = UIGraphicsImageRenderer(
            size: CGSize(width: 100, height: 150), format: format).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 150))
        }
        let smallData = try XCTUnwrap(small.jpegData(compressionQuality: 0.9))
        let decodedSmall = try XCTUnwrap(
            PosterImageLoader.decodeDownsampled(data: smallData, maxPixel: 480))
        XCTAssertLessThanOrEqual(
            max(decodedSmall.size.width, decodedSmall.size.height), 151)
    }

    func testPosterSmallTierReusesLargerCachedTier() {
        let url = URL(string: "https://example.com/tier-\(UUID().uuidString).jpg")!
        defer { PosterImageCache.shared.removeAllForTests() }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(
            size: CGSize(width: 320, height: 480), format: format).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 480))
        }
        PosterImageCache.shared.removeAllForTests()
        PosterImageCache.shared.store(img, for: url, maxPixel: 480)
        // 小档请求直接复用已缓存大档；大档请求先拿小档预览
        XCTAssertNotNil(PosterImageCache.shared.image(for: url, maxPixel: 240))
        XCTAssertNil(PosterImageCache.shared.image(for: url, maxPixel: 960))
        XCTAssertNotNil(PosterImageCache.shared.bestAvailableImage(for: url, maxPixel: 960))
    }

    func testSourceHealthTrackerScoringAndCapabilities() {
        let fastId = UUID()
        let slowId = UUID()
        let fastSource = SourceConfig(id: fastId, name: "Fast", kind: .httpCms, api: "https://fast.test")
        let slowSource = SourceConfig(id: slowId, name: "Slow", kind: .httpCms, api: "https://slow.test")

        SourceHealthTracker.shared.record(sourceId: fastId, elapsedMs: 80, succeeded: true)
        SourceHealthTracker.shared.record(sourceId: slowId, elapsedMs: 2800, succeeded: false)

        XCTAssertLessThan(
            SourceHealthTracker.shared.searchPriorityScore(for: fastSource),
            SourceHealthTracker.shared.searchPriorityScore(for: slowSource)
        )

        SourceHealthTracker.shared.markCmsListAction(sourceId: fastId, useList: true)
        XCTAssertTrue(SourceHealthTracker.shared.prefersCmsListAction(sourceId: fastId))

        let testHost = "perf-\(UUID().uuidString.prefix(8)).example.com"
        SourceHealthTracker.shared.recordPreferredParser(host: testHost, parserURL: "https://jx.fast/api?url=")
        XCTAssertEqual(SourceHealthTracker.shared.preferredParserURL(for: testHost), "https://jx.fast/api?url=")
    }

    // MARK: - SecretVault 密文缓存稳定性

    func testSecretVaultEncryptCachedReusesCiphertext() {
        let plain = "secret-token-\(UUID().uuidString)"
        let c1 = SecretVault.encryptCached(plain)
        let c2 = SecretVault.encryptCached(plain)
        XCTAssertTrue(SecretVault.isEncrypted(c1))
        XCTAssertEqual(c1, c2, "encryptCached 应对未修改明文复用同一会话密文")
        XCTAssertEqual(SecretVault.decrypt(c1), plain)
    }

    // MARK: - SubscriptionParser ;md5; 提取

    func testSubscriptionParserExtractsJarMD5() throws {
        let json = """
        // 顶部注释不应误触发 Base64 解码
        {
          "spider": "https://cdn.example.com/spider.jar;md5;0123456789abcdef0123456789abcdef",
          "sites": [
            { "key": "csp_demo", "name": "Demo", "type": 3, "api": "csp_Demo" },
            { "key": "csp_custom", "name": "Custom", "type": 3, "api": "csp_Custom",
              "jar": "https://cdn.example.com/other.jar;md5;fedcba9876543210fedcba9876543210" }
          ]
        }
        """
        let parsed = try SubscriptionParser.parse(
            text: json,
            baseURL: URL(string: "https://cdn.example.com/config.json"),
            subscriptionId: UUID()
        )
        XCTAssertEqual(parsed.spiderJar, "https://cdn.example.com/spider.jar")
        XCTAssertEqual(parsed.sites.count, 2)
        XCTAssertEqual(parsed.sites[0].jar, "https://cdn.example.com/spider.jar")
        XCTAssertEqual(parsed.sites[0].jarMD5, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(parsed.sites[1].jar, "https://cdn.example.com/other.jar")
        XCTAssertEqual(parsed.sites[1].jarMD5, "fedcba9876543210fedcba9876543210")
    }

    // MARK: - NativeJvmRuntime 零二次序列化快速路径

    func testNativeJvmRuntimeInvokePayloadFastPath() throws {
        let payload = NativeJvmRuntime.invokeSpiderPayload(
            method: "detailContent",
            argsJSON: #"[["id-1","带\"引号\"与中文"]]"#
        )
        let data = try XCTUnwrap(payload.data(using: .utf8))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["method"] as? String, "detailContent")
        let args = try XCTUnwrap(obj["args"] as? [[String]])
        XCTAssertEqual(args, [["id-1", "带\"引号\"与中文"]])
    }

    // MARK: - NativeMediaProxyServer 端到端带头流式代理 + 206 Range 透传

    func testNativeMediaProxyServerForwardsHeadersAndRange() async throws {
        // 起一个极简本地回显上游，校验自定义 X-Test-Auth 与 Range 透传
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let upstream = try NWListener(using: params)
        let q = DispatchQueue(label: "test.nativeproxy.upstream")
        upstream.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let hasAuth = text.lowercased().contains("x-test-auth: bingtv-ok")
                let hasRange = text.lowercased().contains("range: bytes=0-5")
                let body = (hasAuth && hasRange) ? "012345" : "BAD:\(hasAuth):\(hasRange)"
                let status = (hasAuth && hasRange) ? "206 Partial Content" : "403 Forbidden"
                let resp = "HTTP/1.1 \(status)\r\n"
                    + "Content-Type: video/mp4\r\n"
                    + "Content-Length: \(body.utf8.count)\r\n"
                    + "Connection: close\r\n\r\n" + body
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let upstreamPort: UInt16 = await withCheckedContinuation { cont in
            var resumed = false
            upstream.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume(returning: upstream.port?.rawValue ?? 0)
                case .failed, .cancelled:
                    resumed = true
                    cont.resume(returning: 0)
                default:
                    break
                }
            }
            upstream.start(queue: q)
        }
        defer { upstream.cancel() }
        XCTAssertGreaterThan(upstreamPort, 0)

        let upstreamURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(upstreamPort)/movie.mp4"))
        let proxiedStr = try XCTUnwrap(NativeMediaProxyServer.shared.register(
            url: upstreamURL,
            headers: ["X-Test-Auth": "bingtv-ok", "Referer": "https://ref.example.com/"]
        ))
        let proxiedURL = try XCTUnwrap(URL(string: proxiedStr))

        var req = URLRequest(url: proxiedURL)
        req.setValue("bytes=0-5", forHTTPHeaderField: "Range")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(resp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 206)
        XCTAssertEqual(String(data: data, encoding: .utf8), "012345")
    }

    // MARK: - AppStore 批量事务与 O(1) 索引

    @MainActor
    func testAppStorePerformBatchAndIndexedLookup() {
        let store = AppStore.shared
        let prefix = "perf-batch-\(UUID().uuidString.prefix(8))"
        let src = SourceConfig(id: UUID(), name: "PerfSrc", kind: .httpCms, api: "https://perf.test")
        let items = (0..<50).map { MediaItem(id: "\(prefix)-\($0)", title: "影片 \($0)") }
        let start = CFAbsoluteTimeGetCurrent()
        store.performBatch {
            for item in items {
                store.toggleFavorite(item: item, source: src)
            }
        }
        let batchMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertTrue(store.isFavorite(item: items[0], sourceId: src.id))
        XCTAssertTrue(store.isFavorite(item: items[49], sourceId: src.id))
        // 清理测试写入
        store.performBatch {
            for item in items {
                store.toggleFavorite(item: item, source: src)
            }
        }
        XCTAssertFalse(store.isFavorite(item: items[0], sourceId: src.id))
        print("[BENCH] AppStore performBatch 50 favorites = \(String(format: "%.2f", batchMs))ms")
    }

    // MARK: - JSEngine DOM 缓存与运行时复用基准

    func testJSEngineDomCacheAndWarmReuseBenchmark() async throws {
        // 构造约 40KB HTML 页面，在单次 detail 中调用 40 次 pdfh（典型 drpy/JS 详情页模式）
        var rows = ""
        for i in 0..<400 {
            rows += "<div class=\"card\"><a href=\"/vod/\(i)\" title=\"片名\(i)\"><img src=\"https://img.test/\(i).jpg\"/><span>第\(i)集</span></a></div>"
        }
        let bigHTML = "<html><body><div id=\"list\">\(rows)</div></body></html>"
        let script = """
        function init(ext) {}
        function home(filter) { return JSON.stringify({ class: [], list: [] }); }
        function detail(ids) {
            var id = Array.isArray(ids) ? ids[0] : String(ids);
            var res = req("https://bench.local/page");
            var html = res.content;
            var last = "";
            for (var i = 0; i < 40; i++) {
                last = pdfh(html, "#list .card:eq(399) a&&title");
            }
            return JSON.stringify({ list: [{ vod_id: id, vod_name: last, vod_play_from: "线路", vod_play_url: "第1集$https://bench.local/1.m3u8" }] });
        }
        """
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("js-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = JSEngine(
            scriptLoader: { _ in
                JSScriptSource(code: script, baseURL: URL(string: "https://bench.local/spider.js"))
            },
            requestHandler: { _ in
                JSHTTPResponse(status: 200, headers: [:], body: Data(bigHTML.utf8))
            },
            localStoreDirectory: tempDir
        )
        let cfg = SourceConfig(
            id: UUID(), name: "BenchJS", kind: .quickJS,
            api: "https://bench.local/spider.js", ext: ""
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        let d1 = try await engine.detail(config: cfg, itemId: "1")
        let coldMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertEqual(d1.item.title, "片名399")

        let t1 = CFAbsoluteTimeGetCurrent()
        let d2 = try await engine.detail(config: cfg, itemId: "2")
        let warmMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0
        XCTAssertEqual(d2.item.title, "片名399")
        print("[BENCH] JSEngine 40x pdfh on 40KB HTML: cold=\(String(format: "%.1f", coldMs))ms warm=\(String(format: "%.1f", warmMs))ms")
    }

    // MARK: - 真实 OpenJDK Zero JVM 点火与 LazyDexClassLoader 实测

    func testRealOpenJDKZeroIgnitionAndLazyDexLoad() async throws {
        let runtime = NativeJvmRuntime()
        let bootStart = CFAbsoluteTimeGetCurrent()
        let pong: String
        do {
            pong = try await CspWorker.run(timeout: 30, stage: "Zero点火") {
                try runtime.ping()
            }
        } catch EngineError.notImplemented {
            // 降级构建（未接入 OpenJDK XCFramework）跳过
            return
        }
        let bootMs = (CFAbsoluteTimeGetCurrent() - bootStart) * 1000.0
        XCTAssertEqual(pong, "ok")
        XCTAssertNotNil(runtime.proxyPort())
        print("[BENCH] OpenJDK Zero JVM boot (8MB CodeCache) + ping = \(String(format: "%.1f", bootMs))ms")

        // 若本机存在仓内真实大包样本，实测 Zero 解释器下按需单类加载耗时（对比改造前 126s / 189s）
        let samplesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Vendor/csp-samples")
        let cases: [(name: String, jar: String, cls: String)] = [
            ("xiaosa", "xiaosa-spider.jar", "com.github.catvod.spider.Douban"),
            ("niuhu", "niuhu-spider.jar", "com.github.catvod.spider.Douban"),
        ]
        for item in cases {
            let srcJar = samplesDir.appendingPathComponent(item.jar)
            guard FileManager.default.fileExists(atPath: srcJar.path) else { continue }
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("zero-lazy-\(item.name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workDir) }
            let stagedJar = workDir.appendingPathComponent("spider.jar")
            try FileManager.default.copyItem(at: srcJar, to: stagedJar)

            let c0 = CFAbsoluteTimeGetCurrent()
            let h1 = try await CspWorker.run(timeout: 60, stage: "Zero冷启\(item.name)") {
                try runtime.createSpider(convertedJar: stagedJar, className: item.cls, ext: "")
            }
            let coldMs = (CFAbsoluteTimeGetCurrent() - c0) * 1000.0
            XCTAssertTrue(h1.hasPrefix("spider-"))
            try await CspWorker.run(timeout: 15, stage: "destroy") {
                runtime.destroySpider(handle: h1)
            }

            // 销毁后重新创建（触发重建 LazyDexClassLoader 并命中磁盘 .class 缓存）
            let w0 = CFAbsoluteTimeGetCurrent()
            let h2 = try await CspWorker.run(timeout: 30, stage: "Zero热启\(item.name)") {
                try runtime.createSpider(convertedJar: stagedJar, className: item.cls, ext: "")
            }
            let warmMs = (CFAbsoluteTimeGetCurrent() - w0) * 1000.0
            XCTAssertTrue(h2.hasPrefix("spider-"))
            try await CspWorker.run(timeout: 15, stage: "destroy") {
                runtime.destroySpider(handle: h2)
            }
            print("[BENCH] Zero JVM LazyDex \(item.name): cold=\(String(format: "%.0f", coldMs))ms warm=\(String(format: "%.0f", warmMs))ms")
        }
    }

    // MARK: - Python dlopen 懒加载 + python311.zip 裁剪完整性验证

    func testPythonLazyDlopenAndTrimmedZipStdlibImports() async throws {
        let script = """
        import json, ssl, hashlib, sqlite3, urllib.parse, base64, re, encodings
        import requests, bs4, certifi, charset_normalizer, idna, pyaes
        from base.spider import Spider

        class Spider(Spider):
            def init(self, extend=""): pass
            def homeContent(self, filter):
                ca_exists = bool(certifi.where())
                soup = bs4.BeautifulSoup("<div><b>BingTV</b></div>", "html.parser")
                return {
                    "class": [{"type_id": "1", "type_name": soup.b.text}],
                    "list": [{"vod_id": "py1", "vod_name": "CA:" + str(ca_exists) + ":" + hashlib.md5(b"ok").hexdigest()[:6]}]
                }
        """
        let tmpScript = FileManager.default.temporaryDirectory
            .appendingPathComponent("py-trim-\(UUID().uuidString).py")
        try Data(script.utf8).write(to: tmpScript)
        defer { try? FileManager.default.removeItem(at: tmpScript) }

        let t0 = CFAbsoluteTimeGetCurrent()
        let raw: String
        do {
            raw = try await PythonRuntime.shared.call(
                key: "perf-py-trim",
                scriptPath: tmpScript.path,
                ext: "",
                method: "home",
                args: [true],
                timeout: 20
            )
        } catch EngineError.notImplemented {
            return
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        let list = try XCTUnwrap(obj["list"] as? [[String: Any]])
        let name = list.first?["vod_name"] as? String ?? ""
        XCTAssertTrue(name.hasPrefix("CA:True:"), "Python 裁剪版标准库/certifi 异常：\(name)")
        print("[BENCH] Python dlopen + python311.zip + requests/bs4/ssl/certifi = \(String(format: "%.1f", elapsedMs))ms")
    }
}
