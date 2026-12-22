import Foundation
import CommonCrypto

// MARK: - m3u8 分片下载引擎（独立模块，未接 DownloadManager）
//
// 设计取舍（方案文档有完整论证）：
// - 不用 AVAssetDownloadTask：它只支持 FairPlay/系统托管存储，
//   LiveContainer 下行为不可控，且拿不到分片级续传与 AES-128 明文落盘。
// - 不用后台 URLSession 逐分片任务：数百个后台任务事件风暴 + 无法解密。
//   采用前台 async 并发（默认 4 路，与预拉代理同口径防限流）+
//   现有静音保活（keepAliveEnabled 时 DownloadManager 已有联动逻辑可复用）；
//   进程被杀后凭 manifest.json + 已落盘分片续传，不丢进度。
// - AES-128 分片下载后立即解密落盘，本地 playlist 不带 KEY，
//   三引擎（AV/mpv/FS）均可直接播本地文件。

/// 下载进度回调（completed 分片数 / total / 累计字节）。
typealias HLSDownloadProgress = @Sendable (_ completed: Int, _ total: Int, _ bytes: Int64) -> Void

final class HLSDownloadEngine {
    private let session: URLSession
    private let concurrency: Int
    private let maxRetries: Int

    init(session: URLSession = .shared, concurrency: Int = 4, maxRetries: Int = 2) {
        self.session = session
        self.concurrency = max(1, min(concurrency, 8))
        self.maxRetries = max(0, maxRetries)
    }

    /// 拉取播放列表并生成计划（主列表自动选码率后拉子列表）。
    /// maxBandwidth nil = 最高码率；蜂窝场景调用方应传上限。
    func makePlan(url: URL, headers: [String: String] = [:],
                  maxBandwidth: Int? = nil) async throws -> HLSDownloadPlan {
        let text = try await fetchText(url: url, headers: headers, what: "播放列表")
        guard HLSDownloadPlanner.isM3U8Text(text) else {
            throw HLSDownloadError.notM3U8
        }
        if HLSDownloadPlanner.isMasterPlaylist(text) {
            let variants = HLSDownloadPlanner.parseVariants(text, baseURL: url)
            guard let chosen = HLSDownloadPlanner.chooseVariant(
                variants, maxBandwidth: maxBandwidth) else {
                throw HLSDownloadError.noSegments
            }
            let mediaText = try await fetchText(url: chosen.url, headers: headers,
                                                what: "子播放列表")
            var plan = try HLSDownloadPlanner.plan(mediaPlaylist: mediaText,
                                                   baseURL: chosen.url)
            if variants.count > 1, let bandwidth = chosen.bandwidth {
                plan.warnings.append("已选码率 \(bandwidth / 1000) kbps（共 \(variants.count) 路）")
            }
            return plan
        }
        return try HLSDownloadPlanner.plan(mediaPlaylist: text, baseURL: url)
    }

    /// 执行下载到 directory（不存在则创建），返回本地 playlist URL。
    /// 已存在的非空分片文件跳过（断点续传）；manifest 同步落盘。
    /// 取消：取消外层 Task 即停，已完成分片保留，下次同目录调用续传。
    func download(plan: HLSDownloadPlan, title: String, id: UUID = UUID(),
                  headers: [String: String] = [:], directory: URL,
                  progress: HLSDownloadProgress? = nil) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var manifest = Self.loadManifest(at: manifestURL)
            ?? HLSDownloadManifest(id: id, title: title,
                                   sourceURL: plan.sourceURL.absoluteString,
                                   createdAt: Date(),
                                   segmentCount: plan.segments.count,
                                   completedIndexes: [], downloadedBytes: 0,
                                   state: "downloading",
                                   localPlaylistFileName: "index.m3u8")
        // 计划变化（换码率/源更新）时清单作废重建，避免错位续传。
        if manifest.segmentCount != plan.segments.count
            || manifest.sourceURL != plan.sourceURL.absoluteString {
            manifest = HLSDownloadManifest(id: id, title: title,
                                           sourceURL: plan.sourceURL.absoluteString,
                                           createdAt: Date(),
                                           segmentCount: plan.segments.count,
                                           completedIndexes: [], downloadedBytes: 0,
                                           state: "downloading",
                                           localPlaylistFileName: "index.m3u8")
        }
        manifest.state = "downloading"
        Self.saveManifest(manifest, at: manifestURL)

        // 对账：清单说完成但文件丢失/为空 → 重新下载该分片。
        for index in manifest.completedIndexes {
            let file = directory.appendingPathComponent(plan.segments[index].localFileName)
            if Self.fileSize(file) == 0 {
                manifest.completedIndexes.removeAll { $0 == index }
            }
        }

        // 初始化段（fMP4）先行，缺失则播放器无法起播。
        var doneMaps = Set<String>()
        for segment in plan.segments {
            guard let mapURL = segment.mapURL else { continue }
            let initName = HLSDownloadPlanner.initFileName(for: mapURL)
            guard !doneMaps.contains(initName) else { continue }
            doneMaps.insert(initName)
            let dest = directory.appendingPathComponent(initName)
            if Self.fileSize(dest) == 0 {
                let data = try await fetchData(url: mapURL, headers: headers,
                                               byteRange: segment.mapByteRange,
                                               what: "初始化段")
                try data.write(to: dest, options: .atomic)
            }
        }

        let remaining = manifest.remainingIndexes
        progress?(manifest.completedIndexes.count, plan.segments.count,
                  manifest.downloadedBytes)

        // 有限并发：TaskGroup 滑动窗口，任一分片最终失败则整体抛错
        // （已完成分片与清单保留，调用方置 failed 后可重试续传）。
        let keyCache = KeyCache()
        var iterator = remaining.makeIterator()
        var inFlight = 0
        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            func enqueueNext() {
                guard let index = iterator.next() else { return }
                inFlight += 1
                let segment = plan.segments[index]
                group.addTask { [self] in
                    let bytes = try await downloadSegment(
                        segment, plan: plan, headers: headers,
                        directory: directory, keyCache: keyCache)
                    return (index, bytes)
                }
            }
            for _ in 0..<min(concurrency, remaining.count) { enqueueNext() }
            while inFlight > 0 {
                let (index, bytes) = try await group.next()!
                inFlight -= 1
                manifest.markCompleted(index, bytes: bytes)
                Self.saveManifest(manifest, at: manifestURL)
                progress?(manifest.completedIndexes.count, plan.segments.count,
                          manifest.downloadedBytes)
                enqueueNext()
            }
        }

        guard manifest.isComplete else {
            manifest.state = "paused"
            Self.saveManifest(manifest, at: manifestURL)
            throw HLSDownloadError.incomplete(missing: manifest.remainingIndexes.count)
        }
        let playlistURL = directory.appendingPathComponent(manifest.localPlaylistFileName)
        try plan.localPlaylistText().write(to: playlistURL, atomically: true,
                                           encoding: .utf8)
        manifest.state = "completed"
        Self.saveManifest(manifest, at: manifestURL)
        return playlistURL
    }

    // MARK: 单分片

    private func downloadSegment(_ segment: HLSSegmentPlan, plan: HLSDownloadPlan,
                                 headers: [String: String], directory: URL,
                                 keyCache: KeyCache) async throws -> Int64 {
        let dest = directory.appendingPathComponent(segment.localFileName)
        let existing = Self.fileSize(dest)
        if existing > 0 { return existing }
        var data = try await fetchData(url: segment.url, headers: headers,
                                       byteRange: segment.byteRange,
                                       what: "分片 \(segment.index + 1)")
        guard !data.isEmpty else { throw HLSDownloadError.emptySegment(segment.index) }
        if let key = segment.key, key.method == "AES-128" {
            guard let keyURI = key.uri else {
                throw HLSDownloadError.decryptFailed(segment.index)
            }
            let keyData = try await keyCache.key(for: keyURI) { [self] in
                try await fetchData(url: keyURI, headers: headers,
                                    byteRange: nil, what: "解密密钥")
            }
            let iv = key.iv ?? HLSDownloadPlanner.sequenceIV(
                mediaSequence: plan.mediaSequenceStart + segment.index)
            guard let plain = Self.decryptAES128CBC(data, key: keyData, iv: iv) else {
                throw HLSDownloadError.decryptFailed(segment.index)
            }
            data = plain
        }
        try data.write(to: dest, options: .atomic)
        return Int64(data.count)
    }

    // MARK: 网络（重试 + Range）

    private func fetchText(url: URL, headers: [String: String], what: String) async throws -> String {
        let data = try await fetchData(url: url, headers: headers, byteRange: nil, what: what)
        return String(decoding: data, as: UTF8.self)
    }

    private func fetchData(url: URL, headers: [String: String],
                           byteRange: (length: Int64, offset: Int64)?,
                           what: String) async throws -> Data {
        var lastError: Error = HLSDownloadError.httpStatus(-1, what)
        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                for (key, value) in headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                if let byteRange {
                    request.setValue(
                        "bytes=\(byteRange.offset)-\(byteRange.offset + byteRange.length - 1)",
                        forHTTPHeaderField: "Range")
                }
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 429 || http.statusCode >= 500 {
                        throw HLSDownloadError.httpStatus(http.statusCode, what)
                    }
                    guard (200...299).contains(http.statusCode) else {
                        // 4xx（403/404）重试无意义，立即失败让调用方换线。
                        throw NonRetryableError(
                            error: HLSDownloadError.httpStatus(http.statusCode, what))
                    }
                    // 服务器忽略 Range 返回整文件时按区间切片。
                    if let byteRange, http.statusCode == 200,
                       Int64(data.count) > byteRange.length {
                        let start = Int(byteRange.offset)
                        let end = min(start + Int(byteRange.length), data.count)
                        guard start < end else {
                            throw HLSDownloadError.httpStatus(http.statusCode, what)
                        }
                        return data.subdata(in: start..<end)
                    }
                }
                return data
            } catch let nonRetryable as NonRetryableError {
                throw nonRetryable.error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxRetries {
                    try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 500_000_000)
                }
            }
        }
        throw lastError
    }

    private struct NonRetryableError: Error {
        var error: HLSDownloadError
    }

    // MARK: AES-128-CBC 解密（CommonCrypto，PKCS7）

    static func decryptAES128CBC(_ data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16, iv.count == 16, !data.isEmpty,
              data.count % 16 == 0 else { return nil }
        var output = Data(count: data.count)
        var outputLength = 0
        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outBuffer in
            data.withUnsafeBytes { inBuffer in
                key.withUnsafeBytes { keyBuffer in
                    iv.withUnsafeBytes { ivBuffer in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuffer.baseAddress, key.count,
                                ivBuffer.baseAddress,
                                inBuffer.baseAddress, data.count,
                                outBuffer.baseAddress, outBuffer.count,
                                &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = outputLength
        return output
    }

    // MARK: 清单与文件

    static func loadManifest(at url: URL) -> HLSDownloadManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HLSDownloadManifest.self, from: data)
    }

    static func saveManifest(_ manifest: HLSDownloadManifest, at url: URL) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// 密钥缓存（同 KEY URI 只拉一次，并发安全）。
private actor KeyCache {
    private var cache: [URL: Data] = [:]

    func key(for url: URL, fetch: @Sendable () async throws -> Data) async throws -> Data {
        if let cached = cache[url] { return cached }
        let data = try await fetch()
        cache[url] = data
        return data
    }
}
