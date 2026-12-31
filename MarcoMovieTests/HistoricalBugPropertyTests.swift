import XCTest
@testable import MarcoMovie

/// 历史缺陷与隐式不变量的属性测试套件（零第三方依赖、确定性 SplitMix64 种子）。
///
/// 覆盖 `docs/lessons.md` 全部纯逻辑回归类别 + 形式化校验提取的 19 条不变量（INV-01…INV-19）。
/// 每条测试固定种子，失败即打印种子与反例输入，保证 100% 可复现。
final class HistoricalBugPropertyTests: XCTestCase {

    // MARK: - 确定性伪随机发生器（SplitMix64）

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound) + 1
            return range.lowerBound + Int(nextUInt64() % span)
        }

        mutating func nextInt64(in range: ClosedRange<Int64>) -> Int64 {
            let span = UInt64(bitPattern: range.upperBound &- range.lowerBound) &+ 1
            return range.lowerBound &+ Int64(bitPattern: nextUInt64() % span)
        }

        mutating func nextBool(trueProbability: Double = 0.5) -> Bool {
            nextUnitDouble() < trueProbability
        }

        mutating func nextUnitDouble() -> Double {
            Double(nextUInt64() >> 11) / Double(UInt64(1) << 53)
        }

        mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
            range.lowerBound + nextUnitDouble() * (range.upperBound - range.lowerBound)
        }

        mutating func pick<T>(_ elements: [T]) -> T {
            elements[nextInt(in: 0...(elements.count - 1))]
        }
    }

    private func forAll(seed: UInt64, iterations: Int = 300,
                        _ body: (inout SplitMix64, Int) -> Void) {
        var rng = SplitMix64(seed: seed)
        for i in 0..<iterations {
            body(&rng, i)
        }
    }

    // MARK: - 1. 看门狗：有流量永不误杀、真卡死必收敛（lessons 2026-12-27/31, INV-14）

    func testProperty_WatchdogProgressAndStallConvergence() {
        forAll(seed: 0x14_0001, iterations: 600) { rng, iter in
            let waited = rng.nextDouble(in: 0...120)
            let budget = rng.pick([7.0, 8.0, 14.0, 15.0, 18.0])
            let allowSwitch = rng.nextBool()
            let hasFirstFrame = rng.nextBool()
            let wantsToPlay = rng.nextBool()
            let otherFailed = rng.nextBool()
            let useCNP = rng.nextBool()
            let cnp: Double? = useCNP ? rng.nextDouble(in: 0...120) : nil
            let speed = rng.nextBool(trueProbability: 0.4)
                ? rng.nextDouble(in: 10_241...30_000_000)
                : rng.nextDouble(in: 0...10_240)

            let action = PlaybackSignals.watchdogAction(
                waited: waited,
                budget: budget,
                allowAutoSwitch: allowSwitch,
                hasFirstFrame: hasFirstFrame,
                wantsToPlay: wantsToPlay,
                otherEngineKnownFailed: otherFailed,
                continuousNoProgress: cnp,
                downloadSpeed: speed
            )

            // 不变量 A：已出画 / 暂停 / 有活跃字节流（>10KB/s）绝不切引擎或报错
            if hasFirstFrame || !wantsToPlay || speed > PlaybackSignals.progressSpeedThreshold {
                XCTAssertEqual(action, .wait, "iter=\(iter) active/paused/firstFrame must wait")
                return
            }
            // 不变量 B：连续无进展超过预算必终止（绝不无限转圈）
            let effective = cnp ?? waited
            if effective >= budget {
                let expected: PlaybackSignals.WatchdogAction = (allowSwitch && !otherFailed)
                    ? .switchEngine : .timeoutError
                XCTAssertEqual(action, expected, "iter=\(iter) stalled must converge")
            } else {
                XCTAssertEqual(action, .wait, "iter=\(iter) under budget must wait")
            }
            // 不变量 C：另一引擎已知失败时永不乒乓切回
            if otherFailed {
                XCTAssertNotEqual(action, .switchEngine, "iter=\(iter) must not ping-pong")
            }
        }
    }

    // MARK: - 2. 双引擎路由：AV 不支持容器绝不自动落 AV（lessons 2026-12-23/31）

    func testProperty_DualEngineRoutingNeverFallsBackUnsupportedToAV() {
        let unsupportedExts = ["mkv", "flv", "avi", "ts", "m2ts", "webm", "rmvb"]
        let unsupportedHints = ["4K.REMUX", "movie.mkv", "TrueHD.7.1", "DTS-HD.MA"]
        let hlsFormats: [String?] = ["m3u8", "hls", nil]

        forAll(seed: 0x02_0002, iterations: 250) { rng, iter in
            let useExt = rng.nextBool()
            let ext = rng.pick(unsupportedExts)
            let hint = useExt ? "" : rng.pick(unsupportedHints)
            let url = useExt ? "https://cdn.example.invalid/video.\(ext)"
                             : "https://cdn.example.invalid/stream"
            let result = PlayResult(url: url, headers: [:], format: useExt ? ext : nil)

            let support = PlayerEngineSelection.avPlayerSupport(for: result, titleHint: hint)
            if case .unsupported = support {
                // OK
            } else {
                XCTFail("iter=\(iter) expected .unsupported for url=\(url) hint=\(hint)")
            }

            // mpv 失败对 AV 不支持容器绝不兜底到 AVPlayer（返回自身走报错/换线）
            XCTAssertEqual(
                PlayerEngineSelection.fallbackKind(from: .mpv, for: result, titleHint: hint),
                .mpv,
                "iter=\(iter) mpv must never fall back to AV on unsupported container"
            )
            if PlayerEngineSelection.isMPVAvailable {
                XCTAssertEqual(
                    PlayerEngineSelection.preferredKind(for: result, preferMPV: false, titleHint: hint),
                    .mpv,
                    "iter=\(iter) preferredKind must pick mpv for unsupported container"
                )
            }

            // HLS（非 netdisk UA）保持 AV 优先
            let hlsFmt = rng.pick(hlsFormats)
            let hlsResult = PlayResult(url: "https://cdn.example.invalid/live.m3u8",
                                       headers: [:], format: hlsFmt)
            XCTAssertEqual(PlayerEngineSelection.avPlayerSupport(for: hlsResult), .supported)
        }
    }

    // MARK: - 3. 网盘连接数自适应：上下界 + 突发限流合并窗（lessons 2026-12-27/31, INV-13）

    func testProperty_CloudAdaptiveConnectionsBoundsAndBurstCoalescing() {
        forAll(seed: 0x13_0003, iterations: 200) { rng, iter in
            let initial = rng.nextInt(in: -4...32)
            var state = CloudAdaptiveConnections(current: initial)
            XCTAssertGreaterThanOrEqual(state.current, 1, "iter=\(iter)")

            var now = 0.0
            for _ in 0..<50 {
                let dt = rng.pick([0.0, 0.05, 0.25, 0.79, 0.8, 1.0, 20.0, 30.0])
                now += dt
                let cap = rng.nextInt(in: 1...24)
                if rng.nextBool(trueProbability: 0.55) {
                    _ = state.recordSuccess(now: now, cap: cap)
                    XCTAssertGreaterThanOrEqual(state.current, 1, "iter=\(iter)")
                    XCTAssertLessThanOrEqual(state.current, cap, "iter=\(iter)")
                } else {
                    let before = state.current
                    let res = state.recordThrottle(now: now)
                    XCTAssertEqual(res.current, state.current, "iter=\(iter)")
                    XCTAssertLessThanOrEqual(state.current, before, "iter=\(iter) throttle cannot raise")
                    if before >= CloudAdaptiveConnections.floor {
                        XCTAssertGreaterThanOrEqual(state.current, CloudAdaptiveConnections.floor, "iter=\(iter)")
                    }
                }
            }

            // 同一 0.8s 突发窗内 20 路并发 429 只减半一次、不触发整会话降级
            var burst = CloudAdaptiveConnections(current: 16)
            for k in 0..<20 {
                let r = burst.recordThrottle(now: 100.0 + Double(k) * 0.03)
                XCTAssertEqual(r.current, 8, "iter=\(iter) burst k=\(k) must halve once")
                XCTAssertFalse(r.shouldDegrade, "iter=\(iter) single burst must not degrade session")
            }
        }
    }

    // MARK: - 4. ByteRangeSpec & CloudChunkPlanner：边界、空文件与 Int64 溢出免疫（INV-06）

    func testProperty_ByteRangeAndChunkPlannerBoundsAndOverflowSafety() {
        // 空文件（totalSize <= 0）任何 Range 都必须返回 nil
        for header in ["bytes=0-0", "bytes=0-10", "bytes=0-", "bytes=-5", "bytes=1-2"] {
            XCTAssertNil(ByteRangeSpec.parse(header: header, totalSize: 0))
            XCTAssertNil(ByteRangeSpec.parse(header: header, totalSize: -1))
        }
        // Int64.max 极端区间不溢出崩溃
        let maxRange = ByteRangeSpec(start: 0, end: Int64.max)
        XCTAssertEqual(maxRange.length, Int64.max)
        let mergedMax = ByteRangeSpec.merge([
            ByteRangeSpec(start: 0, end: Int64.max),
            ByteRangeSpec(start: 10, end: 20),
        ])
        XCTAssertEqual(mergedMax, [ByteRangeSpec(start: 0, end: Int64.max)])
        XCTAssertNil(CloudChunkPlanner.chunkRange(index: Int.max, chunkBytes: 1024, totalSize: 10_000))
        XCTAssertEqual(CloudChunkPlanner.chunksCovering(ByteRangeSpec(start: -10, end: -1), chunkBytes: 1024), [])
        let nearMaxPlan = CloudChunkPlanner.plan(
            totalSize: Int64.max,
            chunkBytes: 1024 * 1024,
            playheadOffset: Int64.max - 512,
            windowBytes: 32 * 1024 * 1024,
            cached: [], inFlight: [], limit: 4
        )
        XCTAssertLessThanOrEqual(nearMaxPlan.count, 4)

        forAll(seed: 0x06_0004, iterations: 400) { rng, iter in
            let total = rng.nextInt64(in: 1...10_000_000)
            let chunkBytes: Int64 = rng.pick([512, 4096, 65_536, 2 * 1024 * 1024])
            let a = rng.nextInt64(in: 0...(total * 2))
            let b = rng.nextInt64(in: 0...(total * 2))
            if let parsed = ByteRangeSpec.parse(header: "bytes=\(a)-\(b)", totalSize: total) {
                XCTAssertGreaterThanOrEqual(parsed.start, 0, "iter=\(iter)")
                XCTAssertLessThanOrEqual(parsed.start, parsed.end, "iter=\(iter)")
                XCTAssertLessThan(parsed.end, total, "iter=\(iter)")
                XCTAssertEqual(parsed.length, parsed.end - parsed.start + 1, "iter=\(iter)")
                // 分片覆盖区间完全包含请求范围
                let chunks = CloudChunkPlanner.chunksCovering(parsed, chunkBytes: chunkBytes)
                XCTAssertFalse(chunks.isEmpty, "iter=\(iter)")
                let firstRange = CloudChunkPlanner.chunkRange(index: chunks.first!, chunkBytes: chunkBytes, totalSize: total)!
                let lastRange = CloudChunkPlanner.chunkRange(index: chunks.last!, chunkBytes: chunkBytes, totalSize: total)!
                XCTAssertLessThanOrEqual(firstRange.start, parsed.start, "iter=\(iter)")
                XCTAssertGreaterThanOrEqual(lastRange.end, parsed.end, "iter=\(iter)")
            }
            // merge 幂等且输出严格递增不相交、不相邻
            var specs: [ByteRangeSpec] = []
            for _ in 0..<rng.nextInt(in: 0...8) {
                let s = rng.nextInt64(in: 0...500)
                let e = rng.nextInt64(in: s...(s + 200))
                specs.append(ByteRangeSpec(start: s, end: e))
            }
            let merged = ByteRangeSpec.merge(specs)
            XCTAssertEqual(ByteRangeSpec.merge(merged), merged, "iter=\(iter) merge idempotence")
            if merged.count > 1 {
                for idx in 1..<merged.count {
                    XCTAssertGreaterThan(merged[idx].start, merged[idx - 1].end + 1, "iter=\(iter) disjoint+non-adjacent")
                }
            }
        }
    }

    // MARK: - 5. CloudChunkCache & HLSSegmentCache：O(1) 双向链表 LRU 与参考模型等价

    func testProperty_CloudChunkCacheAndHLSSegmentCacheO1LRUInvariants() {
        forAll(seed: 0x05_0005, iterations: 120) { rng, iter in
            let cap = rng.nextInt(in: 10...40)
            let cache = CloudChunkCache(maxBytes: cap)
            var refData: [Int: Data] = [:]
            var refOrder: [Int] = []
            var refBytes = 0

            for _ in 0..<60 {
                let op = rng.nextInt(in: 0...9)
                let key = rng.nextInt(in: 0...12)
                if op < 5 {
                    let size = rng.nextInt(in: 1...(cap + 5))
                    let payload = Data(repeating: UInt8(key), count: size)
                    cache.put(key, data: payload)
                    if size <= cap {
                        if let old = refData[key] {
                            refBytes -= old.count
                            refOrder.removeAll { $0 == key }
                        }
                        refData[key] = payload
                        refOrder.append(key)
                        refBytes += size
                        while refBytes > cap, let victim = refOrder.first {
                            refOrder.removeFirst()
                            if let removed = refData.removeValue(forKey: victim) {
                                refBytes -= removed.count
                            }
                        }
                    }
                } else if op < 9 {
                    let got = cache.get(key)
                    let expected = refData[key]
                    if expected != nil {
                        refOrder.removeAll { $0 == key }
                        refOrder.append(key)
                    }
                    XCTAssertEqual(got, expected, "iter=\(iter) CloudChunkCache LRU mismatch for key=\(key)")
                } else {
                    cache.purgeAll()
                    refData.removeAll()
                    refOrder.removeAll()
                    refBytes = 0
                }
                XCTAssertEqual(cache.currentBytes, refBytes, "iter=\(iter) bytes drift")
                XCTAssertLessThanOrEqual(cache.currentBytes, cap, "iter=\(iter) cap exceeded")
                XCTAssertEqual(cache.cachedIndices, Set(refData.keys), "iter=\(iter) key set drift")
            }

            // HLSSegmentCache 同样满足字节上限、精确命中与会话清理
            let hlsCap = 30
            let hls = HLSSegmentCache(maxTotalBytes: hlsCap, maxEntryBytes: 15)
            for step in 0..<40 {
                let sid = rng.pick(["s1", "s2"])
                let idx = rng.nextInt(in: 0...8)
                let size = rng.nextInt(in: 1...12)
                hls.put(sessionId: sid, index: idx,
                        segment: .init(data: Data(repeating: UInt8(step & 0xFF), count: size),
                                       contentType: "video/mp2t"))
                XCTAssertLessThanOrEqual(hls.currentBytes, hlsCap, "iter=\(iter) HLS cap exceeded")
                if step % 9 == 0 {
                    hls.evictOldSegments(sessionId: sid, beforeIndex: 4)
                }
                if step % 17 == 0 {
                    hls.removeSession("s1")
                    XCTAssertEqual(hls.count(sessionId: "s1"), 0, "iter=\(iter) session removed")
                }
            }
        }
    }

    // MARK: - 6. 跨源与 HTTPS→HTTP 降级凭据剥离（lessons 2026-12-24/31, INV-12）

    func testProperty_CloudRedirectAndSubtitleOriginDowngradeStripping() {
        let schemes = ["https", "http"]
        let hosts = ["cdn-a.example.invalid", "cdn-b.example.invalid"]
        let ports: [Int?] = [nil, 80, 443, 8443]
        let secretHeaders = [
            "Cookie": "__puus=secret_cookie_value",
            "Authorization": "Bearer secret_token_value",
            "User-Agent": "BingTV/1.0",
            "Referer": "https://cdn-a.example.invalid/",
        ]

        forAll(seed: 0x12_0006, iterations: 300) { rng, iter in
            let s1 = rng.pick(schemes), h1 = rng.pick(hosts), p1 = rng.pick(ports)
            let s2 = rng.pick(schemes), h2 = rng.pick(hosts), p2 = rng.pick(ports)
            let u1 = URL(string: "\(s1)://\(h1)\(p1.map { ":\($0)" } ?? "")/video.mp4")!
            let u2 = URL(string: "\(s2)://\(h2)\(p2.map { ":\($0)" } ?? "")/sub.srt")!

            let cross = CloudRedirectPolicy.isCrossOrigin(from: u1, to: u2)
            let outCloud = CloudRedirectPolicy.sanitizedHeaders(secretHeaders, from: u1, to: u2)
            let outSub = ExternalSubtitleLoader.headers(forSubtitleURL: u2, playURL: u1, playHeaders: secretHeaders)

            if cross {
                XCTAssertNil(outCloud["Cookie"], "iter=\(iter) cross-origin leaked Cookie")
                XCTAssertNil(outCloud["Authorization"], "iter=\(iter) cross-origin leaked Auth")
                XCTAssertNil(outSub["Cookie"], "iter=\(iter) subtitle cross-origin/downgrade leaked Cookie")
                XCTAssertNil(outSub["Authorization"], "iter=\(iter) subtitle cross-origin/downgrade leaked Auth")
            } else {
                XCTAssertEqual(outCloud["Cookie"], secretHeaders["Cookie"], "iter=\(iter)")
                XCTAssertEqual(outSub["Cookie"], secretHeaders["Cookie"], "iter=\(iter)")
            }
            // 非敏感播放头（UA / Referer）始终保留
            XCTAssertEqual(outCloud["User-Agent"], "BingTV/1.0", "iter=\(iter)")
            XCTAssertEqual(outSub["User-Agent"], "BingTV/1.0", "iter=\(iter)")
        }

        // 显式回归：同 host HTTPS → HTTP 降级必须剥离凭据（INV-12）
        let httpsURL = URL(string: "https://cdn.example.invalid/a.mp4")!
        let httpURL = URL(string: "http://cdn.example.invalid/a.srt")!
        var req = URLRequest(url: httpURL)
        req.setValue("__puus=topsecret", forHTTPHeaderField: "Cookie")
        req.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        let redirected = ExternalSubtitleLoader.sanitizedRedirectRequest(req, from: httpsURL)
        XCTAssertNotNil(redirected)
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: - 7. 源身份迁移与订阅合并：无 UUID 撞车、幂等、禁止模糊项抢精确项 ID（lessons 2026-12-27, INV-08, INV-16）

    func testProperty_SourceIdentityMigrationAndSubscriptionMergeNoStealing() {
        let subId = UUID()
        let keys = ["huajuan", "douban", "k3"]
        let names = ["花卷", "花卷4K", "备用线"]
        let apis = ["https://a.invalid/1", "https://a.invalid/2"]

        // 显式回归 INV-08：排在前面的模糊改址行绝不能抢走后面精确匹配行的原 UUID
        let old1 = SourceConfig(name: "花卷", kind: .httpCms, api: "https://a.invalid/1",
                                siteKey: "huajuan", subscriptionId: subId)
        let old2 = SourceConfig(name: "花卷4K", kind: .httpCms, api: "https://a.invalid/2",
                                siteKey: "huajuan", subscriptionId: subId)
        let new1 = SourceConfig(name: "花卷", kind: .httpCms, api: "https://a.invalid/2",
                                siteKey: "huajuan", subscriptionId: subId)
        let new2 = SourceConfig(name: "花卷4K", kind: .httpCms, api: "https://a.invalid/2",
                                siteKey: "huajuan", subscriptionId: subId)
        let mergedFixed = SubscriptionImporter.merge(existing: [old1, old2],
                                                     subscriptionId: subId,
                                                     newSites: [new1, new2])
        let exactRow = mergedFixed.first { $0.name == "花卷4K" }
        XCTAssertEqual(exactRow?.id, old2.id, "exact identity match must keep old2.id")
        XCTAssertEqual(Set(mergedFixed.map(\.id)).count, mergedFixed.count)

        forAll(seed: 0x08_0007, iterations: 250) { rng, iter in
            // 1) SourceIdentityMigration 唯一性与幂等性
            let sharedIds = [UUID(), UUID()]
            var dupSources: [SourceConfig] = []
            for idx in 0..<rng.nextInt(in: 1...8) {
                dupSources.append(SourceConfig(
                    id: rng.pick(sharedIds),
                    name: "S\(idx)",
                    kind: .httpCms,
                    api: "https://s.invalid/\(idx)",
                    enabled: rng.nextBool()
                ))
            }
            let norm1 = SourceIdentityMigration.normalize(sources: dupSources,
                                                          currentId: sharedIds[0])
            XCTAssertEqual(norm1.sources.count, dupSources.count, "iter=\(iter) row count preserved")
            XCTAssertEqual(Set(norm1.sources.map(\.id)).count, norm1.sources.count, "iter=\(iter) unique IDs")
            let norm2 = SourceIdentityMigration.normalize(sources: norm1.sources,
                                                          currentId: norm1.currentId)
            XCTAssertFalse(norm2.changed, "iter=\(iter) normalize idempotent")
            XCTAssertEqual(norm2.sources, norm1.sources, "iter=\(iter)")

            // 2) SubscriptionImporter.merge 精确匹配保 ID + 全量 UUID 唯一
            var existing: [SourceConfig] = []
            for _ in 0..<rng.nextInt(in: 1...6) {
                existing.append(SourceConfig(
                    name: rng.pick(names), kind: .httpCms, api: rng.pick(apis),
                    enabled: rng.nextBool(), siteKey: rng.pick(keys), subscriptionId: subId
                ))
            }
            var incoming: [SourceConfig] = []
            for _ in 0..<rng.nextInt(in: 1...6) {
                incoming.append(SourceConfig(
                    name: rng.pick(names), kind: .httpCms, api: rng.pick(apis),
                    siteKey: rng.pick(keys), subscriptionId: subId
                ))
            }
            let merged = SubscriptionImporter.merge(existing: existing,
                                                    subscriptionId: subId,
                                                    newSites: incoming)
            XCTAssertEqual(Set(merged.map(\.id)).count, merged.count, "iter=\(iter) merged IDs unique")
            var oldIdsByIdent: [String: Set<UUID>] = [:]
            for old in existing {
                oldIdsByIdent[SubscriptionImporter.siteIdentity(old), default: []].insert(old.id)
            }
            for item in merged {
                let ident = SubscriptionImporter.siteIdentity(item)
                if let expectedSet = oldIdsByIdent[ident] {
                    XCTAssertTrue(expectedSet.contains(item.id),
                                  "iter=\(iter) exact compound identity must keep an old UUID")
                }
            }
        }
    }

    // MARK: - 8. CurrentSourcePolicy：停用源绝不选中、就绪优先（lessons 2026-12-24, INV-15）

    func testProperty_CurrentSourcePolicyHonestEmptyAndDisabledExclusion() {
        forAll(seed: 0x15_0008, iterations: 300) { rng, iter in
            var sources: [SourceConfig] = []
            for i in 0..<rng.nextInt(in: 0...8) {
                sources.append(SourceConfig(
                    name: "src-\(i)",
                    kind: .httpCms,
                    api: "https://src.invalid/\(i)",
                    enabled: rng.nextBool(),
                    enginePending: rng.nextBool(trueProbability: 0.3)
                ))
            }
            let curId: UUID? = sources.isEmpty || rng.nextBool(trueProbability: 0.25)
                ? nil : rng.pick(sources).id
            let resolved = CurrentSourcePolicy.resolve(sources: sources, currentId: curId)

            if let resolved {
                XCTAssertTrue(resolved.enabled, "iter=\(iter) disabled source must never be resolved")
            } else {
                XCTAssertFalse(sources.contains(where: \.enabled),
                               "iter=\(iter) nil only when no enabled source exists")
            }
            if sources.contains(where: { $0.enabled && $0.isEngineReady }) {
                XCTAssertEqual(resolved?.isEngineReady, true,
                               "iter=\(iter) ready source must dominate unready")
            }
            XCTAssertEqual(CurrentSourcePolicy.allDisabled(sources: sources),
                           !sources.isEmpty && sources.allSatisfy { !$0.enabled },
                           "iter=\(iter)")
        }
    }

    // MARK: - 9. SensitiveDataRedactor：无凭据泄漏、大小写 scheme 与 v2 票据、幂等（lessons 2026-12-24/31, INV-07）

    func testProperty_SensitiveDataRedactorNoCredentialLeakAndIdempotence() {
        let schemes = ["https://", "HTTPS://", "HtTpS://", "http://"]
        let secretKeys = ["token", "ticket", "Authorization", "cookie", "k", "BDUSS", "api_key", "seid"]

        forAll(seed: 0x07_0009, iterations: 200) { rng, iter in
            let lo = UInt32(rng.nextUInt64() & 0xFFFF_FFFF)
            let hi = UInt32(rng.nextUInt64() & 0xFFFF_FFFF)
            let suffix = String(format: "%08x%08x", lo, hi)
            let secret = "SEC\(suffix)AB12CD34"
            let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ\(suffix)In0.sig\(suffix)9999"
            let v2Ticket = "v2.tkt\(suffix)ABCD1234EFGH5678"
            let scheme = rng.pick(schemes)
            let key = rng.pick(secretKeys)

            // (a) 裸凭据识别：JWT 与 v2.<ticket> 必须命中
            XCTAssertTrue(SensitiveDataRedactor.looksLikeBareCredential(jwt), "iter=\(iter)")
            XCTAssertTrue(SensitiveDataRedactor.looksLikeBareCredential(v2Ticket), "iter=\(iter)")

            // (b) 大小写 scheme ext 绝不泄漏 JWT / v2 票据 / 敏感参数
            let upperURL = "\(scheme)sub.example.invalid/p/\(v2Ticket)?\(key)=\(secret)&ac=list"
            let scrubbedExt = SensitiveDataRedactor.scrubExtString(upperURL) ?? ""
            XCTAssertFalse(scrubbedExt.contains(secret), "iter=\(iter) secret leaked in ext URL")
            XCTAssertFalse(scrubbedExt.contains(v2Ticket), "iter=\(iter) v2 ticket leaked in ext URL")

            // (c) 单次 percent-encoded 与明文嵌套 URL / JSON / JWT 绝不泄漏
            let singleEncodedInner = "https%3A%2F%2Finner.example.invalid%2Fx%3F\(key)%3D\(secret)"
            let nestedURL = "https://outer.example.invalid/go?next=\(singleEncodedInner)&data=\(jwt)"
            let scrubbedNested = SensitiveDataRedactor.scrubURLString(nestedURL)
            XCTAssertFalse(scrubbedNested.contains(secret), "iter=\(iter) nested query URL leaked secret")
            XCTAssertFalse(scrubbedNested.contains(jwt), "iter=\(iter) query param leaked bare JWT")

            // (d) 脱敏幂等性：scrub(scrub(x)) == scrub(x)，且干净内嵌 URL 路径不被破坏、二次 hostify 不丢 host
            XCTAssertEqual(SensitiveDataRedactor.scrubURLString(scrubbedNested), scrubbedNested,
                           "iter=\(iter) scrubURLString must be idempotent")
            let cleanNested = "https://outer.example.invalid/go?next=https://clean.example.invalid/watch/123"
            XCTAssertEqual(SensitiveDataRedactor.scrubURLString(cleanNested), cleanNested,
                           "iter=\(iter) clean nested URL must not be corrupted")
            let logLine = "GET \(upperURL) Authorization: Bearer \(secret)"
            let red1 = SensitiveDataRedactor.redactLogText(logLine)
            let red2 = SensitiveDataRedactor.redactLogText(red1)
            XCTAssertFalse(red1.contains(secret), "iter=\(iter) log leaked secret")
            XCTAssertTrue(red2.contains("sub.example.invalid"), "iter=\(iter) second-pass redactLogText must keep host")
            XCTAssertEqual(red1, red2, "iter=\(iter) redactLogText must be idempotent")
        }
    }

    // MARK: - 10. HGPluginVersion.compare：严格弱序（自反 / 反对称 / 传递，无环路）（INV-01）

    func testProperty_HGPluginVersionStrictWeakOrdering() {
        let corpus = [
            "", "alpha", "0", "0.0", "1", "1.0", "1.0.0", "v1.0", "V1.0.0",
            "1.0.0+build.1", "1.0.0+zzz", "1.0.0-alpha", "1.0.0-alpha.2",
            "1.0.0-alpha.10", "1.0.0-beta", "1.0.0-", "1.0.0-a..b", "1.0.0!",
            "1.0a", "1.0b", "1.0!", "1.2a", "1.2b", "2.0a", "01", "2", "10",
            "2026.01.02", "2025.12.31", "1.10.0", "1.9.9",
        ]

        // 显式回归：INV-01 环路三元组 + 跨核心自然后缀（2.0a > 1.0.0）
        XCTAssertEqual(HGPluginVersion.compare("2.0a", "1.0.0"), .orderedDescending)
        XCTAssertEqual(HGPluginVersion.compare("1.0.0-alpha", "1.0.0"), .orderedAscending)
        XCTAssertEqual(HGPluginVersion.compare("1.0.0", "1.0.0a"), .orderedAscending)
        let ab = HGPluginVersion.compare("1", "1.0.0-")
        let bc = HGPluginVersion.compare("1.0.0-", "1.0.0-alpha")
        let ac = HGPluginVersion.compare("1", "1.0.0-alpha")
        if ab == .orderedAscending && bc == .orderedAscending {
            XCTAssertEqual(ac, .orderedAscending)
        }

        forAll(seed: 0x01_0010, iterations: 1500) { rng, iter in
            let a = rng.pick(corpus)
            let b = rng.pick(corpus)
            let c = rng.pick(corpus)

            // 自反性
            XCTAssertEqual(HGPluginVersion.compare(a, a), .orderedSame, "iter=\(iter) reflexivity \(a)")
            // 反对称性
            let cab = HGPluginVersion.compare(a, b)
            let cba = HGPluginVersion.compare(b, a)
            switch cab {
            case .orderedAscending: XCTAssertEqual(cba, .orderedDescending, "iter=\(iter) antisym (\(a),\(b))")
            case .orderedDescending: XCTAssertEqual(cba, .orderedAscending, "iter=\(iter) antisym (\(a),\(b))")
            case .orderedSame: XCTAssertEqual(cba, .orderedSame, "iter=\(iter) sym (\(a),\(b))")
            }
            // 传递性（< 与 ==）
            let cbc = HGPluginVersion.compare(b, c)
            let cac = HGPluginVersion.compare(a, c)
            if cab == .orderedAscending && cbc == .orderedAscending {
                XCTAssertEqual(cac, .orderedAscending, "iter=\(iter) trans< (\(a),\(b),\(c))")
            }
            if cab == .orderedSame && cbc == .orderedSame {
                XCTAssertEqual(cac, .orderedSame, "iter=\(iter) trans== (\(a),\(b),\(c))")
            }
            if cab == .orderedSame && cbc == .orderedAscending {
                XCTAssertEqual(cac, .orderedAscending, "iter=\(iter) trans==< (\(a),\(b),\(c))")
            }
        }
    }

    // MARK: - 11. HGPluginMediaPolicy：IPv4 精准掩码与 IPv6 全形态 SSRF 防护（lessons 2026-12-24, INV-02/03）

    func testProperty_HGPluginMediaPolicyIPv4AndIPv6RFC6890Completeness() {
        // INV-02：公网 IPv4 不得误杀，私网/保留必须拦截
        let publicIPv4 = ["1.1.1.1", "8.8.8.8", "192.0.1.1", "192.2.1.1", "198.51.1.1", "203.0.1.1"]
        let privateIPv4 = [
            "0.0.0.1", "10.0.0.1", "100.64.0.1", "127.0.0.1", "127.1", "0x7f000001", "2130706433",
            "169.254.169.254", "172.16.0.1", "192.0.0.1", "192.0.2.1", "192.88.99.1",
            "192.168.1.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "224.0.0.1", "255.255.255.255",
        ]
        for host in publicIPv4 {
            XCTAssertFalse(HGPluginMediaPolicy.isPrivateOrLocalHost(host), "public IPv4 wrongly blocked: \(host)")
        }
        for host in privateIPv4 {
            XCTAssertTrue(HGPluginMediaPolicy.isPrivateOrLocalHost(host), "private IPv4 bypassed: \(host)")
        }

        // INV-03：所有语法变体的 IPv6 环回 / 私网 / IPv4 映射 / NAT64 / ULA / 链路本地必拒
        let privateIPv6 = [
            "::", "::1", "0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001",
            "0::1", "0000::1", "0:0:0:0:0:0:0:0",
            "::ffff:127.0.0.1", "0:0:0:0:0:ffff:7f00:1", "0000:0000:0000:0000:0000:ffff:c0a8:0101",
            "::ffff:0:127.0.0.1", "fe80::1%en0", "fe80:0:0:0::1", "fec0::1",
            "fc00::1", "fd12::1", "ff02::1", "64:ff9b::1.2.3.4", "64:ff9b:1::1",
            "100::1", "2001:db8::1", "2001:0000::1", "2002:7f00:0001::1", "not:valid:ipv6",
        ]
        let publicIPv6 = [
            "2606:4700:4700::1111", "2001:4860:4860::8888", "::ffff:8.8.8.8",
            "0:0:0:0:0:ffff:0808:0808",
        ]
        for host in privateIPv6 {
            XCTAssertTrue(HGPluginMediaPolicy.isPrivateOrLocalHost(host), "private IPv6 bypassed: \(host)")
            XCTAssertTrue(HGPluginMediaPolicy.isPrivateOrLocalHost("[\(host)]"), "bracketed IPv6 bypassed: \(host)")
        }
        for host in publicIPv6 {
            XCTAssertFalse(HGPluginMediaPolicy.isPrivateOrLocalHost(host), "public IPv6 wrongly blocked: \(host)")
        }

        // 随机 IPv4 映射 IPv6（::ffff:a.b.c.d 与十六进制 0:0:0:0:0:ffff:AABB:CCDD）必须与 IPv4 同判
        forAll(seed: 0x03_0011, iterations: 300) { rng, iter in
            let a = rng.nextInt(in: 0...255), b = rng.nextInt(in: 0...255)
            let c = rng.nextInt(in: 0...255), d = rng.nextInt(in: 0...255)
            let v4 = "\(a).\(b).\(c).\(d)"
            let expected = HGPluginMediaPolicy.isPrivateOrLocalHost(v4)
            let mappedDot = "::ffff:\(v4)"
            let mappedHex = String(format: "0:0:0:0:0:ffff:%02x%02x:%02x%02x", a, b, c, d)
            XCTAssertEqual(HGPluginMediaPolicy.isPrivateOrLocalHost(mappedDot), expected, "iter=\(iter) \(mappedDot)")
            XCTAssertEqual(HGPluginMediaPolicy.isPrivateOrLocalHost(mappedHex), expected, "iter=\(iter) \(mappedHex)")
        }
    }

    // MARK: - 12. SubtitleParser：重叠时间轴不丢字幕、NaN/负时间戳拒绝、O(N) 标签清理（lessons 2026-12-31, INV-04/05）

    func testProperty_SubtitleParserOverlappingCuesTimestampsAndStripTags() {
        // 非有限/负时间戳一律拒绝
        for bad in ["nan", "inf", "-1", "00:01:nan", "00:-1:00", "inf:00:00"] {
            XCTAssertNil(SubtitleParser.parseTimestamp(bad), "bad timestamp accepted: \(bad)")
        }
        // Data 非零 startIndex 切片安全解码
        let prefixed = Data([0xAA, 0xBB, 0xEF, 0xBB, 0xBF]) + Data("1\n00:00:01,000 --> 00:00:03,000\n你好\n".utf8)
        let slice = prefixed.dropFirst(2)
        XCTAssertEqual(SubtitleParser.parse(data: slice, fileName: "a.srt").first?.text, "你好")

        forAll(seed: 0x04_0012, iterations: 400) { rng, iter in
            var cues: [SubtitleCue] = []
            for i in 0..<rng.nextInt(in: 1...12) {
                let s = (rng.nextDouble(in: 0...30) * 100).rounded() / 100
                let e = s + (rng.nextDouble(in: 0.2...12) * 100).rounded() / 100
                cues.append(SubtitleCue(start: s, end: e, text: "L\(i)"))
            }
            cues.sort { $0.start < $1.start }
            let t = (rng.nextDouble(in: -2...35) * 100).rounded() / 100
            let expected = cues.last { $0.start <= t && t <= $0.end }
            let actual = SubtitleParser.cue(at: t, in: cues)
            XCTAssertEqual(actual, expected, "iter=\(iter) overlapping cue mismatch at t=\(t)")

            // stripTags 幂等且输出无闭合 HTML 标签
            let tagCount = rng.nextInt(in: 0...10)
            var raw = "正文"
            for k in 0..<tagCount {
                raw += "<font color=\"#fff\">片段\(k)</font>"
            }
            let stripped = SubtitleParser.stripTags(raw)
            XCTAssertEqual(SubtitleParser.stripTags(stripped), stripped, "iter=\(iter) stripTags idempotent")
            XCTAssertFalse(stripped.contains("<font"), "iter=\(iter)")
        }
    }

    // MARK: - 13. CloudSubtitleMatcher：跨集绝不串集、语言词按边界不误命中（lessons 2026-12-27/31）

    func testProperty_CloudSubtitleMatcherEpisodeIsolationAndTokenBoundaries() {
        forAll(seed: 0x13_0013, iterations: 200) { rng, iter in
            let epA = rng.nextInt(in: 1...24)
            var epB = rng.nextInt(in: 1...24)
            if epB == epA { epB = (epA % 24) + 1 }

            let videoName = String(format: "ShowTitle.S01E%02d.1080p.mkv", epA)
            let wrongSub = CloudItem(id: "w", name: String(format: "ShowTitle.S01E%02d.chs.srt", epB),
                                     isFolder: false, size: 1024)
            // 哪怕目录里只有一个字幕，集号不一致也绝不误配（防串集）
            XCTAssertTrue(CloudSubtitleMatcher.candidates(videoName: videoName, siblings: [wrongSub]).isEmpty,
                          "iter=\(iter) mismatched episode must not match")

            // 含 "sc"/"tc"/"en" 子串的普通英文词（Disc/Watch/French）不得压过真正 .chs 简体字幕
            let fakeSub = CloudItem(id: "f", name: String(format: "ShowTitle.S01E%02d.1080p.Disc.French.srt", epA),
                                    isFolder: false, size: 1024)
            let chsSub = CloudItem(id: "c", name: String(format: "ShowTitle.S01E%02d.1080p.chs.srt", epA),
                                   isFolder: false, size: 1024)
            let ranked = CloudSubtitleMatcher.candidates(videoName: videoName, siblings: [fakeSub, chsSub])
            XCTAssertEqual(ranked.first?.id, "c", "iter=\(iter) .chs must beat Disc/French false tokens")
        }
    }

    // MARK: - 14. DanmakuParser：非有限时间与越界颜色不崩溃、输出严格按时间升序（INV-11）

    func testProperty_DanmakuParserFiniteTimestampsAndSafeColorParsing() {
        let hostileJSON = """
        [
          {"time": 1.5, "text": "negColor", "color": -1, "mode": 1},
          {"time": 0.5, "text": "hugeColor", "color": 999999999999, "mode": 1},
          {"time": -3.0, "text": "negTime", "color": 16777215, "mode": 1}
        ]
        """
        let parsed = DanmakuParser.parseJSON(Data(hostileJSON.utf8))
        XCTAssertEqual(parsed.map(\.text), ["hugeColor", "negColor"])
        XCTAssertEqual(parsed[0].color, 0xFFFFFF)
        XCTAssertEqual(parsed[1].color, 0xFFFFFF)

        let hostileXML = #"<i><d p="nan,1,25,16777215">bad</d><d p="inf,1,25,16777215">bad2</d><d p="5.2,1,25,255">ok</d></i>"#
        let parsedXML = DanmakuParser.parseXML(Data(hostileXML.utf8))
        XCTAssertEqual(parsedXML.count, 1)
        XCTAssertEqual(parsedXML[0].text, "ok")
    }

    // MARK: - 15. 短剧状态机：多因可见性门、跨剧不漏 totalEpisodes、画幅有限（lessons 2026-12-23/25/31, INV-09/10）

    func testProperty_ShortDramaVisibilityGateSeriesLockAndFiniteLayout() {
        let allReasons: [ShortDramaHideReason] = [.tab, .scene, .cover, .posterPicker, .infoSheet]

        forAll(seed: 0x09_0015, iterations: 300) { rng, iter in
            // 1) ShortDramaVisibilityGate：任一原因未解除必须保持隐藏
            var gate = ShortDramaVisibilityGate()
            var active = Set<ShortDramaHideReason>()
            for _ in 0..<25 {
                let reason = rng.pick(allReasons)
                let wasHidden = !active.isEmpty
                if rng.nextBool() {
                    let transitioned = gate.hide(reason)
                    active.insert(reason)
                    XCTAssertEqual(transitioned, !wasHidden, "iter=\(iter)")
                } else {
                    let transitioned = gate.show(reason)
                    active.remove(reason)
                    XCTAssertEqual(transitioned, wasHidden && active.isEmpty, "iter=\(iter)")
                }
                XCTAssertEqual(gate.isHidden, !active.isEmpty, "iter=\(iter)")
            }

            // 2) ShortDramaSeriesLockMachine：换剧且总集数未知绝不继承上一部剧的 totalEpisodes（INV-09）
            var machine = ShortDramaSeriesLockMachine()
            let totalA = rng.nextInt(in: 2...120)
            machine.beginRecommendItem(itemID: "drama-A", episodeIndex: 0, totalEpisodes: totalA)
            XCTAssertEqual(machine.totalEpisodes, totalA, "iter=\(iter)")
            machine.beginRecommendItem(itemID: "drama-B", episodeIndex: 0, totalEpisodes: nil)
            XCTAssertNil(machine.totalEpisodes, "iter=\(iter) switched drama leaked totalEpisodes")
            XCTAssertNil(machine.hasNextEpisode, "iter=\(iter) must require episode list")

            machine.lock(itemID: "drama-A", feedIndex: 0, episodeIndex: 0, totalEpisodes: totalA)
            machine.lock(itemID: "drama-C", feedIndex: 2, episodeIndex: 0, totalEpisodes: nil)
            XCTAssertNil(machine.totalEpisodes, "iter=\(iter) lock on new drama leaked totalEpisodes")

            // 3) ShortDramaFeedLogic：非有限输入与极大秒数绝不产出 NaN / 溢出崩溃（INV-10）
            let vw = rng.pick([Double.nan, .infinity, -.infinity, 0, -100, 1080, 1920])
            let vh = rng.pick([Double.nan, .infinity, 0, 1920, 1080])
            let cw = rng.pick([Double.nan, .infinity, 0, 390])
            let ch = rng.pick([Double.nan, .infinity, 0, 844])
            let layout = ShortDramaFeedLogic.surfaceLayout(
                videoWidth: vw, videoHeight: vh, containerWidth: cw, containerHeight: ch,
                safeTop: .nan, safeBottom: .infinity, chromeVisible: rng.nextBool()
            )
            XCTAssertTrue(layout.width.isFinite && layout.height.isFinite && layout.centerY.isFinite,
                          "iter=\(iter) layout produced non-finite value")
            XCTAssertGreaterThanOrEqual(layout.width, 0, "iter=\(iter)")
            XCTAssertGreaterThanOrEqual(layout.height, 0, "iter=\(iter)")
        }

        // 极大秒数不触发 Int 转换崩溃
        XCTAssertFalse(ShortDramaFeedLogic.timeLabel(1e30).isEmpty)
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroupIndex(episodeIndex: 0, totalEpisodes: Int.max), 0)
    }

    // MARK: - 16. 首页筛选/分页/去重 + 下载路径安全 + LiveEPG 整数日期等价（lessons 2026-12-27, INV-17/18/19）

    func testProperty_HomeFilterPagerDedupDownloadPathAndLiveEPG() {
        // INV-18：控制字符与 NUL 字节路径一律拒绝
        for badPath in ["", "/", "../a.mp4", "a/../../b.mp4", "a\0/../../etc/passwd", "dir/\0file.mp4", "a\\..\\b"] {
            XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: badPath), "unsafe path accepted: \(badPath)")
        }
        XCTAssertNotNil(DownloadManager.safeDownloadFileURL(fileName: "folder/index.m3u8"))

        // INV-19：PosterImageCache 档位封闭、单调、幂等
        var prevTier = 0
        for px in [-100, 0, 1, 180, 240, 241, 480, 481, 960, 4096] {
            let tier = PosterImageCache.canonicalMaxPixel(px)
            XCTAssertTrue(PosterImageCache.tiers.contains(tier))
            XCTAssertGreaterThanOrEqual(tier, prevTier)
            XCTAssertEqual(PosterImageCache.canonicalMaxPixel(tier), tier)
            prevTier = tier
        }

        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!

        forAll(seed: 0x17_0016, iterations: 300) { rng, iter in
            // INV-17：HomePagerPolicy 不越界
            let width = rng.pick([CGFloat(-10), 0, 390])
            let offset = CGFloat(rng.nextDouble(in: -300...300))
            let predicted = CGFloat(rng.nextDouble(in: -500...500))
            let hasPrev = rng.nextBool(), hasNext = rng.nextBool()
            let target = HomePagerPolicy.snapTarget(
                offset: offset, predictedOffset: predicted, width: width,
                hasPrevious: hasPrev, hasNext: hasNext
            )
            XCTAssertTrue([-1, 0, 1].contains(target), "iter=\(iter)")
            if !hasPrev { XCTAssertNotEqual(target, -1, "iter=\(iter)") }
            if !hasNext { XCTAssertNotEqual(target, 1, "iter=\(iter)") }

            // HomeFilterPolicy.apply(remoteApplied: true) 不误杀缺元数据条目
            let missingMeta = MediaItem(id: "m\(iter)", title: "片\(iter)")
            let sel = HomeFilterSelection(type: "剧情", area: "中国大陆", year: "2025")
            let kept = HomeFilterPolicy.apply([missingMeta], selection: sel, remoteApplied: true)
            XCTAssertEqual(kept.count, 1, "iter=\(iter) remoteApplied must keep items missing metadata")

            // MediaItemDedup 唯一且幂等
            let pool = [MediaItem(id: "1", title: "A"), MediaItem(id: "1", title: "B"), MediaItem(id: "2", title: "A")]
            let rawCount = rng.nextInt(in: 0...8)
            var rawItems: [MediaItem] = []
            for _ in 0..<rawCount {
                rawItems.append(rng.pick(pool))
            }
            let deduped = MediaItemDedup.unique(rawItems)
            XCTAssertEqual(MediaItemDedup.unique(deduped), deduped, "iter=\(iter) dedup idempotent")
            XCTAssertEqual(Set(MediaItemDedup.renderKeys(rawItems)).count, rawItems.count, "iter=\(iter) renderKeys unique")

            // LiveEPG 纯整数 parseXMLTVTime 与 Foundation Gregorian Calendar 100% 精确等价
            let year = rng.nextInt(in: 1970...2100)
            let month = rng.nextInt(in: 1...12)
            let day = rng.nextInt(in: 1...28)
            let hour = rng.nextInt(in: 0...23)
            let minute = rng.nextInt(in: 0...59)
            let second = rng.nextInt(in: 0...59)
            let tzHour = rng.nextInt(in: -12...14)
            let sign = tzHour < 0 ? "-" : "+"
            let absTz = abs(tzHour)
            let xmlRaw = String(format: "%04d%02d%02d%02d%02d%02d ",
                                year, month, day, hour, minute, second)
                + sign + String(format: "%02d00", absTz)
            var comps = DateComponents()
            comps.year = year; comps.month = month; comps.day = day
            comps.hour = hour; comps.minute = minute; comps.second = second
            comps.timeZone = TimeZone(secondsFromGMT: tzHour * 3600)
            let expectedDate = gregorian.date(from: comps)!
            let parsedDate = LiveEPG.parseXMLTVTime(xmlRaw)
            XCTAssertEqual(parsedDate, expectedDate, "iter=\(iter) LiveEPG.parseXMLTVTime mismatch for \(xmlRaw)")
        }
    }
}
