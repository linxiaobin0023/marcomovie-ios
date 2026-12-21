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
                    && self.tasks[record.id] == nil {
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

    /// 下载目录内安全文件 URL：支持多文件 BT 种子的相对子目录（如 `Movie/Movie.mkv`），
    /// 逐段拒绝 `.` / `..` / 空段与绝对路径前缀，并校验标准化路径严格落在下载目录内。
    static func safeDownloadFileURL(fileName: String) -> URL? {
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

    /// 新建下载（标题 + 直链 + 可选请求头）。m3u8 请先解析为直链或走切片方案，
    /// 本管理器只下单个文件。
    @discardableResult
    func enqueue(title: String, url: String, headers: [String: String] = [:]) -> DownloadRecord? {
        if TorrentMagnet.isMagnet(url) {
            return TorrentManager.shared.enqueueMagnet(url, title: title)
        }
        guard URL(string: url) != nil else {
            AppLogger.shared.log("DOWNLOAD", "URL 无效: \(url)")
            return nil
        }
        // m3u8 切片流拒绝入队：此前下到播放列表文本也标完成。
        if Self.isM3U8(url: url) {
            AppLogger.shared.log("DOWNLOAD", "m3u8 切片流不支持单文件下载: \(title)")
            return nil
        }
        let record = DownloadRecord(title: title, url: url, state: "pending",
                                    headers: headers.isEmpty ? nil : headers)
        AppStore.shared.addDownload(record)
        start(record)
        return record
    }

    func start(_ record: DownloadRecord) {
        if record.isTorrent { TorrentManager.shared.start(record); return }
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
            AppLogger.shared.log("DOWNLOAD", "开始下载 \(record.title) \(record.url)")
        }
        task.taskDescription = record.id.uuidString
        tasks[record.id] = task
        update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
        task.resume()
        refreshKeepAlive()
    }

    func pause(_ record: DownloadRecord) {
        if record.isTorrent { TorrentManager.shared.pause(record); return }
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
        if record.isTorrent { TorrentManager.shared.cancel(record); return }
        tasks[record.id]?.cancel()
        tasks[record.id] = nil
        speeds[record.id] = nil
        try? FileManager.default.removeItem(at: resumeDataURL(for: record.id))
        update(record.id) { $0.state = "failed"; $0.errorMessage = "已取消" }
        refreshKeepAlive()
    }

    /// 删除记录并清理本地文件与 resumeData。
    func delete(_ record: DownloadRecord) {
        if record.isTorrent { TorrentManager.shared.delete(record); return }
        tasks[record.id]?.cancel()
        tasks[record.id] = nil
        speeds[record.id] = nil
        try? FileManager.default.removeItem(at: resumeDataURL(for: record.id))
        if let fileName = record.fileName,
           let url = Self.safeDownloadFileURL(fileName: fileName) {
            // 路径净化后才删：fileName 可被备份导入污染为 ../ 串。
            try? FileManager.default.removeItem(at: url)
        }
        AppStore.shared.deleteDownload(id: record.id)
        refreshKeepAlive()
    }

    func isActive(_ record: DownloadRecord) -> Bool {
        record.isTorrent ? TorrentManager.shared.isActive(record)
                         : tasks[record.id] != nil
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
        let hasActive = !tasks.isEmpty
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
        // mpegurl/文件头 #EXTM3U 都不是媒体文件，标失败不保存。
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
            DispatchQueue.main.async {
                self.update(id) { r in
                    r.state = "failed"
                    r.errorMessage = "该集为 m3u8 切片流，暂不支持下载（切片下载开发中）。"
                }
            }
            AppLogger.shared.log("DOWNLOAD", "m3u8 播放列表丢弃，不标完成 \(record.title)")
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
