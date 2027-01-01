import Foundation

/// HTTP 下载管理：后台 URLSession + 暂停/续传（resumeData）+ 静音保活联动。
///
/// - 任务以 DownloadRecord.id 关联，状态/进度回写 AppStore（节流 1 秒）。
/// - 暂停用 cancel(byProducingResumeData:)，resumeData 存
///   Application Support/MarcoMovie/resume/<id>.data，重启后可续传。
/// - 完成文件移入 Documents/Downloads/，fileName 记入记录。
/// - 有活跃任务时自动开静音保活（若设置允许），全部结束自动关
///   （不覆盖用户手动开启的保活：仅关闭自己打开的）。
/// - App 重启后重连后台会话，恢复仍在跑的任务状态。
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    /// 后台会话标识（与 Debug 的 app.marcomovie.ios.bgdownload 区分，避免互相抢事件）。
    static let sessionIdentifier = "app.marcomovie.ios.downloads"

    /// AppDelegate 转交的后台事件 completion handler。
    var backgroundCompletionHandler: (() -> Void)?

    @Published private(set) var speeds: [UUID: Double] = [:] // bytes/sec

    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    /// m3u8 分片下载的进程内 Task（暂停=取消，续传凭目录 manifest 对账）。
    private var hlsTasks: [UUID: Task<Void, Never>] = [:]
    /// HLS 任务代次：暂停后立即续传时，旧 Task 的收尾回调不得清掉新任务表项。
    private var hlsGeneration: [UUID: Int] = [:]
    private let hlsEngine = HLSDownloadEngine()
    private var lastProgressSave: [UUID: Date] = [:]
    private var lastBytes: [UUID: (bytes: Int64, date: Date)] = [:]
    private var keepAliveOwnedByDownloads = false
    private var didReconnect = false

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
        // 不在 init() 急切建后台 URLSession XPC，避免 0 下载任务时冷启动首帧阻塞在 nsurlsessiond。
    }

    /// 按需重连后台下载会话（仅存在未完成 HTTP 任务、进入下载页或系统唤起后台事件时调用）。
    func reconnectBackgroundSessionIfNeeded() {
        guard !didReconnect else { return }
        didReconnect = true
        session.getAllTasks { [weak self] existing in
            guard let self else { return }
            DispatchQueue.main.async {
                for task in existing {
                    guard let downloadTask = task as? URLSessionDownloadTask,
                          let id = self.recordId(for: downloadTask) else { continue }
                    self.tasks[id] = downloadTask
                    AppLogger.shared.log("DOWNLOAD", "重连后台任务 \(id.uuidString.prefix(8)) state=\(downloadTask.state.rawValue)")
                }
                // 对账：记录显示下载中/等待但系统已无任务（被清理/回调丢失）
                // 转 paused 可续传，不能永久卡在「下载中」。
                for record in AppStore.shared.downloads
                where !record.isTorrent
                    && (record.state == "downloading" || record.state == "pending")
                    && self.tasks[record.id] == nil
                    && self.hlsTasks[record.id] == nil {
                    self.update(record.id) { $0.state = "paused" }
                    AppLogger.shared.log("DOWNLOAD", "对账卡死记录转暂停 \(record.title)")
                }
                self.refreshKeepAlive()
            }
        }
    }

    /// 供 AppDelegate 收到系统后台会话回调时挂载 completionHandler 并确保 session 已建立。
    func attachBackgroundHandler(_ handler: @escaping () -> Void) {
        backgroundCompletionHandler = handler
        _ = session
        reconnectBackgroundSessionIfNeeded()
    }

    // MARK: - 目录

    static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 下载目录内安全文件 URL：支持相对子目录（如 HLS 分片目录、旧 BT 文件），
    /// 逐段拒绝 `.` / `..` / 空段与绝对路径前缀，并校验标准化路径严格落在下载目录内。
    static func safeDownloadFileURL(fileName: String) -> URL? {
        guard !fileName.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let normalized = fileName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty, !normalized.hasPrefix("/") else { return nil }
        let components = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        let dir = downloadsDirectory.standardizedFileURL
        var url = dir
        for segment in components {
            url.appendPathComponent(segment, isDirectory: false)
        }
        url = url.standardizedFileURL
        guard url.path.hasPrefix(dir.path + "/") else { return nil }
        return url
    }

    /// m3u8 判定：URL 后缀/Content-Type/文件头 #EXTM3U 任一命中。
    /// 切片流不是单文件，下到播放列表文本不算下载完成。
    static func isM3U8(url: String, contentType: String? = nil,
                       headData: Data? = nil) -> Bool {
        if let parsed = URL(string: url),
           parsed.pathExtension.lowercased() == "m3u8" {
            return true
        }
        if url.lowercased().contains(".m3u8?") || url.lowercased().hasSuffix(".m3u8") {
            return true
        }
        if let contentType = contentType?.lowercased(),
           contentType.contains("mpegurl") || contentType.contains("m3u8") {
            return true
        }
        if let headData, !headData.isEmpty {
            let head = String(decoding: headData.prefix(64), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if head.hasPrefix("#EXTM3U") { return true }
        }
        return false
    }

    private var resumeDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie/resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func resumeDataURL(for id: UUID) -> URL {
        resumeDirectory.appendingPathComponent("\(id.uuidString).data")
    }

    func localFileURL(for record: DownloadRecord) -> URL? {
        guard let fileName = record.fileName,
              let url = Self.safeDownloadFileURL(fileName: fileName)
        else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 操作

    /// 入队路由判定：URL 后缀或格式提示（m3u8/hls/mpegurl）任一
    /// 命中即分片下载。详情解析出的地址常无后缀、format 为空，
    /// 入队时判不出时先单文件下，响应实为播放列表再在完成回调
    /// 原地转 HLS（见 convertedToHLSRecord），不让用户重发起。
    static func shouldRouteToHLS(url: String, format: String?) -> Bool {
        if isM3U8(url: url) { return true }
        guard let format = format?.lowercased() else { return false }
        return format.contains("m3u8") || format == "hls"
            || format.contains("mpegurl")
    }

    /// 单文件下载实得 m3u8 播放列表时原地转分片下载记录：
    /// 同 id/标题/请求头，URL 换重定向终点（相对分片以终点为
    /// 基准解析），进度清零。终点非 http(s) 时保留原 URL。
    static func convertedToHLSRecord(_ record: DownloadRecord,
                                     finalURL: URL?) -> DownloadRecord {
        var converted = record
        if let finalURL,
           ["http", "https"].contains(finalURL.scheme?.lowercased() ?? "") {
            converted.url = finalURL.absoluteString
        }
        let dirName = HLSDownloadPlanner.sanitizedDirectoryName(record.title)
            + "-" + String(record.id.uuidString.prefix(8)).lowercased()
        converted.kind = "hls"
        converted.fileName = dirName + "/index.m3u8"
        converted.state = "pending"
        converted.progress = 0
        converted.downloadedBytes = nil
        converted.totalBytes = nil
        converted.errorMessage = nil
        return converted
    }

    /// 新建下载（标题 + 直链 + 可选请求头）。m3u8 走分片下载（kind=hls），
    /// 其余走后台 URLSession 单文件。磁力/BT 已砍（2026-12-31），
    /// 明确拒绝不入队，调用方以 MagnetLinkPolicy.unsupportedMessage 提示。
    @discardableResult
    func enqueue(title: String, url: String, headers: [String: String] = [:],
                 format: String? = nil) -> DownloadRecord? {
        if MagnetLinkPolicy.isMagnet(url) {
            AppLogger.shared.log("DOWNLOAD", "磁力链接不支持，已拒绝入队")
            return nil
        }
        guard URL(string: url) != nil else {
            AppLogger.shared.log("DOWNLOAD", "URL 无效: \(url)")
            return nil
        }
        // m3u8 切片流：分片下载到 Downloads/<标题-短id>/index.m3u8，
        // 直播流/不支持的加密在 makePlan 阶段明确报错置 failed，不下到一半。
        if Self.shouldRouteToHLS(url: url, format: format) {
            let id = UUID()
            let dirName = HLSDownloadPlanner.sanitizedDirectoryName(title)
                + "-" + String(id.uuidString.prefix(8)).lowercased()
            let record = DownloadRecord(id: id, title: title, url: url, state: "pending",
                                        headers: headers.isEmpty ? nil : headers,
                                        fileName: dirName + "/index.m3u8",
                                        kind: "hls")
            AppStore.shared.addDownload(record)
            start(record)
            return record
        }
        let record = DownloadRecord(title: title, url: url, state: "pending",
                                    headers: headers.isEmpty ? nil : headers)
        AppStore.shared.addDownload(record)
        start(record)
        return record
    }

    /// 旧 BT 任务退役（砍 BT 后存量记录）：未完成的置失败并明示
    /// 不支持，不卡在「下载中」；已完成且本地文件在的保留可播。
    func retireLegacyTorrentRecords() {
        for record in AppStore.shared.downloads
        where record.isTorrent && record.state != "completed" {
            update(record.id) {
                $0.state = "failed"
                $0.errorMessage = MagnetLinkPolicy.unsupportedMessage
            }
        }
    }

    func start(_ record: DownloadRecord) {
        if record.isTorrent {
            if record.state != "completed" {
                update(record.id) {
                    $0.state = "failed"
                    $0.errorMessage = MagnetLinkPolicy.unsupportedMessage
                }
            }
            return
        }
        if record.isHLS { startHLS(record); return }
        guard tasks[record.id] == nil else { return }
        var task: URLSessionDownloadTask
        if let resumeData = try? Data(contentsOf: resumeDataURL(for: record.id)),
           !resumeData.isEmpty {
            task = session.downloadTask(withResumeData: resumeData)
            AppLogger.shared.log("DOWNLOAD", "续传 \(record.title) resumeData=\(resumeData.count)B")
        } else {
            guard let url = URL(string: record.url) else { return }
            var request = URLRequest(url: url)
            for (key, value) in record.headers ?? [:] {
                request.setValue(value, forHTTPHeaderField: key)
            }
            task = session.downloadTask(with: request)
            AppLogger.shared.log("DOWNLOAD", "开始下载 \(record.title) host=\(URL(string: record.url)?.host ?? "local")")
        }
        task.taskDescription = record.id.uuidString
        tasks[record.id] = task
        update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
        task.resume()
        refreshKeepAlive()
    }

    func pause(_ record: DownloadRecord) {
        if record.isTorrent { start(record); return }
        if record.isHLS {
            hlsTasks[record.id]?.cancel()
            hlsTasks[record.id] = nil
            hlsGeneration[record.id, default: 0] += 1
            speeds[record.id] = nil
            update(record.id) { $0.state = "paused" }
            refreshKeepAlive()
            AppLogger.shared.log("DOWNLOAD", "HLS 已暂停（分片保留可续传）\(record.title)")
            return
        }
        guard let task = tasks[record.id] else {
            update(record.id) { $0.state = "paused" }
            return
        }
        task.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            if let data = data, !data.isEmpty {
                try? data.write(to: self.resumeDataURL(for: record.id), options: .atomic)
            }
            DispatchQueue.main.async {
                self.tasks[record.id] = nil
                self.speeds[record.id] = nil
                self.update(record.id) { $0.state = "paused" }
                self.refreshKeepAlive()
                AppLogger.shared.log("DOWNLOAD", "已暂停 \(record.title)")
            }
        })
    }

    func resume(_ record: DownloadRecord) {
        start(record)
    }

    func cancel(_ record: DownloadRecord) {
        if record.isTorrent { start(record); return }
        if record.isHLS {
            hlsTasks[record.id]?.cancel()
            hlsTasks[record.id] = nil
            hlsGeneration[record.id, default: 0] += 1
            speeds[record.id] = nil
            update(record.id) { $0.state = "failed"; $0.errorMessage = "已取消" }
            refreshKeepAlive()
            return
        }
        tasks[record.id]?.cancel()
        tasks[record.id] = nil
        speeds[record.id] = nil
        try? FileManager.default.removeItem(at: resumeDataURL(for: record.id))
        update(record.id) { $0.state = "failed"; $0.errorMessage = "已取消" }
        refreshKeepAlive()
    }

    /// 删除记录并清理本地文件与 resumeData。
    func delete(_ record: DownloadRecord) {
        // 旧 BT 记录走通用删除：删本地文件（若有）+ 删记录。
        hlsTasks[record.id]?.cancel()
        hlsTasks[record.id] = nil
        hlsGeneration[record.id, default: 0] += 1
        tasks[record.id]?.cancel()
        tasks[record.id] = nil
        speeds[record.id] = nil
        try? FileManager.default.removeItem(at: resumeDataURL(for: record.id))
        if let fileName = record.fileName,
           let url = Self.safeDownloadFileURL(fileName: fileName) {
            // 路径净化后才删：fileName 可被备份导入污染为 ../ 串。
            // HLS 删整个分片目录（index.m3u8 的父目录），单文件删文件本身。
            try? FileManager.default.removeItem(
                at: record.isHLS ? url.deletingLastPathComponent() : url)
        }
        AppStore.shared.deleteDownload(id: record.id)
        refreshKeepAlive()
    }

    func isActive(_ record: DownloadRecord) -> Bool {
        if record.isTorrent { return false }
        return record.isHLS ? hlsTasks[record.id] != nil : tasks[record.id] != nil
    }

    // MARK: - HLS 分片下载

    /// 前台 async 分片下载 + 静音保活联动；暂停取消 Task，续传同目录
    /// 凭 manifest 跳过已落盘分片。进度按分片数，字节累计回写（节流 1 秒）。
    private func startHLS(_ record: DownloadRecord) {
        guard hlsTasks[record.id] == nil,
              let url = URL(string: record.url),
              let fileName = record.fileName,
              let playlistURL = Self.safeDownloadFileURL(fileName: fileName) else { return }
        let directory = playlistURL.deletingLastPathComponent()
        let id = record.id
        hlsGeneration[id, default: 0] += 1
        let generation = hlsGeneration[id, default: 0]
        update(id) { $0.state = "downloading"; $0.errorMessage = nil }
        AppLogger.shared.log("DOWNLOAD", "HLS 开始下载 \(record.title) -> Downloads/\(fileName)")
        hlsTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let plan = try await hlsEngine.makePlan(
                    url: url, headers: record.headers ?? [:])
                if !plan.warnings.isEmpty {
                    let warnings = plan.warnings.joined(separator: "；")
                    DispatchQueue.main.async {
                        self.update(id) { $0.notice = warnings }
                    }
                    AppLogger.shared.log("DOWNLOAD", "HLS 提示 \(record.title): \(warnings)")
                }
                _ = try await hlsEngine.download(
                    plan: plan, title: record.title, id: id,
                    headers: record.headers ?? [:], directory: directory
                ) { completed, total, bytes in
                    DispatchQueue.main.async {
                        let manager = DownloadManager.shared
                        guard manager.hlsGeneration[id] == generation else { return }
                        let now = Date()
                        if let last = manager.lastBytes[id] {
                            let dt = now.timeIntervalSince(last.date)
                            if dt >= 0.5 {
                                manager.speeds[id] = Double(bytes - last.bytes) / dt
                                manager.lastBytes[id] = (bytes, now)
                            }
                        } else {
                            manager.lastBytes[id] = (bytes, now)
                        }
                        if completed < total,
                           let lastSave = manager.lastProgressSave[id],
                           now.timeIntervalSince(lastSave) < 1 {
                            return
                        }
                        manager.lastProgressSave[id] = now
                        manager.update(id) { r in
                            r.state = "downloading"
                            r.progress = total > 0 ? Double(completed) / Double(total) : 0
                            r.downloadedBytes = bytes
                        }
                    }
                }
                DispatchQueue.main.async {
                    let manager = DownloadManager.shared
                    if manager.hlsGeneration[id] == generation { manager.hlsTasks[id] = nil }
                    manager.speeds[id] = nil
                    manager.lastBytes[id] = nil
                    guard manager.hlsGeneration[id] == generation else { return }
                    manager.update(id) { r in
                        r.state = "completed"
                        r.progress = 1
                        r.errorMessage = nil
                        if let size = manager.directorySize(directory) {
                            r.downloadedBytes = size
                            r.totalBytes = size
                        }
                    }
                    manager.refreshKeepAlive()
                    AppLogger.shared.log("DOWNLOAD", "HLS 下载完成 \(record.title)")
                }
            } catch is CancellationError {
                // 暂停路径已置 paused，此处只清任务表。
                DispatchQueue.main.async {
                    if self.hlsGeneration[id] == generation { self.hlsTasks[id] = nil }
                    self.speeds[id] = nil
                    self.lastBytes[id] = nil
                    self.refreshKeepAlive()
                }
            } catch {
                DispatchQueue.main.async {
                    if self.hlsGeneration[id] == generation { self.hlsTasks[id] = nil }
                    self.speeds[id] = nil
                    self.lastBytes[id] = nil
                    // 暂停取消可能以 URLError.cancelled 冒泡：已是 paused 不覆盖。
                    let current = AppStore.shared.downloads.first(where: { $0.id == id })
                    if self.hlsGeneration[id] == generation,
                       current?.state == "downloading" || current?.state == "pending" {
                        self.update(id) { r in
                            r.state = "failed"
                            r.errorMessage = error.localizedDescription
                        }
                        AppLogger.shared.log("DOWNLOAD", "HLS 下载失败 \(record.title): \(error.localizedDescription)")
                    }
                    self.refreshKeepAlive()
                }
            }
        }
        refreshKeepAlive()
    }

    private func directorySize(_ directory: URL) -> Int64? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        var total: Int64 = 0
        for file in files where file.lastPathComponent != "manifest.json" {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total > 0 ? total : nil
    }

    // MARK: - 内部

    private func recordId(for task: URLSessionTask) -> UUID? {
        guard let desc = task.taskDescription else { return nil }
        return UUID(uuidString: desc)
    }

    private func update(_ id: UUID, mutate: (inout DownloadRecord) -> Void) {
        guard var record = AppStore.shared.downloads.first(where: { $0.id == id }) else { return }
        mutate(&record)
        AppStore.shared.updateDownload(record)
    }

    /// 有活跃下载且设置允许保活时开静音保活；无活跃或设置关闭时
    /// 立即关掉自己开的。设置页切换开关时也会调用，语义即时生效。
    func refreshKeepAlive() {
        let hasActive = !tasks.isEmpty || !hlsTasks.isEmpty
        if !AppStore.shared.settings.keepAliveEnabled, keepAliveOwnedByDownloads {
            KeepAliveManager.shared.setKeepAlive(false)
            keepAliveOwnedByDownloads = false
            AppLogger.shared.log("DOWNLOAD", "保活设置已关闭，停止静音保活")
        } else if hasActive, AppStore.shared.settings.keepAliveEnabled,
           !KeepAliveManager.shared.keepAliveOn {
            KeepAliveManager.shared.setKeepAlive(true)
            keepAliveOwnedByDownloads = true
            AppLogger.shared.log("DOWNLOAD", "下载中，自动开启静音保活")
        } else if !hasActive, keepAliveOwnedByDownloads {
            KeepAliveManager.shared.setKeepAlive(false)
            keepAliveOwnedByDownloads = false
            AppLogger.shared.log("DOWNLOAD", "下载结束，关闭静音保活")
        }
    }

    private func suggestedFileName(for record: DownloadRecord, response: URLResponse?) -> String {
        if let suggested = response?.suggestedFilename, !suggested.isEmpty,
           suggested.contains(".") {
            let safe = (suggested as NSString).lastPathComponent
                .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
                .joined(separator: "_")
            return uniqueFileName(String(safe.prefix(120)))
        }
        let ext = URL(string: record.url)?.pathExtension ?? ""
        let base = record.title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "_")
        return uniqueFileName(ext.isEmpty ? "\(base).mp4" : "\(base).\(ext)")
    }

    private func uniqueFileName(_ name: String) -> String {
        var candidate = name
        var counter = 1
        while FileManager.default.fileExists(
            atPath: Self.downloadsDirectory.appendingPathComponent(candidate).path) {
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            counter += 1
        }
        return candidate
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = recordId(for: downloadTask) else { return }
        DispatchQueue.main.async {
            // 速度估算
            let now = Date()
            if let last = self.lastBytes[id] {
                let dt = now.timeIntervalSince(last.date)
                if dt >= 0.5 {
                    self.speeds[id] = Double(totalBytesWritten - last.bytes) / dt
                    self.lastBytes[id] = (totalBytesWritten, now)
                }
            } else {
                self.lastBytes[id] = (totalBytesWritten, now)
            }
            // 进度落盘节流 1 秒，避免每包写 store.json
            if let lastSave = self.lastProgressSave[id],
               now.timeIntervalSince(lastSave) < 1 {
                return
            }
            self.lastProgressSave[id] = now
            self.update(id) { record in
                record.state = "downloading"
                record.downloadedBytes = totalBytesWritten
                record.totalBytes = totalBytesExpectedToWrite
                record.progress = totalBytesExpectedToWrite > 0
                    ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = recordId(for: downloadTask),
              let record = AppStore.shared.downloads.first(where: { $0.id == id }) else { return }
        // HTTP 错误页不能当下载完成存成 .mp4。
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            DispatchQueue.main.async {
                self.update(id) { r in
                    r.state = "failed"
                    r.errorMessage = "下载失败（HTTP \(http.statusCode)），源站返回错误页。"
                }
            }
            AppLogger.shared.log("DOWNLOAD", "HTTP \(http.statusCode) 错误页丢弃 \(record.title)")
            return
        }
        // m3u8 假成功判定：重定向到播放列表/Content-Type 为
        // mpegurl/文件头 #EXTM3U 都不是媒体文件。详情解析地址
        // 常无 .m3u8 后缀、format 为空，入队判不出——此处原地
        // 转分片下载（同记录、同请求头），不标失败让用户重发起
        // （Blind Press 2027-01-01 阻断：报错让在详情页重新
        // 发起，而下载正是从详情发起的）。
        let headData = (try? FileHandle(forReadingFrom: location))
            .flatMap { handle -> Data? in
                defer { try? handle.close() }
                return try? handle.read(upToCount: 64)
            }
        let contentType = (downloadTask.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Type")
            ?? downloadTask.response?.mimeType
        if Self.isM3U8(url: record.url, contentType: contentType,
                       headData: headData) {
            let finalURL = downloadTask.response?.url
            DispatchQueue.main.async {
                guard let current = AppStore.shared.downloads
                    .first(where: { $0.id == id }),
                      !current.isHLS, current.state != "completed"
                else { return }
                let converted = Self.convertedToHLSRecord(
                    current, finalURL: finalURL)
                AppStore.shared.updateDownload(converted)
                try? FileManager.default.removeItem(
                    at: self.resumeDataURL(for: id))
                self.tasks[id] = nil
                self.speeds[id] = nil
                self.lastBytes[id] = nil
                AppLogger.shared.log("DOWNLOAD", "单文件实得 m3u8 播放列表，原地转分片下载 \(converted.title)")
                self.start(converted)
            }
            return
        }
        let fileName = suggestedFileName(for: record, response: downloadTask.response)
        let dest = Self.downloadsDirectory.appendingPathComponent(fileName)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value
            DispatchQueue.main.async {
                self.update(id) { r in
                    r.state = "completed"
                    r.progress = 1
                    r.fileName = fileName
                    if let size = size { r.downloadedBytes = size; r.totalBytes = size }
                    r.errorMessage = nil
                }
            }
            try? FileManager.default.removeItem(at: resumeDataURL(for: id))
            AppLogger.shared.log("DOWNLOAD", "下载完成 \(record.title) -> Downloads/\(fileName)")
        } catch {
            DispatchQueue.main.async {
                self.update(id) { r in
                    r.state = "failed"
                    r.errorMessage = "保存失败: \(error.localizedDescription)"
                }
            }
            AppLogger.shared.log("DOWNLOAD", "保存失败 \(record.title): \(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let id = recordId(for: task) else { return }
        DispatchQueue.main.async {
            self.tasks[id] = nil
            self.speeds[id] = nil
            self.lastBytes[id] = nil
            if let error = error as NSError? {
                // 暂停走 cancel(byProducingResumeData)，此处会收到 cancelled；
                // 若记录已是 paused/completed 不覆盖。
                let current = AppStore.shared.downloads.first(where: { $0.id == id })
                if current?.state == "downloading" || current?.state == "pending" {
                    if let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                       !resumeData.isEmpty {
                        try? resumeData.write(to: self.resumeDataURL(for: id), options: .atomic)
                    }
                    self.update(id) { r in
                        r.state = "failed"
                        r.errorMessage = error.localizedDescription
                    }
                    AppLogger.shared.log("DOWNLOAD", "下载失败 \(id.uuidString.prefix(8)): \(error.localizedDescription)")
                }
            }
            self.refreshKeepAlive()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        AppLogger.shared.log("DOWNLOAD", "后台会话事件处理完毕")
        DispatchQueue.main.async {
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}
