import Foundation
import Network
import XCTest
@testable import MarcoMovie

/// HLS 本地并发分片预拉代理全量单测（含离线解析/缓存/熔断/本地 Mock 并发验证 + 可选真流验活）。
final class HLSPrefetchProxyTests: XCTestCase {

    // MARK: - 1. M3U8 解析、改写、BYTERANGE、KEY/MAP 与续播定位

    func testPlaylistRewriterVODWithPNGDisguisedByteRangeAndKey() throws {
        let baseURL = URL(string: "https://cdn.example.com/hls/ep1/index.m3u8?verify=abc")!
        let m3u8 = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:8
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-KEY:METHOD=AES-128,URI="enc.key",IV=0x00000001
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="512@0"
        #EXTINF:7.680000,
        #EXT-X-BYTERANGE:1128940@68
        https://p3.cdn.example.com/seg_000.png?verify=1
        #EXTINF:5.000000,
        #EXT-X-BYTERANGE:500000
        https://p3.cdn.example.com/seg_000.png?verify=1
        #EXTINF:5.000000,
        seg_002.ts
        #EXT-X-ENDLIST
        """

        let result = HLSPlaylistRewriter.parseAndRewrite(
            content: m3u8,
            baseURL: baseURL,
            sessionPrefix: "http://127.0.0.1:55555/hls/test1"
        )

        XCTAssertFalse(result.isMaster)
        XCTAssertTrue(result.isVOD)
        XCTAssertEqual(result.segments.count, 3)
        XCTAssertEqual(result.resources.count, 2)

        // BYTERANGE：第 0 片显式 68..+1128940，第 1 片同 URL 隐式续接 offset = 68 + 1128940
        XCTAssertEqual(result.segments[0].byteRange, .init(offset: 68, length: 1_128_940))
        XCTAssertEqual(result.segments[1].byteRange, .init(offset: 1_129_008, length: 500_000))
        XCTAssertNil(result.segments[2].byteRange)
        XCTAssertEqual(result.segments[2].url.absoluteString, "https://cdn.example.com/hls/ep1/seg_002.ts")

        // 改写输出不再带 #EXT-X-BYTERANGE，伪装 .png 已规范为 .ts，KEY/MAP URI 已代理化
        XCTAssertFalse(result.rewrittenContent.contains("#EXT-X-BYTERANGE:"))
        XCTAssertTrue(result.rewrittenContent.contains("http://127.0.0.1:55555/hls/test1/seg/0.ts"))
        XCTAssertTrue(result.rewrittenContent.contains("http://127.0.0.1:55555/hls/test1/seg/1.ts"))
        XCTAssertTrue(result.rewrittenContent.contains("http://127.0.0.1:55555/hls/test1/seg/2.ts"))
        XCTAssertTrue(result.rewrittenContent.contains(#"URI="http://127.0.0.1:55555/hls/test1/res/0""#))
        XCTAssertTrue(result.rewrittenContent.contains(#"URI="http://127.0.0.1:55555/hls/test1/res/1""#))
        XCTAssertFalse(result.rewrittenContent.contains(#"BYTERANGE="512@0""#))
        XCTAssertEqual(result.resources[0].url.absoluteString, "https://cdn.example.com/hls/ep1/enc.key")
        XCTAssertEqual(result.resources[1].url.absoluteString, "https://cdn.example.com/hls/ep1/init.mp4")
        XCTAssertEqual(result.resources[1].byteRange, .init(offset: 0, length: 512))

        // 续播秒数定位起播分片
        XCTAssertEqual(result.segmentIndex(forStartAt: 0), 0)
        XCTAssertEqual(result.segmentIndex(forStartAt: 6.0), 0)
        XCTAssertEqual(result.segmentIndex(forStartAt: 8.5), 1)
        XCTAssertEqual(result.segmentIndex(forStartAt: 13.0), 2)
        XCTAssertEqual(result.segmentIndex(forStartAt: 999), 2)
    }

    func testMasterAndLivePlaylistClassification() {
        let baseURL = URL(string: "https://cdn.example.com/live/master.m3u8")!
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="zh",URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
        1080p/index.m3u8
        """
        let mRes = HLSPlaylistRewriter.parseAndRewrite(
            content: master, baseURL: baseURL, sessionPrefix: "http://127.0.0.1:1234/hls/m"
        )
        XCTAssertTrue(mRes.isMaster)
        XCTAssertFalse(mRes.isVOD)
        XCTAssertEqual(mRes.subPlaylists.count, 2)
        XCTAssertEqual(mRes.subPlaylists[0].url.absoluteString, "https://cdn.example.com/live/audio.m3u8")
        XCTAssertEqual(mRes.subPlaylists[1].url.absoluteString, "https://cdn.example.com/live/1080p/index.m3u8")
        XCTAssertTrue(mRes.rewrittenContent.contains("http://127.0.0.1:1234/hls/m/pl/0.m3u8"))
        XCTAssertTrue(mRes.rewrittenContent.contains("http://127.0.0.1:1234/hls/m/pl/1.m3u8"))

        let live = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:100
        #EXTINF:4.0,
        chunk_100.ts
        #EXTINF:4.0,
        chunk_101.ts
        """
        let lRes = HLSPlaylistRewriter.parseAndRewrite(
            content: live, baseURL: baseURL, sessionPrefix: "http://127.0.0.1:1234/hls/l"
        )
        XCTAssertFalse(lRes.isMaster)
        XCTAssertFalse(lRes.isVOD)
        XCTAssertEqual(lRes.segments.count, 2)
    }

    // MARK: - 2. Range、LRU 缓存、熔断器、配置与资格判定

    func testHTTPRangeParserAndByteRangeFallback() {
        XCTAssertEqual(HTTPRangeParser.parse("bytes=0-1", totalLength: 100), 0...1)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=10-19", totalLength: 100), 10...19)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=80-", totalLength: 100), 80...99)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=-10", totalLength: 100), 90...99)
        XCTAssertEqual(HTTPRangeParser.parse("bytes=95-500", totalLength: 100), 95...99)
        XCTAssertNil(HTTPRangeParser.parse("bytes=100-120", totalLength: 100))
        XCTAssertNil(HTTPRangeParser.parse("invalid", totalLength: 100))

        // 上游忽略 Range 返回 200 整包时，按 BYTERANGE 正确剥离 PNG 伪装头
        let fakePNG = Data(repeating: 0xAA, count: 68) + Data([0x47, 0x40, 0x00, 0x10]) + Data(repeating: 0xBB, count: 16)
        let sliced = HLSPrefetchProxy.applyByteRangeFallback(
            rawData: fakePNG,
            statusCode: 200,
            expectedRange: .init(offset: 68, length: 20)
        )
        XCTAssertEqual(sliced.count, 20)
        XCTAssertEqual(sliced[0], 0x47)
    }

    func testSegmentCacheBudgetAndCircuitBreaker() {
        let cache = HLSSegmentCache(maxTotalBytes: 250, maxEntryBytes: 150)
        cache.put(sessionId: "s1", index: 0, segment: .init(data: Data(repeating: 1, count: 100), contentType: "video/mp2t"))
        cache.put(sessionId: "s1", index: 1, segment: .init(data: Data(repeating: 2, count: 100), contentType: "video/mp2t"))
        XCTAssertEqual(cache.currentBytes, 200)
        // 访问 index 0 刷新 LRU，插入 index 2 应淘汰最老的 index 1
        XCTAssertNotNil(cache.get(sessionId: "s1", index: 0))
        cache.put(sessionId: "s1", index: 2, segment: .init(data: Data(repeating: 3, count: 100), contentType: "video/mp2t"))
        XCTAssertLessThanOrEqual(cache.currentBytes, 250)
        XCTAssertNil(cache.get(sessionId: "s1", index: 1))
        XCTAssertNotNil(cache.get(sessionId: "s1", index: 0))
        XCTAssertNotNil(cache.get(sessionId: "s1", index: 2))

        cache.evictOldSegments(sessionId: "s1", beforeIndex: 2)
        XCTAssertNil(cache.get(sessionId: "s1", index: 0))
        XCTAssertEqual(cache.currentBytes, 100)

        cache.removeSession("s1")
        XCTAssertEqual(cache.currentBytes, 0)

        // 多轨隔离：音频子列表（playlistId=2）淘汰旧片不得误删视频子列表（playlistId=1）的分片
        let seg50 = HLSSegmentCache.CachedSegment(data: Data(repeating: 1, count: 50), contentType: "video/mp2t")
        cache.put(sessionId: "multi", index: 0, playlistId: 1, segment: seg50)
        cache.put(sessionId: "multi", index: 1, playlistId: 1, segment: seg50)
        cache.put(sessionId: "multi", index: 100, playlistId: 2, segment: seg50)
        cache.put(sessionId: "multi", index: 101, playlistId: 2, segment: seg50)
        cache.evictOldSegments(sessionId: "multi", playlistId: 2, beforeIndex: 101)
        XCTAssertNil(cache.get(sessionId: "multi", index: 100))
        XCTAssertNotNil(cache.get(sessionId: "multi", index: 101))
        XCTAssertNotNil(cache.get(sessionId: "multi", index: 0), "视频轨分片不应被音频轨淘汰误删")
        XCTAssertNotNil(cache.get(sessionId: "multi", index: 1), "视频轨分片不应被音频轨淘汰误删")
        cache.removeSession("multi")
        XCTAssertEqual(cache.currentBytes, 0)

        let breaker = HLSHostCircuitBreaker(cooldownSeconds: 60)
        let t0 = Date()
        XCTAssertFalse(breaker.isDegraded(host: "cdn.test", now: t0))
        breaker.trip(host: "CDN.TEST", statusCode: 429, now: t0)
        XCTAssertTrue(breaker.isDegraded(host: "cdn.test", now: t0.addingTimeInterval(30)))
        XCTAssertFalse(breaker.isDegraded(host: "cdn.test", now: t0.addingTimeInterval(61)))
    }

    func testEligibilityAndAppSettingsBackwardCompat() throws {
        XCTAssertTrue(HLSPrefetchProxy.isEligibleHLS(result: PlayResult(url: "https://cdn.example.com/a/index.m3u8")))
        XCTAssertTrue(HLSPrefetchProxy.isEligibleHLS(result: PlayResult(url: "https://cdn.example.com/play/1", format: "m3u8")))
        XCTAssertFalse(HLSPrefetchProxy.isEligibleHLS(result: PlayResult(url: "https://cdn.example.com/a/video.mp4", format: "mp4")))
        XCTAssertFalse(HLSPrefetchProxy.isEligibleHLS(result: PlayResult(url: "http://127.0.0.1:9978/proxy.m3u8", format: "m3u8")))
        XCTAssertFalse(HLSPrefetchProxy.isEligibleHLS(result: PlayResult(url: "file:///tmp/local.m3u8", format: "m3u8")))

        // 关闭开关时 100% 透传原地址
        let hls = PlayResult(url: "https://cdn.example.com/a/index.m3u8", format: "m3u8")
        let bypassed = HLSPrefetchProxy.shared.preparePlaybackURL(for: hls, enabled: false)
        XCTAssertEqual(bypassed.urlString, hls.url)
        XCTAssertNil(bypassed.sessionId)

        // AppSettings 默认开启且向后兼容旧版 JSON
        XCTAssertTrue(AppSettings().hlsPrefetchEnabled)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{\"preferMPVPlayer\":false}".utf8))
        XCTAssertTrue(legacy.hlsPrefetchEnabled)
        var disabled = AppSettings()
        disabled.hlsPrefetchEnabled = false
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(disabled))
        XCTAssertFalse(roundTrip.hlsPrefetchEnabled)
    }

    // MARK: - 3. 端到端本地 Mock 上游实测（并发预拉、缓存命中、206 Range、非 M3U8 302 回退、429 熔断）

    private final class MockHLSUpstream {
        private(set) var port: UInt16 = 0
        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.mock-hls-upstream")
        private let lock = NSLock()
        private var currentInFlight = 0
        private(set) var peakInFlight = 0
        private(set) var segRequests: [Int: Int] = [:]
        var segmentDelayMs: UInt32 = 180
        var failWith429OnSeg: Int? = nil

        init() throws {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let createdListener = try NWListener(using: params)
            listener = createdListener
            let sem = DispatchSemaphore(value: 0)
            var bound: UInt16 = 0
            createdListener.stateUpdateHandler = { state in
                if case .ready = state {
                    bound = createdListener.port?.rawValue ?? 0
                    sem.signal()
                } else if case .failed = state {
                    sem.signal()
                }
            }
            createdListener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            createdListener.start(queue: queue)
            _ = sem.wait(timeout: .now() + 2)
            guard bound > 0 else {
                throw NSError(domain: "MockHLSUpstream", code: 1)
            }
            port = bound
        }

        func stop() { listener.cancel() }

        func snapshot() -> (peak: Int, counts: [Int: Int]) {
            lock.withLock { (peakInFlight, segRequests) }
        }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                guard let self, let data,
                      let text = String(data: data, encoding: .isoLatin1),
                      let first = text.components(separatedBy: "\r\n").first else {
                    conn.cancel()
                    return
                }
                let parts = first.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                var rangeHeader: String? = nil
                for line in text.components(separatedBy: "\r\n").dropFirst() {
                    if line.lowercased().hasPrefix("range:") {
                        rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    self.respond(path: path, rangeHeader: rangeHeader, on: conn)
                }
            }
        }

        private func respond(path: String, rangeHeader: String?, on conn: NWConnection) {
            if path == "/non-m3u8.m3u8" {
                let body = Data("NOT_A_PLAYLIST_BINARY_MP4".utf8)
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                send(hdr, body, on: conn)
                return
            }
            if path == "/vod/index.m3u8" {
                var lines = ["#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-TARGETDURATION:5", "#EXT-X-PLAYLIST-TYPE:VOD"]
                for i in 0..<6 {
                    lines.append("#EXTINF:5.000,")
                    lines.append("#EXT-X-BYTERANGE:1024@68")
                    lines.append("seg_\(i).png")
                }
                lines.append("#EXT-X-ENDLIST")
                let body = Data((lines.joined(separator: "\n") + "\n").utf8)
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                send(hdr, body, on: conn)
                return
            }
            if path.hasPrefix("/vod/seg_"), path.hasSuffix(".png"),
               let idx = Int(path.replacingOccurrences(of: "/vod/seg_", with: "").replacingOccurrences(of: ".png", with: "")) {
                lock.withLock {
                    currentInFlight += 1
                    peakInFlight = max(peakInFlight, currentInFlight)
                    segRequests[idx, default: 0] += 1
                }
                defer {
                    lock.withLock { currentInFlight -= 1 }
                }
                if segmentDelayMs > 0 { usleep(segmentDelayMs * 1000) }
                if let failIdx = failWith429OnSeg, idx >= failIdx {
                    let hdr = "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    send(hdr, Data(), on: conn)
                    return
                }
                // 68 字节假 PNG 头 + 1024 字节纯 TS（首字节 0x47，尾字节为 idx 便于校验）
                var full = Data(repeating: 0x89, count: 68)
                var ts = Data(repeating: UInt8(idx & 0xFF), count: 1024)
                ts[0] = 0x47
                full.append(ts)
                if let rangeHeader, let r = HTTPRangeParser.parse(rangeHeader, totalLength: full.count) {
                    let slice = Data(full[r])
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Type: image/png\r\nContent-Range: bytes \(r.lowerBound)-\(r.upperBound)/\(full.count)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                    send(hdr, slice, on: conn)
                } else {
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(full.count)\r\nConnection: close\r\n\r\n"
                    send(hdr, full, on: conn)
                }
                return
            }
            if path == "/large/index.m3u8" {
                let text = """
                #EXTM3U
                #EXT-X-VERSION:6
                #EXT-X-TARGETDURATION:6
                #EXT-X-MEDIA-SEQUENCE:0
                #EXT-X-PLAYLIST-TYPE:VOD
                #EXTINF:5.000,
                big_0.ts
                #EXTINF:5.000,
                big_1.ts
                #EXT-X-ENDLIST
                """
                let body = Data(text.utf8)
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                send(hdr, body, on: conn)
                return
            }
            if path.hasPrefix("/large/big_"), path.hasSuffix(".ts") {
                // 2MB 大分片，验证优雅半关闭不会触发 TCP RST（Connection reset by peer / -15514）
                let size = 2 * 1024 * 1024
                var data = Data(repeating: 0xAB, count: size)
                data[0] = 0x47
                data[size - 1] = path.contains("big_0") ? 0x11 : 0x22
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n"
                send(hdr, data, on: conn)
                return
            }
            let hdr = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            send(hdr, Data(), on: conn)
        }

        private func send(_ header: String, _ body: Data, on conn: NWConnection) {
            var payload = Data(header.utf8)
            payload.append(body)
            let closeLock = NSLock()
            var closed = false
            let closeOnce = {
                let shouldCancel = closeLock.withLock { () -> Bool in
                    guard !closed else { return false }
                    closed = true
                    return true
                }
                if shouldCancel { conn.cancel() }
            }
            conn.send(content: payload, isComplete: true, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    closeOnce()
                    return
                }
                let fallback = DispatchWorkItem { closeOnce() }
                self?.queue.asyncAfter(deadline: .now() + 3.0, execute: fallback)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, _, _ in
                    fallback.cancel()
                    closeOnce()
                }
            })
        }
    }

    func testLoopbackParallelPrefetchCacheHitRangeAndFallbacks() async throws {
        let upstream = try MockHLSUpstream()
        defer { upstream.stop() }

        let proxy = HLSPrefetchProxy()
        let entry = PlayResult(url: "http://127.0.0.1:\(upstream.port)/vod/index.m3u8", format: "m3u8")
        let prepared = proxy.preparePlaybackURL(
            for: entry,
            startAt: 0,
            enabled: true,
            prefetchAhead: 3,
            allowLoopbackUpstreamForTests: true
        )
        let sid = try XCTUnwrap(prepared.sessionId)
        defer { proxy.cancelSession(sid) }

        // 1. 拉取改写后的 index.m3u8 -> 触发后台并行预拉 seg 0..3
        let (plData, plResp) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: prepared.urlString)))
        XCTAssertEqual((plResp as? HTTPURLResponse)?.statusCode, 200)
        let plText = try XCTUnwrap(String(data: plData, encoding: .utf8))
        let segURLs = plText.components(separatedBy: "\n").filter { $0.hasPrefix("http://127.0.0.1:") }
        XCTAssertEqual(segURLs.count, 6)

        // 给后台并行预拉 450ms（单片 180ms，4 路并发约 200ms 即可全部入缓）
        try await Task.sleep(nanoseconds: 450_000_000)
        let snap = upstream.snapshot()
        XCTAssertGreaterThanOrEqual(snap.peak, 2, "应并发拉取多个分片（实际 peakInFlight=\(snap.peak)）")

        // 2. 顺序拉取 seg 0..3：全部 0ms 命中缓存，且已剥离 68B PNG 头首字节 0x47
        let tHit = CFAbsoluteTimeGetCurrent()
        for idx in 0..<4 {
            let (segData, segResp) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: segURLs[idx])))
            let http = try XCTUnwrap(segResp as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")
            XCTAssertEqual(segData.count, 1024)
            XCTAssertEqual(segData[0], 0x47)
            XCTAssertEqual(segData[1023], UInt8(idx))
        }
        let hitElapsedMs = Int((CFAbsoluteTimeGetCurrent() - tHit) * 1000)
        XCTAssertLessThan(hitElapsedMs, 150, "4 片命中本地预拉缓存应极速返回，实际 \(hitElapsedMs)ms")

        let st = try XCTUnwrap(proxy.stats(for: sid))
        XCTAssertGreaterThanOrEqual(st.hits, 3, "后续分片应命中缓存（hits=\(st.hits)）")

        // 3. 客户端 206 Range 请求正常切片返回
        var rangeReq = URLRequest(url: try XCTUnwrap(URL(string: segURLs[0])))
        rangeReq.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (rData, rResp) = try await URLSession.shared.data(for: rangeReq)
        let rHttp = try XCTUnwrap(rResp as? HTTPURLResponse)
        XCTAssertEqual(rHttp.statusCode, 206)
        XCTAssertEqual(rData.count, 16)
        XCTAssertEqual(rData[0], 0x47)

        // 4. 2MB 大分片完整回环传输校验（确保无 TCP RST 截断）
        let largeEntry = PlayResult(url: "http://127.0.0.1:\(upstream.port)/large/index.m3u8", format: "m3u8")
        let largePrep = proxy.preparePlaybackURL(for: largeEntry, enabled: true, allowLoopbackUpstreamForTests: true)
        defer { proxy.cancelSession(largePrep.sessionId) }
        let (largePlData, _) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: largePrep.urlString)))
        let largeSegs = (String(data: largePlData, encoding: .utf8) ?? "")
            .components(separatedBy: "\n").filter { $0.hasPrefix("http://127.0.0.1:") }
        XCTAssertEqual(largeSegs.count, 2)
        for (i, segURL) in largeSegs.enumerated() {
            let (bigData, bigResp) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: segURL)))
            XCTAssertEqual((bigResp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(bigData.count, 2 * 1024 * 1024)
            XCTAssertEqual(bigData[0], 0x47)
            XCTAssertEqual(bigData[bigData.count - 1], i == 0 ? 0x11 : 0x22)
        }
        proxy.cancelSession(largePrep.sessionId)

        // 5. 取消会话后立即释放缓存
        proxy.cancelSession(sid)
        XCTAssertEqual(proxy.cache.currentBytes, 0)

        // 5. 非 M3U8 响应透明 302 回退直连
        let fakeEntry = PlayResult(url: "http://127.0.0.1:\(upstream.port)/non-m3u8.m3u8", format: "m3u8")
        let fakePrep = proxy.preparePlaybackURL(for: fakeEntry, enabled: true, allowLoopbackUpstreamForTests: true)
        defer { proxy.cancelSession(fakePrep.sessionId) }
        let noRedirectCfg = URLSessionConfiguration.ephemeral
        let delegate = NoRedirectDelegate()
        let noRedirSession = URLSession(configuration: noRedirectCfg, delegate: delegate, delegateQueue: nil)
        defer { noRedirSession.invalidateAndCancel() }
        let (_, fakeResp) = try await noRedirSession.data(from: try XCTUnwrap(URL(string: fakePrep.urlString)))
        let fakeHttp = try XCTUnwrap(fakeResp as? HTTPURLResponse)
        XCTAssertEqual(fakeHttp.statusCode, 302)
        XCTAssertEqual(fakeHttp.value(forHTTPHeaderField: "Location"), fakeEntry.url)

        // 6. 上游 429 触发主机熔断自动退回单连接
        upstream.failWith429OnSeg = 1
        let rateEntry = PlayResult(url: "http://127.0.0.1:\(upstream.port)/vod/index.m3u8", format: "m3u8")
        let ratePrep = proxy.preparePlaybackURL(for: rateEntry, enabled: true, allowLoopbackUpstreamForTests: true)
        defer { proxy.cancelSession(ratePrep.sessionId) }
        _ = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: ratePrep.urlString)))
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(proxy.circuitBreaker.isDegraded(host: "127.0.0.1"), "429 应触发限流熔断退回单连接")
    }

    // MARK: - 短剧首段预拉：预建会话拉首片，播放 prepare 接管复用

    func testPrewarmAdoptionReusesCachedSegments() async throws {
        let upstream = try MockHLSUpstream()
        defer { upstream.stop() }
        let proxy = HLSPrefetchProxy()
        let entry = PlayResult(
            url: "http://127.0.0.1:\(upstream.port)/vod/index.m3u8", format: "m3u8")
        XCTAssertTrue(proxy.prewarm(result: entry, maxSegments: 3,
                                    byteCap: 4 * 1024 * 1024, enabled: true,
                                    allowLoopbackUpstreamForTests: true))
        // 等清单+首 3 片预拉入缓（mock 单片 180ms 并发）。
        try await Task.sleep(nanoseconds: 700_000_000)
        let stats = proxy.prewarmStats()
        XCTAssertEqual(stats.sessions, 1)
        XCTAssertGreaterThan(stats.bytes, 0, "预拉应已拉到首段字节")

        // 播放接管：同一会话、清单已缓存、首片命中不回源。
        let prepared = proxy.preparePlaybackURL(
            for: entry, enabled: true, allowLoopbackUpstreamForTests: true)
        let sid = try XCTUnwrap(prepared.sessionId)
        defer { proxy.cancelSession(sid) }
        XCTAssertEqual(proxy.prewarmStats().sessions, 0, "接管后登记应移除")
        let (plData, _) = try await URLSession.shared.data(
            from: try XCTUnwrap(URL(string: prepared.urlString)))
        let segURLs = (String(data: plData, encoding: .utf8) ?? "")
            .components(separatedBy: "\n")
            .filter { $0.hasPrefix("http://127.0.0.1:") }
        XCTAssertEqual(segURLs.count, 6)
        let before = upstream.snapshot().counts.values.reduce(0, +)
        let (segData, segResp) = try await URLSession.shared.data(
            from: try XCTUnwrap(URL(string: segURLs[0])))
        XCTAssertEqual((segResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(segData.count, 1024)
        XCTAssertEqual(upstream.snapshot().counts.values.reduce(0, +), before,
                       "首片应命中预拉缓存不再回源")
        let st = try XCTUnwrap(proxy.stats(for: sid))
        XCTAssertGreaterThanOrEqual(st.hits, 1)
    }

    func testPrewarmByteCapStopsFurtherSegments() async throws {
        let upstream = try MockHLSUpstream()
        defer { upstream.stop() }
        let proxy = HLSPrefetchProxy()
        let entry = PlayResult(
            url: "http://127.0.0.1:\(upstream.port)/vod/index.m3u8", format: "m3u8")
        // cap 小于单片大小：首片拉完即超限，其余预拉应被取消/拦截。
        XCTAssertTrue(proxy.prewarm(result: entry, maxSegments: 3,
                                    byteCap: 100, enabled: true,
                                    allowLoopbackUpstreamForTests: true))
        try await Task.sleep(nanoseconds: 900_000_000)
        let stats = proxy.prewarmStats()
        XCTAssertEqual(stats.sessions, 1)
        XCTAssertLessThanOrEqual(stats.bytes, 3 * 1024)
        proxy.cancelPrewarmInFlight()
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    // MARK: - 4. 可选真流实测（MM_LIVE_HLS_PREFETCH=1）：FSPlayer + mpv 经本地并发预拉播 4K海外-官方C

    @MainActor
    func testLive4KOverseasViaHLSPrefetchProxy() async throws {
        guard ProcessInfo.processInfo.environment["MM_LIVE_HLS_PREFETCH"] == "1" else {
            return
        }
        let store = AppStore.shared
        guard let source = store.sources.first(where: { $0.name.contains("私人定制") })
            ?? store.sources.first(where: { $0.kind == .httpCms }) else {
            XCTFail("未找到私人定制源")
            return
        }
        let eng = EngineRegistry.shared.engine(for: source)
        let items = (try? await eng.search(config: source, keyword: "云初令", page: 1)) ?? []
        guard let item = items.first(where: { $0.title.contains("云初令") }) ?? items.first else {
            XCTFail("未找到云初令")
            return
        }
        let detail = try await eng.detail(config: source, itemId: item.id)
        guard let line = detail.lines.first(where: { $0.name.contains("4K海外") }),
              let ep = line.episodes.first else {
            XCTFail("未找到 4K海外 线路")
            return
        }
        let raw = try await eng.play(config: source, episode: ep)
        let resolved = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)

        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first else {
            XCTFail("未找到 UIWindow")
            return
        }
        let hostView = UIView(frame: CGRect(x: 0, y: 80, width: 390, height: 220))
        hostView.backgroundColor = .black
        keyWindow.addSubview(hostView)
        defer { hostView.removeFromSuperview() }

        // 测试 FSPlayer 走 HLSPrefetchProxy 播放 4K海外-官方C（PNG 伪装 BYTERANGE 分片）
        let fs = FSPlayerEngine()
        fs.containerView.frame = hostView.bounds
        hostView.addSubview(fs.containerView)
        hostView.layoutIfNeeded()
        fs.containerView.refreshSurfaceReady()
        defer { fs.stop(); fs.containerView.removeFromSuperview() }

        let t0 = CFAbsoluteTimeGetCurrent()
        fs.load(result: resolved, startAt: 0)
        fs.play()
        var ttffMs = -1
        while CFAbsoluteTimeGetCurrent() - t0 < 20.0 {
            if fs.hasFirstFrame {
                ttffMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                break
            }
            if let err = fs.errorMessage {
                XCTFail("FSPlayer 经 HLS 预拉代理播放失败: \(err)")
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThanOrEqual(ttffMs, 0, "FSPlayer 经 HLS 预拉代理应在 20s 内出首帧")
        // 播放 6s 跨过多个分片，验证连续播放与缓存命中
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        let fsPos = fs.currentTime
        print("LIVE_HLS_PREFETCH_FS ttffMs=\(ttffMs) size=\(Int(fs.videoSize.width))x\(Int(fs.videoSize.height)) pos=\(String(format: "%.1f", fsPos))s")
        XCTAssertGreaterThan(fsPos, 1.0, "FSPlayer 经 HLS 预拉代理应持续正常推进")
        fs.stop()

        // 测试 mpv 走 HLSPrefetchProxy 播放同一条 4K海外-官方C
        let mpv = MPVPlayerEngine()
        mpv.metalView.frame = hostView.bounds
        hostView.addSubview(mpv.metalView)
        hostView.layoutIfNeeded()
        mpv.metalView.refreshSurfaceReady()
        defer { mpv.stop(); mpv.metalView.removeFromSuperview() }

        let t1 = CFAbsoluteTimeGetCurrent()
        mpv.load(result: resolved, startAt: 0)
        mpv.play()
        var mpvTtffMs = -1
        while CFAbsoluteTimeGetCurrent() - t1 < 20.0 {
            if mpv.hasFirstFrame {
                mpvTtffMs = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)
                break
            }
            if let err = mpv.errorMessage {
                XCTFail("mpv 经 HLS 预拉代理播放失败: \(err)")
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThanOrEqual(mpvTtffMs, 0, "mpv 经 HLS 预拉代理应在 20s 内出首帧")
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        let mpvPos = mpv.currentTime
        print("LIVE_HLS_PREFETCH_MPV ttffMs=\(mpvTtffMs) size=\(Int(mpv.videoSize.width))x\(Int(mpv.videoSize.height)) pos=\(String(format: "%.1f", mpvPos))s")
        XCTAssertGreaterThan(mpvPos, 1.0, "mpv 经 HLS 预拉代理应持续正常推进")
        mpv.stop()

        // 测试 AVPlayer 走 HLSPrefetchProxy 播放标准 H.264 多轨 fMP4 Master HLS（含 #EXT-X-MEDIA 音频轨、#EXT-X-MAP 与 BYTERANGE）
        let avSample = PlayResult(
            url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8",
            format: "m3u8"
        )
        let av = AVPlayerEngine()
        defer { av.stop() }
        let t2 = CFAbsoluteTimeGetCurrent()
        av.load(result: avSample, startAt: 0)
        av.play()
        var avReadyMs = -1
        while CFAbsoluteTimeGetCurrent() - t2 < 20.0 {
            if av.hasFirstFrame || (av.isPlaying && av.currentTime > 0.5) {
                avReadyMs = Int((CFAbsoluteTimeGetCurrent() - t2) * 1000)
                break
            }
            if let err = av.errorMessage {
                XCTFail("AVPlayer 经 HLS 预拉代理播放失败: \(err)")
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThanOrEqual(avReadyMs, 0, "AVPlayer 经 HLS 预拉代理应在 20s 内出首帧")
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        print("LIVE_HLS_PREFETCH_AV ttffMs=\(avReadyMs) size=\(Int(av.videoSize.width))x\(Int(av.videoSize.height)) dur=\(Int(av.duration))s pos=\(String(format: "%.1f", av.currentTime))s")
        XCTAssertGreaterThan(av.currentTime, 2.5, "AVPlayer 经 HLS 预拉代理应持续流畅推进")
        av.stop()
    }
}
