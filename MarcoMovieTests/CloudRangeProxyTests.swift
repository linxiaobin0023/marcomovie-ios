import Foundation
import XCTest
@testable import MarcoMovie

/// 网盘多连接 Range 代理纯逻辑单测（合成数据，不触网）。
final class CloudRangeProxyTests: XCTestCase {

    private let mib: Int64 = 1024 * 1024

    // MARK: 策略表与识别

    func testProviderDetection() {
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://dl-pc-zb.pds.quark.cn/file.mp4")!, headers: [:]), .quark)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://drive.uc.cn/file.mkv")!, headers: [:]), .uc)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://cdn.example.com/file.mp4")!,
            headers: ["User-Agent": "netdisk;P2SP;3.0"]), .baidu)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://cdnfhnfile.115cdn.net/file.mkv")!, headers: [:]), .pan115)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://cn-beijing-data.aliyuncs.com/file.mp4")!, headers: [:]), .aliyun)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "http://192.168.1.10:8096/Videos/abc/stream?static=true")!, headers: [:]), .emby)
        XCTAssertEqual(CloudProvider.detect(
            url: URL(string: "https://example.com/movie.mp4")!, headers: [:]), .unknown)
    }

    func testPolicyTable() {
        XCTAssertTrue(CloudAccelPolicy.policy(for: .quark).enabled)
        XCTAssertEqual(CloudAccelPolicy.policy(for: .quark).connections, 16)
        XCTAssertEqual(CloudAccelPolicy.policy(for: .quark).maxConnections, 24)
        XCTAssertEqual(CloudAccelPolicy.policy(for: .baidu).connections, 8)
        XCTAssertEqual(CloudAccelPolicy.policy(for: .emby).connections, 2)
        XCTAssertFalse(CloudAccelPolicy.policy(for: .unknown).enabled)
        // 百度 UA 必须在透传白名单内。
        XCTAssertTrue(CloudAccelPolicy.policy(for: .baidu).passthroughHeaders.contains("user-agent"))
        XCTAssertTrue(CloudAccelPolicy.policy(for: .baidu).passthroughHeaders.contains("cookie"))
    }

    func testEligibilityExcludesHLSAndUnknown() {
        let hls = PlayResult(url: "https://dl.quark.cn/index.m3u8", format: "m3u8")
        XCTAssertFalse(CloudRangeProxy.isEligible(result: hls))
        let mp4 = PlayResult(url: "https://dl.quark.cn/movie.mp4", format: "mp4")
        XCTAssertTrue(CloudRangeProxy.isEligible(result: mp4))
        let unknown = PlayResult(url: "https://example.com/movie.mp4", format: "mp4")
        XCTAssertFalse(CloudRangeProxy.isEligible(result: unknown))
        let local = PlayResult(url: "http://127.0.0.1:8899/movie.mp4", format: "mp4")
        XCTAssertFalse(CloudRangeProxy.isEligible(result: local))
        // chunk lease 不走直链资格判定，走 lease 交棒会话。
        let lease = PlayResult(url: "http://127.0.0.1:19979/chunk?chunk=1&id=x&thread=16")
        XCTAssertTrue(CloudRangeProxy.isChunkLeaseResult(lease))
        XCTAssertFalse(CloudRangeProxy.isEligible(result: lease))
    }

    // MARK: Range 解析与合并

    func testRangeParse() {
        XCTAssertEqual(ByteRangeSpec.parse(header: "bytes=0-99", totalSize: 1000),
                       ByteRangeSpec(start: 0, end: 99))
        XCTAssertEqual(ByteRangeSpec.parse(header: "bytes=500-", totalSize: 1000),
                       ByteRangeSpec(start: 500, end: 999))
        XCTAssertEqual(ByteRangeSpec.parse(header: "bytes=-100", totalSize: 1000),
                       ByteRangeSpec(start: 900, end: 999))
        // 超界钳制
        XCTAssertEqual(ByteRangeSpec.parse(header: "bytes=900-5000", totalSize: 1000),
                       ByteRangeSpec(start: 900, end: 999))
        // 非法
        XCTAssertNil(ByteRangeSpec.parse(header: "bytes=1000-", totalSize: 1000))
        XCTAssertNil(ByteRangeSpec.parse(header: "bytes=abc", totalSize: 1000))
        XCTAssertNil(ByteRangeSpec.parse(header: nil, totalSize: 1000))
        XCTAssertNil(ByteRangeSpec.parse(header: "bytes=500-", totalSize: nil))
        // 多段只取第一段
        XCTAssertEqual(ByteRangeSpec.parse(header: "bytes=0-9,20-29", totalSize: 1000),
                       ByteRangeSpec(start: 0, end: 9))
    }

    func testRangeMerge() {
        let merged = ByteRangeSpec.merge([
            ByteRangeSpec(start: 10, end: 19),
            ByteRangeSpec(start: 0, end: 9),
            ByteRangeSpec(start: 30, end: 39),
            ByteRangeSpec(start: 15, end: 25),
        ])
        XCTAssertEqual(merged, [
            ByteRangeSpec(start: 0, end: 25),
            ByteRangeSpec(start: 30, end: 39),
        ])
        XCTAssertEqual(ByteRangeSpec.merge([]), [])
    }

    // MARK: 分片规划

    func testChunkPlannerWindowPriority() {
        // 100MiB 文件、2MiB 片、播放点 10MiB、窗口 32MiB、限 3 片
        let plan = CloudChunkPlanner.plan(
            totalSize: 100 * mib, chunkBytes: 2 * mib,
            playheadOffset: 10 * mib, windowBytes: 32 * mib,
            cached: [], inFlight: [], limit: 3)
        XCTAssertEqual(plan.map(\.index), [5, 6, 7])
        XCTAssertEqual(plan.first?.range, ByteRangeSpec(start: 10 * mib, end: 12 * mib - 1))
    }

    func testChunkPlannerSkipsCachedAndInFlight() {
        let plan = CloudChunkPlanner.plan(
            totalSize: 100 * mib, chunkBytes: 2 * mib,
            playheadOffset: 0, windowBytes: 32 * mib,
            cached: [0, 1], inFlight: [2], limit: 2)
        XCTAssertEqual(plan.map(\.index), [3, 4])
    }

    func testChunkPlannerTailAndWindowBound() {
        // 尾片不足整片
        let tail = CloudChunkPlanner.chunkRange(index: 49, chunkBytes: 2 * mib, totalSize: 99 * mib)
        XCTAssertEqual(tail, ByteRangeSpec(start: 98 * mib, end: 99 * mib - 1))
        XCTAssertNil(CloudChunkPlanner.chunkRange(index: 50, chunkBytes: 2 * mib, totalSize: 99 * mib))
        // 窗口 bound：播放点 0、窗口 4MiB 只规划片 0、1
        let plan = CloudChunkPlanner.plan(
            totalSize: 100 * mib, chunkBytes: 2 * mib,
            playheadOffset: 0, windowBytes: 4 * mib,
            cached: [], inFlight: [], limit: 10)
        XCTAssertEqual(plan.map(\.index), [0, 1])
    }

    func testChunksCovering() {
        XCTAssertEqual(
            CloudChunkPlanner.chunksCovering(ByteRangeSpec(start: 3 * mib, end: 5 * mib), chunkBytes: 2 * mib),
            [1, 2])
        XCTAssertEqual(
            CloudChunkPlanner.chunksCovering(ByteRangeSpec(start: 0, end: 0), chunkBytes: 2 * mib),
            [0])
    }

    // MARK: LRU 缓存淘汰

    func testCacheEviction() {
        let cache = CloudChunkCache(maxBytes: 10)
        cache.put(0, data: Data(count: 4))
        cache.put(1, data: Data(count: 4))
        cache.put(2, data: Data(count: 4)) // 超上限，淘汰最旧的 0
        XCTAssertNil(cache.get(0))
        XCTAssertNotNil(cache.get(1))
        XCTAssertNotNil(cache.get(2))
        XCTAssertLessThanOrEqual(cache.currentBytes, 10)
        // 访问 1 后其变为最近使用，再放入新片应淘汰 2
        _ = cache.get(1)
        cache.put(3, data: Data(count: 4))
        XCTAssertNotNil(cache.get(1))
        XCTAssertNil(cache.get(2))
        // 超上限单片不入缓存
        cache.put(9, data: Data(count: 11))
        XCTAssertNil(cache.get(9))
        cache.purgeAll()
        XCTAssertEqual(cache.currentBytes, 0)
    }

    // MARK: seek 取消与代次

    private final class FakeToken: CloudFetchToken {
        var cancelled = false
        func cancel() { cancelled = true }
    }

    func testSchedulerMoveWindowKeepsInFlight() {
        // 新语义：窗口移动不取消在途（探针读头尾跳不打穿预取管线）。
        let scheduler = CloudPrefetchScheduler()
        var tokens: [Int: FakeToken] = [:]
        scheduler.moveWindow(to: 0...10)
        let chunks = (0...5).map {
            CloudChunkPlanner.Chunk(index: $0, range: ByteRangeSpec(start: Int64($0), end: Int64($0)))
        }
        scheduler.schedule(chunks, fetch: { chunk, _ in
            let token = FakeToken()
            tokens[chunk.index] = token
            return token
        }, onChunk: { _, _ in })
        XCTAssertEqual(scheduler.inFlightIndices, Set(0...5))

        let oldWindow = scheduler.moveWindow(to: 100...110)
        XCTAssertEqual(oldWindow, 0...10)
        XCTAssertTrue(tokens.values.allSatisfy { !$0.cancelled })
        XCTAssertEqual(scheduler.inFlightIndices, Set(0...5))
    }

    func testSchedulerTrimExcessKeepsJoined() {
        // 主窗口远跳修剪：超限时取消远离新窗口的片，serve 合并片保留。
        let scheduler = CloudPrefetchScheduler()
        var tokens: [Int: FakeToken] = [:]
        scheduler.moveWindow(to: 0...10)
        let chunks = (0...5).map {
            CloudChunkPlanner.Chunk(index: $0, range: ByteRangeSpec(start: Int64($0), end: Int64($0)))
        }
        scheduler.schedule(chunks, fetch: { chunk, _ in
            let token = FakeToken()
            tokens[chunk.index] = token
            return token
        }, onChunk: { _, _ in })
        scheduler.moveWindow(to: 100...110)
        let cancelled = scheduler.trimExcess(maxInFlight: 2, keeping: [0])
        XCTAssertEqual(cancelled.count, 4)
        XCTAssertFalse(cancelled.contains(0))
        XCTAssertEqual(tokens[0]?.cancelled, false)
        XCTAssertEqual(scheduler.inFlightIndices.count, 2)
        XCTAssertTrue(scheduler.inFlightIndices.contains(0))
    }

    func testSchedulerCompletionForwardedAfterWindowMove() {
        // 窗口移走后完成回调仍转发（已拉字节入缓存不丢弃）。
        let scheduler = CloudPrefetchScheduler()
        var completions: [Int: (Int, Data?) -> Void] = [:]
        scheduler.moveWindow(to: 0...10)
        let chunk = CloudChunkPlanner.Chunk(index: 1, range: ByteRangeSpec(start: 0, end: 9))
        var delivered: [Int] = []
        scheduler.schedule([chunk], fetch: { c, done in
            completions[c.index] = done
            return FakeToken()
        }, onChunk: { index, _ in delivered.append(index) })

        scheduler.moveWindow(to: 50...60)
        completions[1]?(1, Data(count: 10))
        XCTAssertEqual(delivered, [1])
    }

    func testSchedulerCancelAll() {
        let scheduler = CloudPrefetchScheduler()
        scheduler.moveWindow(to: 0...10)
        let chunk = CloudChunkPlanner.Chunk(index: 0, range: ByteRangeSpec(start: 0, end: 9))
        var token: FakeToken?
        scheduler.schedule([chunk], fetch: { _, _ in
            token = FakeToken()
            return token
        }, onChunk: { _, _ in })
        scheduler.cancelAll()
        XCTAssertEqual(token?.cancelled, true)
        XCTAssertTrue(scheduler.inFlightIndices.isEmpty)
    }
}

extension CloudRangeProxyTests {
    func testPuusExtraction() {
        XCTAssertEqual(
            CloudRangeProxy.extractPuus(fromSetCookie: "__puus=abc123; Path=/; HttpOnly"),
            "__puus=abc123")
        XCTAssertNil(CloudRangeProxy.extractPuus(fromSetCookie: "other=1; Path=/"))
        XCTAssertEqual(
            CloudRangeProxy.extractPuus(fromCookieHeader: "__pus=a; __puus=xyz; b=2"),
            "__puus=xyz")
        XCTAssertNil(CloudRangeProxy.extractPuus(fromCookieHeader: "__pus=a"))
    }

    func testCellularDowngrade() {
        let wifi = CloudRangeProxy.effectivePolicy(
            CloudAccelPolicy.policy(for: .quark), expensiveOrConstrained: false)
        XCTAssertEqual(wifi.connections, 16)
        // 布尔兼容形态按低数据档：起步 4，但 maxConnections
        // 不再钉死（切回 WiFi 后自适应上探恢复，2026-12-27）。
        let cell = CloudRangeProxy.effectivePolicy(
            CloudAccelPolicy.policy(for: .quark), expensiveOrConstrained: true)
        XCTAssertEqual(cell.connections, 4)
        XCTAssertEqual(cell.maxConnections, 24)
        // 蜂窝/热点档起步 8，低数据档起步 4。
        XCTAssertEqual(CloudRangeProxy.effectivePolicy(
            CloudAccelPolicy.policy(for: .quark),
            pathKind: .expensive).connections, 8)
        XCTAssertEqual(CloudRangeProxy.effectivePolicy(
            CloudAccelPolicy.policy(for: .quark),
            pathKind: .constrained).connections, 4)
    }
}
