import CryptoKit
import ImageIO
import SwiftUI
import UIKit

// MARK: - 专业零依赖图片管道（独立大连接池 + 180MB 磁盘缓存 + 请求去重 + 后台降采样解码）

/// 海报内存缓存（带像素成本上限与系统内存警告自动回收）。
final class PosterImageCache {
    static let shared = PosterImageCache()
    private let cache = NSCache<NSString, UIImage>()

    /// 统一海报缓存档位（按显示尺寸降采样，2026-12-31 三档化）：
    /// 240 小图行（52pt 收藏/榜单行、网盘 52pt 缩略图，@3x 长边约 234px）、
    /// 480 海报卡（3 列卡约 110×165pt，@3x 长边约 495px）与列表/历史、
    /// 960 大图（首页 Hero 全宽×540pt、详情头图全宽×430pt、引导 Hero）。
    /// 调用方传任意 maxPixel 都收敛到三档，跨视图同档共享缓存、不重复下载；
    /// 小图不再按 480 解码（像素量约 1/4），大图不再拿 480 上采样发糊。
    static let tiers = [240, 480, 960]
    static func canonicalMaxPixel(_ requested: Int) -> Int {
        if requested <= 240 { return 240 }
        if requested <= 480 { return 480 }
        return 960
    }

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 96 * 1024 * 1024 // 96 MB 解码后像素上限
    }

    /// 精确或更高清档位命中（请求 240/480 时可直接复用已缓存的更大档，不重复解码）。
    func image(for url: URL, maxPixel: Int = 480) -> UIImage? {
        let tier = Self.canonicalMaxPixel(maxPixel)
        for candidate in Self.tiers where candidate >= tier {
            if let hit = cache.object(forKey: key(url: url, tier: candidate)) {
                return hit
            }
        }
        return nil
    }

    /// 展示层即时可用图：目标档就绪前直接复用已缓存的较小档（如 Hero/详情 960
    /// 就绪前先出 480 卡片图），零灰框闪烁并后台无缝升级到目标档。
    func bestAvailableImage(for url: URL, maxPixel: Int = 480) -> UIImage? {
        if let exact = image(for: url, maxPixel: maxPixel) {
            return exact
        }
        let tier = Self.canonicalMaxPixel(maxPixel)
        for candidate in Self.tiers.reversed() where candidate < tier {
            if let hit = cache.object(forKey: key(url: url, tier: candidate)) {
                return hit
            }
        }
        return nil
    }

    func store(_ image: UIImage, for url: URL, maxPixel: Int = 480) {
        let tier = Self.canonicalMaxPixel(maxPixel)
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: key(url: url, tier: tier), cost: max(cost, 1))
    }

    func removeAllForTests() {
        cache.removeAllObjects()
    }

    private func key(url: URL, tier: Int) -> NSString {
        "\(tier)|\(url.absoluteString)" as NSString
    }
}

/// 独立海报网络与解码管线：
/// - 统一 240 / 480 / 960 三档持久化缩略图缓存（`BingTVPosterThumbs`），跨页面 100% 共享、不受 CDN Cache-Control 影响；
/// - 冷启动支持首屏同步零灰框预热（<=4ms 硬预算）+ 并发 `.userInteractive` 本地盘预水合；
/// - 延迟后台建独立 URLSession（12 并发/域 + 120MB 磁盘 URLCache），冷启首帧零主线程 SQLite 初始化；
/// - in-flight 并发合并 + 64px 快速黑边探针（95%+ 无黑边海报零全图 CGContext.draw）；
/// - ImageIO 后台降采样 + `preparingForDisplay()` 后台解码，主线程零解码掉帧。
final class PosterImageLoader {
    static let shared = PosterImageLoader()

    private let sessionLock = NSLock()
    private var _session: URLSession?
    private let thumbDir: URL
    private let thumbWriteQueue = DispatchQueue(label: "app.marcomovie.poster.thumb", qos: .utility)
    private let prehydrateQueue = DispatchQueue(label: "app.marcomovie.poster.prehydrate",
                                                qos: .userInteractive,
                                                attributes: .concurrent)
    private static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        thumbDir = caches.appendingPathComponent("BingTVPosterThumbs", isDirectory: true)
        thumbWriteQueue.async { [thumbDir] in
            try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        }
    }

    private func getSession() -> URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let existing = _session { return existing }
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 12
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.requestCachePolicy = .returnCacheDataElseLoad
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let diskDir = caches.appendingPathComponent("BingTVPosterCache", isDirectory: true)
        config.urlCache = URLCache(
            memoryCapacity: 16 * 1024 * 1024,
            diskCapacity: 120 * 1024 * 1024,
            directory: diskDir
        )
        let created = URLSession(configuration: config)
        _session = created
        return created
    }

    private func thumbURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.hexTable[Int(byte >> 4)])
            bytes.append(Self.hexTable[Int(byte & 0x0f)])
        }
        let hex = String(decoding: bytes, as: UTF8.self)
        return thumbDir.appendingPathComponent("\(hex).jpg")
    }

    /// 磁盘成品缩略图是否已存在（含小档请求复用更大档成品图）。
    func hasDiskThumb(url: URL, maxPixel: Int = 480) -> Bool {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        for candidate in PosterImageCache.tiers where candidate >= tier {
            let file = thumbURL(for: "\(candidate)|\(url.absoluteString)")
            if FileManager.default.fileExists(atPath: file.path) { return true }
        }
        return false
    }

    /// 读磁盘成品图：目标档优先，其次更大档；返回实际命中的档位，
    /// 调用方按命中档入内存缓存，避免同一张大图在小档键下再存一份。
    private func readCachedThumbFromDisk(url: URL, tier: Int)
        -> (image: UIImage, tier: Int)? {
        for candidate in PosterImageCache.tiers where candidate >= tier {
            let file = thumbURL(for: "\(candidate)|\(url.absoluteString)")
            if let thumbData = try? Data(contentsOf: file),
               let fastImg = Self.decodePreparedThumb(data: thumbData) {
                return (fastImg, candidate)
            }
        }
        return nil
    }

    /// 同步快读本地成品缩略图并写入内存缓存（零网络、零 URLCache SQLite，仅用于冷启动首屏 Hero 零灰框直出）。
    @discardableResult
    func loadThumbSyncIfCached(url: URL, maxPixel: Int = 480) -> UIImage? {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        if let hit = PosterImageCache.shared.image(for: url, maxPixel: tier) {
            return hit
        }
        guard let hit = readCachedThumbFromDisk(url: url, tier: tier) else { return nil }
        PosterImageCache.shared.store(hit.image, for: url, maxPixel: hit.tier)
        return hit.image
    }

    /// 冷启动首屏预水合：前 `syncCount` 张（Hero 首图 + 接着看首卡）在严格时间预算内同步解码进内存
    /// 实现第 0 帧零灰框直出；其余首屏可见海报并发从本地 `BingTVPosterThumbs` 预读进内存（零网络）。
    func prehydrateVisibleFromDisk(urls: [String?],
                                   maxPixel: Int = 480,
                                   syncCount: Int = 2,
                                   syncBudgetMs: Double = 4.0) {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        var uniqueURLs: [URL] = []
        uniqueURLs.reserveCapacity(urls.count)
        var seen = Set<String>()
        for raw in urls {
            guard let url = PosterView.normalizedURL(raw),
                  seen.insert(url.absoluteString).inserted else { continue }
            if PosterImageCache.shared.image(for: url, maxPixel: tier) == nil {
                uniqueURLs.append(url)
            }
        }
        guard !uniqueURLs.isEmpty else { return }

        let deadline = CFAbsoluteTimeGetCurrent() + syncBudgetMs / 1000.0
        var asyncStart = 0
        for idx in 0..<min(syncCount, uniqueURLs.count) {
            if idx > 0 && CFAbsoluteTimeGetCurrent() >= deadline { break }
            _ = loadThumbSyncIfCached(url: uniqueURLs[idx], maxPixel: tier)
            asyncStart = idx + 1
        }
        guard asyncStart < uniqueURLs.count else { return }
        let remaining = Array(uniqueURLs[asyncStart...])
        prehydrateQueue.async { [weak self] in
            guard let self else { return }
            DispatchQueue.concurrentPerform(iterations: remaining.count) { i in
                let url = remaining[i]
                if PosterImageCache.shared.image(for: url, maxPixel: tier) != nil { return }
                if let hit = self.readCachedThumbFromDisk(url: url, tier: tier) {
                    PosterImageCache.shared.store(hit.image, for: url, maxPixel: hit.tier)
                }
            }
        }
    }

    /// 定期裁剪本地成品缩略图缓存上限（由 AppDelegate 启动 3s 后后台触发，LRU 淘汰最久未访问文件）。
    @discardableResult
    func trimDiskThumbCacheIfNeeded(maxBytes: Int64 = 80 * 1024 * 1024, maxFiles: Int = 2000) -> Int {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: thumbDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0
        for fileURL in urls {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentAccessDate ?? values?.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append((fileURL, size, date))
        }
        guard totalBytes > maxBytes || entries.count > maxFiles else { return 0 }

        entries.sort { $0.date < $1.date }
        let targetBytes = Int64(Double(maxBytes) * 0.8)
        let targetFiles = Int(Double(maxFiles) * 0.8)
        var remainingFiles = entries.count
        var removed = 0
        for entry in entries {
            if totalBytes <= targetBytes && remainingFiles <= targetFiles { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
                remainingFiles -= 1
                removed += 1
            }
        }
        return removed
    }

    func load(url: URL, maxPixel: Int = 480) async -> UIImage? {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        if let hit = PosterImageCache.shared.image(for: url, maxPixel: tier) {
            return hit
        }
        let key = "\(tier)|\(url.absoluteString)"
        let sharedTask: Task<UIImage?, Never> = lock.withLock {
            if let existing = inFlight[key] {
                return existing
            }
            let thumbFile = thumbURL(for: key)
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                // L2 成品缩略图快速命中（含小档复用大档）：已降采样且已去黑边（~15-30KB），零网络免重解码。
                if let hit = self.readCachedThumbFromDisk(url: url, tier: tier) {
                    PosterImageCache.shared.store(hit.image, for: url, maxPixel: hit.tier)
                    return hit.image
                }
                // 插件源封面解密标记（#hgdecrypt=<pluginId>）：请求前剥离
                // fragment，按 manifest 声明加请求头并 AES-128-CBC 解密。
                // 存量收藏/历史里的旧封面 URL 也在此按当前 manifest 媒体
                // 白名单复核，不合规直接占位、不发请求；重定向逐跳同校验。
                var requestURL = url
                var decryptSpec: (key: Data, iv: Data, headers: [String: String])?
                var pluginSession: URLSession?
                if let fragment = url.fragment, fragment.hasPrefix("hgdecrypt=") {
                    let pluginId = String(fragment.dropFirst("hgdecrypt=".count))
                    guard let policy = HGPluginStore.mediaPolicy(id: pluginId),
                          policy.isAllowedMedia(url) else { return nil }
                    decryptSpec = HGPluginStore.imageDecrypt(id: pluginId)
                    var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    comps?.fragment = nil
                    if let stripped = comps?.url { requestURL = stripped }
                    let config = URLSessionConfiguration.ephemeral
                    config.timeoutIntervalForRequest = 10
                    pluginSession = URLSession(
                        configuration: config,
                        delegate: HGPluginCoverRedirectGuard(policy: policy),
                        delegateQueue: nil)
                }
                defer { pluginSession?.finishTasksAndInvalidate() }
                let session = pluginSession ?? self.getSession()
                var request = URLRequest(url: requestURL)
                request.timeoutInterval = 10
                request.cachePolicy = .returnCacheDataElseLoad
                if url.host?.contains("doubanio.com") == true {
                    request.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
                }
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                                 forHTTPHeaderField: "User-Agent")
                if let decryptSpec {
                    for (k, v) in decryptSpec.headers {
                        request.setValue(v, forHTTPHeaderField: k)
                    }
                }
                do {
                    let (rawData, response) = try await session.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        return nil
                    }
                    var data = rawData
                    if let decryptSpec,
                       let decrypted = HGPluginStore.aes128CBCDecrypt(
                           rawData, key: decryptSpec.key, iv: decryptSpec.iv) {
                        data = decrypted
                    }
                    guard let image = Self.decodeDownsampled(data: data, maxPixel: tier) else {
                        return nil
                    }
                    PosterImageCache.shared.store(image, for: url, maxPixel: tier)
                    // 后台持久化轻量成品图（不透明写 JPEG ~20KB，含透明通道写 PNG，100% 跨重启持久化）。
                    self.persistThumbAsync(image: image, to: thumbFile)
                    return image
                } catch {
                    return nil
                }
            }
            inFlight[key] = task
            return task
        }

        let result = await sharedTask.value
        lock.withLock {
            if inFlight[key] == sharedTask {
                inFlight[key] = nil
            }
        }
        return result
    }

    /// 供测试直接写入成品缩略图并同步落盘验证跨重启与跨尺寸命中。
    func persistThumbSyncForTests(_ image: UIImage, for url: URL, maxPixel: Int = 480) {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        let file = thumbURL(for: "\(tier)|\(url.absoluteString)")
        thumbWriteQueue.sync {
            try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
            if let data = Self.encodedThumbData(for: image) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    func removeDiskThumbForTests(url: URL, maxPixel: Int = 480) {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        let file = thumbURL(for: "\(tier)|\(url.absoluteString)")
        thumbWriteQueue.sync {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func persistThumbAsync(image: UIImage, to fileURL: URL) {
        thumbWriteQueue.async { [thumbDir] in
            guard let encoded = Self.encodedThumbData(for: image) else { return }
            if (try? encoded.write(to: fileURL, options: .atomic)) == nil {
                try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
                try? encoded.write(to: fileURL, options: .atomic)
            }
        }
    }

    private static func encodedThumbData(for image: UIImage) -> Data? {
        if let alpha = image.cgImage?.alphaInfo {
            switch alpha {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                // 极少数透明海报保留 PNG 字节（ImageIO 按魔数识别解码），同样 100% 落盘持久化。
                if imageHasActualTransparency(image.cgImage) {
                    return image.pngData()
                }
            default:
                break
            }
        }
        return image.jpegData(compressionQuality: 0.85)
    }

    private static func imageHasActualTransparency(_ cg: CGImage?) -> Bool {
        guard let cg else { return false }
        let w = min(cg.width, 16), h = min(cg.height, 16)
        guard w > 0, h > 0 else { return false }
        var px = [UInt8](repeating: 255, count: w * h * 4)
        guard let ctx = CGContext(
            data: &px, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var i = 3
        while i < px.count {
            if px[i] < 245 { return true }
            i += 4
        }
        return false
    }

    private static func decodePreparedThumb(data: Data) -> UIImage? {
        let cfData = data as CFData
        let opts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        if let src = CGImageSourceCreateWithData(cfData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) {
            let ui = UIImage(cgImage: cg)
            return ui.preparingForDisplay() ?? ui
        }
        guard let ui = UIImage(data: data) else { return nil }
        return ui.preparingForDisplay() ?? ui
    }

    /// 后台预取海报落盘（已命中内存或本地成品缩略图的自动跳过，零冗余解码与请求）。
    func prefetch(urls: [String?], maxPixel: Int = 480) {
        let tier = PosterImageCache.canonicalMaxPixel(maxPixel)
        var seen = Set<String>()
        for raw in urls {
            guard let url = PosterView.normalizedURL(raw),
                  seen.insert(url.absoluteString).inserted else { continue }
            if PosterImageCache.shared.image(for: url, maxPixel: tier) != nil { continue }
            if hasDiskThumb(url: url, maxPixel: tier) { continue }
            Task.detached(priority: .utility) {
                _ = await PosterImageLoader.shared.load(url: url, maxPixel: tier)
            }
        }
    }

    /// ImageIO 降采样解码（长边 ≤ maxPixel）；内部可见供单测断言尺寸。
    static func decodeDownsampled(data: Data, maxPixel: Int) -> UIImage? {
        let cfData = data as CFData
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(cfData, sourceOptions as CFDictionary) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                let ui = UIImage(cgImage: croppingBorder(cgImage))
                return ui.preparingForDisplay() ?? ui
            }
        }
        // ImageIO 失败回退也必须降采样：原实现整图原尺寸解码入缓存，
        // 一张 2000×3000 原图占约 24MB 且滚动时主线程外仍掉帧。
        // preparingThumbnail 按长边 maxPixel 缩放（不放大），再裁黑边。
        guard let fallback = UIImage(data: data) else { return nil }
        let longest = max(fallback.size.width, fallback.size.height)
        let scaled: UIImage
        if longest > CGFloat(maxPixel), longest > 0 {
            let ratio = CGFloat(maxPixel) / longest
            let target = CGSize(width: fallback.size.width * ratio,
                                height: fallback.size.height * ratio)
            scaled = fallback.preparingThumbnail(of: target) ?? fallback
        } else {
            scaled = fallback
        }
        if let cgImage = scaled.cgImage {
            let cropped = UIImage(cgImage: croppingBorder(cgImage),
                                  scale: scaled.scale,
                                  orientation: scaled.imageOrientation)
            return cropped.preparingForDisplay() ?? cropped
        }
        return scaled.preparingForDisplay() ?? scaled
    }

    /// 裁掉海报自带的像素黑边/透明边（源站海报常见 letterbox 黑边）：
    /// 先用 <=64px 极小探针（仅 <=16KB，耗时 <0.05ms）探测 4 条最外边；
    /// 95%+ 无黑边海报零分配直接原样返回，省去整图 1–5.5MB RGBA 缓冲与全图 CGContext.draw！
    private static func croppingBorder(_ image: CGImage) -> CGImage {
        let width = image.width, height = image.height
        guard width >= 8, height >= 8 else { return image }
        if width > 64 || height > 64 {
            let scale = min(64.0 / Double(width), 64.0 / Double(height))
            let pw = max(8, Int((Double(width) * scale).rounded()))
            let ph = max(8, Int((Double(height) * scale).rounded()))
            if !hasAnyBorderEdge(image, probeWidth: pw, probeHeight: ph) {
                return image
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        // 翻转 CTM 使像素缓冲第 0 行 = 图像顶行，与 cgImage.cropping
        // 的左上原点坐标一致，上下黑边不对称时不裁反。
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 预乘 alpha 下近黑判定：透明像素 RGB 被压到 0，先判 alpha；
        // 半透明像素按 alpha 还原亮度再判，避免深色半透明误判为黑边。
        func isBorderPixel(_ offset: Int) -> Bool {
            let alpha = Int(pixels[offset + 3])
            if alpha <= 16 { return true }
            let limit = 16 * alpha / 255
            return Int(pixels[offset]) <= limit
                && Int(pixels[offset + 1]) <= limit
                && Int(pixels[offset + 2]) <= limit
        }
        func rowIsBorder(_ y: Int) -> Bool {
            var border = 0
            let base = y * width * 4
            for x in 0..<width where isBorderPixel(base + x * 4) { border += 1 }
            return border * 100 >= width * 98
        }
        func columnIsBorder(_ x: Int, top: Int, bottom: Int) -> Bool {
            var border = 0
            let rows = bottom - top
            guard rows > 0 else { return false }
            for y in top..<bottom where isBorderPixel((y * width + x) * 4) { border += 1 }
            return border * 100 >= rows * 98
        }

        let maxCropY = height / 4, maxCropX = width / 4
        var top = 0
        while top < maxCropY, rowIsBorder(top) { top += 1 }
        var bottom = height
        while height - bottom < maxCropY, bottom > top, rowIsBorder(bottom - 1) { bottom -= 1 }
        var left = 0
        while left < maxCropX, columnIsBorder(left, top: top, bottom: bottom) { left += 1 }
        var right = width
        while width - right < maxCropX, right > left,
              columnIsBorder(right - 1, top: top, bottom: bottom) { right -= 1 }

        guard top > 0 || bottom < height || left > 0 || right < width,
              right - left >= 8, bottom - top >= 8,
              let cropped = image.cropping(to: CGRect(x: left, y: top,
                                                       width: right - left,
                                                       height: bottom - top))
        else { return image }
        return cropped
    }

    /// 64px 轻量探针：仅检查最外圈 4 条边是否存在 ≥90% 近黑/近透明像素（宽松阈值防漏裁，零误杀）。
    private static func hasAnyBorderEdge(_ image: CGImage, probeWidth pw: Int, probeHeight ph: Int) -> Bool {
        var pixels = [UInt8](repeating: 0, count: pw * ph * 4)
        guard let ctx = CGContext(
            data: &pixels, width: pw, height: ph,
            bitsPerComponent: 8, bytesPerRow: pw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return true }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        func isDark(_ offset: Int) -> Bool {
            let a = Int(pixels[offset + 3])
            if a <= 24 { return true }
            let limit = 24 * a / 255
            return Int(pixels[offset]) <= limit
                && Int(pixels[offset + 1]) <= limit
                && Int(pixels[offset + 2]) <= limit
        }
        // 顶边与底边
        for y in [0, ph - 1] {
            var count = 0
            let base = y * pw * 4
            for x in 0..<pw where isDark(base + x * 4) { count += 1 }
            if count * 100 >= pw * 90 { return true }
        }
        // 左边与右边
        for x in [0, pw - 1] {
            var count = 0
            for y in 0..<ph where isDark((y * pw + x) * 4) { count += 1 }
            if count * 100 >= ph * 90 { return true }
        }
        return false
    }
}

// MARK: - 海报图

/// 海报图：init 一次性预归一化 URL + 同步命中内存缓存零首帧闪烁 + 后台降采样解码。
struct PosterView: View {
    let urlString: String?
    let fillFrame: Bool
    let cornerRadius: CGFloat
    /// 最大解码像素边长（小图行 240、常规海报卡 480、Hero/详情头图 960；任意值收敛三档）。
    let maxPixel: Int
    /// 海报图加载完成回调（缓存命中也回调），详情页据此提取主色做背景融合。
    let onImageLoaded: ((UIImage) -> Void)?
    private let url: URL?
    private let urlKey: String?

    init(urlString: String?,
         fillFrame: Bool = false,
         cornerRadius: CGFloat = MMDesign.Radius.poster,
         maxPixel: Int = 480,
         onImageLoaded: ((UIImage) -> Void)? = nil) {
        self.urlString = urlString
        self.fillFrame = fillFrame
        self.cornerRadius = cornerRadius
        self.maxPixel = maxPixel
        self.onImageLoaded = onImageLoaded
        let parsed = Self.normalizedURL(urlString)
        self.url = parsed
        self.urlKey = parsed?.absoluteString
    }

    /// 海报 URL 归一化：源站常给带空白/引号、`//host/...` 协议相对、
    /// 无 scheme 的裸域名或含空格的地址，未归一化时 URL(string:) 直接
    /// 失败或请求错地址，海报整片空白/黑框。统一 trim、去包裹引号、
    /// 补 https、空格转 %20；归一化结果同时作缓存键与 task 身份，
    /// 同图不同写法只下一次、cell 复用换图判定也以归一化为准。
    static func normalizedURL(_ raw: String?) -> URL? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        if text.count >= 2,
           (text.hasPrefix("\"") && text.hasSuffix("\""))
            || (text.hasPrefix("'") && text.hasSuffix("'")) {
            text = String(text.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("//") {
            text = "https:" + text
        } else if !text.contains("://") {
            // 裸域名/路径（如 img.example.com/a.jpg）：补 https；
            // 纯相对路径无 host 可补，放弃（占位图兜底）。
            guard text.contains(".") else { return nil }
            text = "https://" + text
        }
        text = text.replacingOccurrences(of: " ", with: "%20")
        // scheme 白名单：file/javascript/data 等非 http 海报地址拒绝。
        if let url = URL(string: text), url.host != nil,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return url
        }
        // 路径含中文等非 ASCII 时 URL(string:) 直接失败，编码后重试。
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
              let url = URL(string: encoded), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }
        return url
    }

    @State private var loadedImage: UIImage? = nil
    /// loadedImage 对应的 URL：cell 复用换条目时 body 先于 task
    /// 重渲染，旧图不得冒充新条目（串图），只认 URL 一致的图。
    @State private var loadedURLString: String? = nil
    @State private var loadFailed = false

    private var displayImage: UIImage? {
        if let loadedImage, loadedURLString == urlKey {
            return loadedImage
        }
        if let url { return PosterImageCache.shared.bestAvailableImage(for: url, maxPixel: maxPixel) }
        return nil
    }

    var body: some View {
        Group {
            if let image = displayImage {
                Color.clear
                    .overlay {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
            } else if loadFailed || url == nil {
                placeholder
            } else {
                placeholderGradient
            }
        }
        // 透明海报透底：图层下垫 bgSubtle，透明边/半透明图不露页面底色黑框。
        .background(MMDesign.bgSubtle)
        .task(id: urlKey) { await load() }
        .modifier(PosterAspectModifier(fillFrame: fillFrame))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            if cornerRadius > 0 {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(MMDesign.hairline, lineWidth: 0.5)
            }
        }
    }

    private func load() async {
        // URL 变化（cell 复用/刷新换图）：仅在确实换 URL 时清旧图，避免同图重触发闪烁。
        if loadedURLString != urlKey {
            loadedImage = nil
            loadedURLString = nil
        }
        loadFailed = false
        guard let url, let requested = urlKey else { return }
        if let cached = PosterImageCache.shared.image(for: url, maxPixel: maxPixel) {
            loadedImage = cached
            loadedURLString = requested
            onImageLoaded?(cached)
            return
        }
        // 详情大图（960）未就绪前，先用已缓存的 480 图回传主色提取，同时后台无缝拉取 960。
        if let preview = PosterImageCache.shared.bestAvailableImage(for: url, maxPixel: maxPixel) {
            onImageLoaded?(preview)
        }
        let image = await PosterImageLoader.shared.load(url: url, maxPixel: maxPixel)
        guard !Task.isCancelled, requested == self.urlKey else { return }
        if let image {
            loadedImage = image
            loadedURLString = requested
            onImageLoaded?(image)
        } else if PosterImageCache.shared.bestAvailableImage(for: url, maxPixel: maxPixel) == nil {
            loadFailed = true
        }
    }

    private var placeholderGradient: some View {
        MMDesign.bgSubtle
    }

    private var placeholder: some View {
        ZStack {
            placeholderGradient
            Image(systemName: "film")
                .font(MMDesign.Typography.scaled(size: 26, weight: .light, relativeTo: .title2))
                .foregroundColor(MMDesign.textTertiary)
                .mmDecorative()
        }
    }
}

/// 填充容器模式绝不挂 `.aspectRatio(nil, contentMode: .fit)`（SwiftUI 会按子图固有比例 fit 留白边）。
private struct PosterAspectModifier: ViewModifier {
    let fillFrame: Bool
    func body(content: Content) -> some View {
        if fillFrame {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content.aspectRatio(Theme.posterAspectRatio, contentMode: .fit)
        }
    }
}

// MARK: - 媒体卡片

/// 海报墙卡片：海报（备注角标压左下渐变）+ 标题 + 年份/地区。
/// isShortDrama 为真时海报左上打「短剧」形态徽标（影视流里
/// 混入的短剧明示形态，不隐藏入口；判定见 ShortDramaFormPolicy）。
struct MediaCard: View {
    let item: MediaItem
    var isShortDrama: Bool = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var textSpacing: CGFloat = 9

    var body: some View {
        VStack(alignment: .leading, spacing: textSpacing) {
            PosterView(urlString: item.posterURL, maxPixel: 420)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        if isShortDrama { ShortDramaBadge() }
                        DoubanRatingBadge(title: item.title, year: item.year, compact: true)
                    }
                    .padding(6)
                }
                .overlay(alignment: .bottom) {
                    if let remarks = item.remarks, !remarks.isEmpty {
                        HStack {
                            Text(remarks)
                                .font(MMDesign.Typography.badge)
                                .foregroundColor(.white)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 14)
                        .padding(.bottom, 6)
                        .background(
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.72)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(
                            RoundedRectangle(cornerRadius: MMDesign.Radius.poster)
                        )
                    }
                }
                // 海报、评分角标和备注条是视觉层；朗读信息统一合并到卡片标签，
                // 避免 VoiceOver 在同一条目上停留多次或读出占位图标。
                .mmDecorative()
            Text(item.title)
                .font(Theme.cardTitleFont)
                .foregroundColor(Theme.primaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
            Text(subtitle)
                .font(Theme.cardSubtitleFont)
                .foregroundColor(Theme.tertiaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(voiceOverLabel)
    }

    private var voiceOverLabel: String {
        [isShortDrama ? "短剧" : nil, item.title,
         subtitle == " " ? nil : subtitle, item.remarks]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "，")
    }

    private var subtitle: String {
        let parts = [item.year, item.area, item.typeName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

// MARK: - 媒体网格

/// 海报网格。destination 决定点条目跳到哪（通常 DetailView）。
struct MediaGrid<Destination: View>: View {
    let items: [MediaItem]
    /// 短剧形态判定（调用方带源/分类上下文）；默认不标。
    var isShortDrama: (MediaItem) -> Bool = { _ in false }
    let destination: (MediaItem) -> Destination

    init(items: [MediaItem],
         isShortDrama: @escaping (MediaItem) -> Bool = { _ in false },
         destination: @escaping (MediaItem) -> Destination) {
        self.items = items
        self.isShortDrama = isShortDrama
        self.destination = destination
    }

    @Namespace private var zoomNamespace
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var rowSpacing: CGFloat = 20

    private var columns: [GridItem] {
        let count = MMDesign.Layout.mediaGridColumnCount(
            isRegularWidth: horizontalSizeClass == .regular,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        return Array(repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                     count: count)
    }

    var body: some View {
        let uniqueItems = MediaItemDedup.unique(items)
        let keys = MediaItemDedup.renderKeys(uniqueItems)
        LazyVGrid(columns: columns, spacing: rowSpacing) {
            ForEach(Array(zip(keys, uniqueItems)), id: \.0) { _, item in
                NavigationLink {
                    destination(item)
                        .mmZoomTransition(id: item.id, namespace: zoomNamespace)
                } label: {
                    MediaCard(item: item, isShortDrama: isShortDrama(item))
                        .mmZoomSource(id: item.id, namespace: zoomNamespace)
                }
                .buttonStyle(MMPressStyle(scale: 0.97))
                .accessibilityHint("打开详情")
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .mmReadableContentWidth()
    }
}

// MARK: - 上拉加载哨兵

struct MMLoadMoreFooter: View {
    let isLoadingMore: Bool
    let hasMore: Bool
    var loadFailed: Bool = false
    var endText: String = "已经到底了"
    let action: () -> Void

    @State private var isNearViewport = false

    private var voiceOverLabel: String {
        if isLoadingMore { return "正在加载更多" }
        if loadFailed { return "加载失败" }
        if hasMore { return "加载更多" }
        return endText
    }

    var body: some View {
        Button {
            if hasMore && !isLoadingMore { action() }
        } label: {
            HStack(spacing: 8) {
                if isLoadingMore {
                    ProgressView().scaleEffect(0.85).mmDecorative()
                    Text("加载中…")
                } else if loadFailed {
                    Image(systemName: "arrow.clockwise").mmDecorative()
                    Text("加载失败，点按重试")
                } else if hasMore {
                    Text("上拉加载更多")
                } else {
                    Text(endText)
                }
            }
            .font(MMDesign.Typography.scaled(size: 13, weight: .medium, relativeTo: .footnote))
            .foregroundColor(MMDesign.textTertiary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle(scale: 0.99))
        .disabled(isLoadingMore || !hasMore)
        .accessibilityLabel(voiceOverLabel)
        .accessibilityHint(loadFailed ? "轻点两下重新加载" : (hasMore && !isLoadingMore ? "轻点两下加载更多" : ""))
        .accessibilityAddTraits(isLoadingMore ? [.updatesFrequently] : [])
        // 配合外层 LazyVStack：仅在页脚真正滚入视口附近时触发一次 onAppear，滚动全程零 GeometryReader 几何计算。
        .onAppear {
            isNearViewport = true
            if hasMore && !isLoadingMore && !loadFailed { action() }
        }
        .onDisappear {
            isNearViewport = false
        }
        .onChange(of: isLoadingMore) { loading in
            // 一页加载完页脚仍在屏幕内：继续下一页（短列表自动填满）；
            // loadFailed 时不自动重试，避免失败无限循环（点按可手动重试）。
            if !loading && isNearViewport && hasMore && !loadFailed { action() }
        }
        .onChange(of: hasMore) { more in
            if more && isNearViewport && !isLoadingMore && !loadFailed { action() }
        }
    }
}

// MARK: - 空状态 / 加载 / 分区标题

struct EmptyStateView: View {
    let title: String
    var message: String? = nil
    var systemImage: String = "tray"
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @ScaledMetric(relativeTo: .body) private var stackSpacing: CGFloat = 14
    @ScaledMetric(relativeTo: .body) private var iconDiameter: CGFloat = MMDesign.Layout.emptyStateIconDiameter

    var body: some View {
        VStack(spacing: stackSpacing) {
            ZStack {
                Circle()
                    .fill(MMDesign.bgSubtle)
                    .frame(width: min(iconDiameter, 96), height: min(iconDiameter, 96))
                    .overlay(Circle().strokeBorder(MMDesign.cardBorder, lineWidth: 0.75))
                Image(systemName: systemImage)
                    .font(MMDesign.Typography.scaled(size: 30, weight: .light, relativeTo: .title))
                    .foregroundColor(MMDesign.textSecondary)
            }
            .mmDecorative()
            Text(title)
                .font(MMDesign.Typography.sectionTitle)
                .foregroundColor(Theme.primaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .mmAccessibilityHeader()
            if let message = message, !message.isEmpty {
                Text(message)
                    .font(MMDesign.Typography.body)
                    .foregroundColor(MMDesign.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle = actionTitle, let action = action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(MMDesign.Typography.scaled(size: 15, weight: .semibold, relativeTo: .body))
                        .foregroundColor(MMDesign.onInk)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: MMDesign.Layout.minimumTouchTarget,
                               minHeight: MMDesign.Layout.primaryButtonHeight)
                        .padding(.horizontal, 28)
                        .background(MMDesign.ink, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .padding(.top, 4)
                .accessibilityLabel(actionTitle)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.vertical, 24)
        .frame(maxWidth: MMDesign.Layout.emptyStateContentMaxWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoadingView: View {
    var message: String = "加载中…"
    @ScaledMetric(relativeTo: .body) private var stackSpacing: CGFloat = 14

    var body: some View {
        VStack(spacing: stackSpacing) {
            ProgressView()
                .tint(MMDesign.textTertiary)
                .scaleEffect(1.15)
                .mmDecorative()
            Text(message)
                .font(MMDesign.Typography.body)
                .foregroundColor(MMDesign.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.vertical, 24)
        .frame(maxWidth: MMDesign.Layout.emptyStateContentMaxWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(MMDesign.Typography.sectionTitle)
                .tracking(-0.5)
                .foregroundColor(Theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .mmAccessibilityHeader()
            Spacer(minLength: 8)
            if let subtitle = subtitle, !subtitle.isEmpty {
                if let action {
                    Button(action: action) {
                        HStack(spacing: 3) {
                            Text(subtitle)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.right")
                                .font(MMDesign.Typography.scaled(size: 11, weight: .semibold, relativeTo: .caption))
                                .mmDecorative()
                        }
                        .font(MMDesign.Typography.scaled(size: 13, weight: .medium, relativeTo: .footnote))
                        .foregroundColor(Theme.tertiaryText)
                        .padding(.leading, 8)
                        .mmMinimumTouchTarget()
                    }
                    .buttonStyle(MMPressStyle(scale: 0.96))
                    .accessibilityLabel(subtitle)
                    .accessibilityHint(title)
                } else {
                    Text(subtitle)
                        .font(MMDesign.Typography.scaled(size: 13, weight: .medium, relativeTo: .footnote))
                        .foregroundColor(Theme.tertiaryText)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .mmReadableContentWidth()
    }
}

// MARK: - 海报主色提取（详情背景取色融合）

enum PosterColorExtractor {
    private static let cache: NSCache<NSString, UIColor> = {
        let c = NSCache<NSString, UIColor>()
        c.countLimit = 160
        return c
    }()

    static func cachedColor(for cacheKey: String) -> Color? {
        cache.object(forKey: cacheKey as NSString).map(Color.init)
    }

    static func dominantColor(for image: UIImage, cacheKey: String) -> Color? {
        if let cached = cache.object(forKey: cacheKey as NSString) {
            return Color(cached)
        }
        guard let color = extract(image) else { return nil }
        cache.setObject(color, forKey: cacheKey as NSString)
        return Color(color)
    }

    /// 后台线程提取主色，避免在主线程阻塞渲染。
    static func dominantColorAsync(for image: UIImage, cacheKey: String) async -> Color? {
        if let cached = cache.object(forKey: cacheKey as NSString) {
            return Color(cached)
        }
        return await Task.detached(priority: .utility) { () -> Color? in
            guard let color = extract(image) else { return nil }
            cache.setObject(color, forKey: cacheKey as NSString)
            return Color(color)
        }.value
    }

    private struct Bucket {
        var count = 0
        var r = 0.0, g = 0.0, b = 0.0
        var score = 0.0
    }

    private static func extract(_ image: UIImage) -> UIColor? {
        guard let cgImage = image.cgImage else { return nil }
        let width = 24, height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var buckets: [Int: Bucket] = [:]
        var fallback = Bucket()
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[offset + 3]) / 255
            guard alpha > 0.5 else { continue }
            let r = min(1, Double(pixels[offset]) / 255 / alpha)
            let g = min(1, Double(pixels[offset + 1]) / 255 / alpha)
            let b = min(1, Double(pixels[offset + 2]) / 255 / alpha)
            fallback.count += 1
            fallback.r += r; fallback.g += g; fallback.b += b

            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            guard luminance > 0.03, luminance < 0.97 else { continue }
            let maxC = max(r, g, b), minC = min(r, g, b)
            let saturation = maxC == 0 ? 0 : (maxC - minC) / maxC
            let key = (Int(r * 15) << 8) | (Int(g * 15) << 4) | Int(b * 15)
            var bucket = buckets[key] ?? Bucket()
            bucket.count += 1
            bucket.r += r; bucket.g += g; bucket.b += b
            bucket.score += 0.35 + saturation
            buckets[key] = bucket
        }

        let chosen: Bucket
        if let best = buckets.values.max(by: { $0.score < $1.score }), best.count > 0 {
            chosen = best
        } else if fallback.count > 0 {
            chosen = fallback
        } else {
            return nil
        }
        let n = Double(chosen.count)
        let base = UIColor(red: chosen.r / n, green: chosen.g / n,
                           blue: chosen.b / n, alpha: 1)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alp: CGFloat = 0
        guard base.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alp) else {
            return base
        }
        let normalizedSat = sat < 0.08 ? sat : min(sat * 1.15, 0.85)
        let normalizedBri = min(max(bri, 0.22), 0.52)
        return UIColor(hue: hue, saturation: normalizedSat,
                       brightness: normalizedBri, alpha: 1)
    }
}

extension Color {
    /// 按系数压暗（RGB 等比缩放），详情背景渐变各档色由此派生。
    func mmDimmed(_ factor: Double) -> Color {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return self }
        let f = CGFloat(min(max(factor, 0), 1))
        return Color(red: Double(r * f), green: Double(g * f),
                     blue: Double(b * f), opacity: Double(a))
    }
}
