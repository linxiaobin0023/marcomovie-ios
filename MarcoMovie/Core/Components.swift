import ImageIO
import SwiftUI
import UIKit

// MARK: - 专业零依赖图片管道（独立大连接池 + 180MB 磁盘缓存 + 请求去重 + 后台降采样解码）

/// 海报内存缓存（带像素成本上限与系统内存警告自动回收）。
final class PosterImageCache {
    static let shared = PosterImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 240
        cache.totalCostLimit = 64 * 1024 * 1024 // 64 MB 解码后像素上限
    }

    func image(for url: URL, maxPixel: Int = 480) -> UIImage? {
        cache.object(forKey: key(url: url, maxPixel: maxPixel))
            ?? (maxPixel <= 480 ? cache.object(forKey: key(url: url, maxPixel: 960)) : nil)
    }

    func store(_ image: UIImage, for url: URL, maxPixel: Int = 480) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: key(url: url, maxPixel: maxPixel), cost: max(cost, 1))
    }

    private func key(url: URL, maxPixel: Int) -> NSString {
        "\(maxPixel)|\(url.absoluteString)" as NSString
    }
}

/// 独立海报网络与解码管线：
/// - 独立 URLSession（12 并发/域 + 180MB 磁盘 URLCache），不被豆瓣/引擎请求阻塞；
/// - in-flight 并发合并，详情页多集复用同海报只下一次；
/// - ImageIO 后台按目标尺寸降采样 + `preparingForDisplay()` 后台解码，主线程零解码掉帧。
final class PosterImageLoader {
    static let shared = PosterImageLoader()

    private let session: URLSession
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 12
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.requestCachePolicy = .returnCacheDataElseLoad
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let diskDir = caches.appendingPathComponent("BingTVPosterCache", isDirectory: true)
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 180 * 1024 * 1024,
            directory: diskDir
        )
        session = URLSession(configuration: config)
    }

    func load(url: URL, maxPixel: Int = 480) async -> UIImage? {
        if let hit = PosterImageCache.shared.image(for: url, maxPixel: maxPixel) {
            return hit
        }
        let key = "\(maxPixel)|\(url.absoluteString)"
        let sharedTask: Task<UIImage?, Never> = lock.withLock {
            if let existing = inFlight[key] {
                return existing
            }
            let task = Task.detached(priority: .userInitiated) { [session] () -> UIImage? in
                var request = URLRequest(url: url)
                request.timeoutInterval = 10
                request.cachePolicy = .returnCacheDataElseLoad
                if url.host?.contains("doubanio.com") == true {
                    request.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
                }
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                                 forHTTPHeaderField: "User-Agent")
                do {
                    let (data, response) = try await session.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        return nil
                    }
                    guard let image = Self.decodeDownsampled(data: data, maxPixel: maxPixel) else {
                        return nil
                    }
                    PosterImageCache.shared.store(image, for: url, maxPixel: maxPixel)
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

    /// 后台预取海报（不阻塞主流程）。
    func prefetch(urls: [String?], maxPixel: Int = 480) {
        for raw in urls {
            guard let url = PosterView.normalizedURL(raw) else { continue }
            if PosterImageCache.shared.image(for: url, maxPixel: maxPixel) != nil { continue }
            Task.detached(priority: .utility) {
                _ = await PosterImageLoader.shared.load(url: url, maxPixel: maxPixel)
            }
        }
    }

    private static func decodeDownsampled(data: Data, maxPixel: Int) -> UIImage? {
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
        guard let fallback = UIImage(data: data) else { return nil }
        if let cgImage = fallback.cgImage {
            let cropped = UIImage(cgImage: croppingBorder(cgImage),
                                  scale: fallback.scale,
                                  orientation: fallback.imageOrientation)
            return cropped.preparingForDisplay() ?? cropped
        }
        return fallback.preparingForDisplay() ?? fallback
    }

    /// 裁掉海报自带的像素黑边/透明边（源站海报常见 letterbox 黑边，
    /// scaledToFill 后仍露黑框）：逐行/列扫描，某行/列 ≥98% 像素为
    /// 近黑（各通道 ≤16）或近透明（alpha ≤16）才算边；单边最多裁
    /// 该维度 25%，整图皆边/裁后为空则原样返回，绝不误裁正常海报。
    /// 在后台解码线程执行，扫描降采样后像素（≤960 边）开销可忽略。
    private static func croppingBorder(_ image: CGImage) -> CGImage {
        let width = image.width, height = image.height
        guard width >= 8, height >= 8 else { return image }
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
}

// MARK: - 海报图

/// 海报图：同步命中内存缓存零首帧闪烁 + 后台降采样解码 + 独立大磁盘缓存。
struct PosterView: View {
    let urlString: String?
    var fillFrame: Bool = false
    var cornerRadius: CGFloat = MMDesign.Radius.poster
    /// 最大解码像素边长（常规海报卡 480，Hero/详情头图可传 960）。
    var maxPixel: Int = 480
    /// 海报图加载完成回调（缓存命中也回调），详情页据此提取主色做背景融合。
    var onImageLoaded: ((UIImage) -> Void)? = nil

    private var url: URL? { Self.normalizedURL(urlString) }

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
        if let loadedImage, loadedURLString == url?.absoluteString {
            return loadedImage
        }
        if let url { return PosterImageCache.shared.image(for: url, maxPixel: maxPixel) }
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
                    .clipped()
            } else if loadFailed || url == nil {
                placeholder
            } else {
                placeholderGradient
            }
        }
        // 透明海报透底：图层下垫 bgSubtle，透明边/半透明图不露页面底色黑框。
        .background(MMDesign.bgSubtle)
        .task(id: url?.absoluteString) { await load() }
        .modifier(PosterAspectModifier(fillFrame: fillFrame))
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            if cornerRadius > 0 {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(MMDesign.hairline, lineWidth: 0.5)
            }
        }
    }

    private func load() async {
        // URL 变化（cell 复用/刷新换图）：先清旧图，避免旧海报冒充新条目。
        loadedImage = nil
        loadedURLString = nil
        loadFailed = false
        guard let url else { return }
        let requested = url.absoluteString
        if let cached = PosterImageCache.shared.image(for: url, maxPixel: maxPixel) {
            loadedImage = cached
            loadedURLString = requested
            onImageLoaded?(cached)
            return
        }
        let image = await PosterImageLoader.shared.load(url: url, maxPixel: maxPixel)
        guard !Task.isCancelled, requested == self.url?.absoluteString else { return }
        if let image {
            loadedImage = image
            loadedURLString = requested
            onImageLoaded?(image)
        } else {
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
                .font(.system(size: 26, weight: .light))
                .foregroundColor(MMDesign.textTertiary)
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
struct MediaCard: View {
    let item: MediaItem

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            PosterView(urlString: item.posterURL, maxPixel: 420)
                .overlay(alignment: .topLeading) {
                    DoubanRatingBadge(title: item.title, year: item.year, compact: true)
                        .padding(6)
                }
                .overlay(alignment: .bottom) {
                    if let remarks = item.remarks, !remarks.isEmpty {
                        HStack {
                            Text(remarks)
                                .font(MMDesign.Typography.badge)
                                .foregroundColor(.white)
                                .lineLimit(1)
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
            Text(item.title)
                .font(Theme.cardTitleFont)
                .foregroundColor(Theme.primaryText)
                .lineLimit(1)
            Text(subtitle)
                .font(Theme.cardSubtitleFont)
                .foregroundColor(Theme.tertiaryText)
                .lineLimit(1)
        }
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
    let destination: (MediaItem) -> Destination

    init(items: [MediaItem], destination: @escaping (MediaItem) -> Destination) {
        self.items = items
        self.destination = destination
    }

    @Namespace private var zoomNamespace
    private let columns = Array(repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                                count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 20) {
            ForEach(items) { item in
                NavigationLink {
                    destination(item)
                        .mmZoomTransition(id: item.id, namespace: zoomNamespace)
                } label: {
                    MediaCard(item: item)
                        .mmZoomSource(id: item.id, namespace: zoomNamespace)
                }
                .buttonStyle(MMPressStyle(scale: 0.97))
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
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

    var body: some View {
        HStack(spacing: 8) {
            if isLoadingMore {
                ProgressView().scaleEffect(0.85)
                Text("加载中…")
            } else if loadFailed {
                Image(systemName: "arrow.clockwise")
                Text("加载失败，点按重试")
            } else if hasMore {
                Text("上拉加载更多")
            } else {
                Text(endText)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundColor(MMDesign.textTertiary)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .contentShape(Rectangle())
        .onTapGesture { if hasMore && !isLoadingMore { action() } }
        .background(
            GeometryReader { geo in
                let near = geo.frame(in: .global).minY < UIScreen.main.bounds.height + 240
                Color.clear
                    .onAppear { updateVisibility(near: near) }
                    .onChange(of: near) { newNear in
                        updateVisibility(near: newNear)
                    }
            }
        )
        .onChange(of: isLoadingMore) { loading in
            // 一页加载完页脚仍在屏幕内：继续下一页（短列表自动填满）；
            // loadFailed 时不自动重试，避免失败无限循环（点按可手动重试）。
            if !loading && isNearViewport && hasMore && !loadFailed { action() }
        }
        .onChange(of: hasMore) { more in
            if more && isNearViewport && !isLoadingMore && !loadFailed { action() }
        }
    }

    private func updateVisibility(near: Bool) {
        if isNearViewport != near {
            isNearViewport = near
        }
        if near && hasMore && !isLoadingMore && !loadFailed { action() }
    }
}

// MARK: - 空状态 / 加载 / 分区标题

struct EmptyStateView: View {
    let title: String
    var message: String? = nil
    var systemImage: String = "tray"
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(MMDesign.bgSubtle)
                    .frame(width: 72, height: 72)
                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .light))
                    .foregroundColor(MMDesign.textTertiary)
            }
            Text(title)
                .font(MMDesign.Typography.sectionTitle)
                .foregroundColor(Theme.primaryText)
            if let message = message, !message.isEmpty {
                Text(message)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .frame(height: 46)
                    .padding(.horizontal, 28)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                    .buttonStyle(MMPressStyle())
                    .padding(.top, 4)
            }
        }
        .padding(Theme.spacingXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoadingView: View {
    var message: String = "加载中…"

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(MMDesign.textTertiary)
                .scaleEffect(1.15)
            Text(message)
                .font(Theme.captionFont)
                .foregroundColor(Theme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Spacer()
            if let subtitle = subtitle, !subtitle.isEmpty {
                if let action {
                    Button(action: action) {
                        HStack(spacing: 3) {
                            Text(subtitle)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.tertiaryText)
                        .padding(.vertical, 4)
                        .padding(.leading, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MMPressStyle(scale: 0.96))
                } else {
                    Text(subtitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.tertiaryText)
                }
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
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
