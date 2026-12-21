import Foundation
#if MM_BT_ENGINE
import LibTorrent
#endif

/// BT/磁力下载管理（libtorrent，经 XITRIX/LibTorrent-Swift 封装）。
///
/// - 纯本地：Session 数据在 Documents/Downloads（文件）、
///   Application Support/MarcoMovie/torrents（.torrent 缓存）与
///   fast-resume（断点续传），重启后 restoreSession 自动恢复。
/// - 与 DownloadManager 共用 DownloadRecord（kind == "torrent"），
///   进度/速度/状态回写 AppStore，下载页统一展示。
/// - 边下边播：顺序下载 + 首尾片优先，主视频文件经
///   TorrentStreamServer 本地 Range 服务喂给播放器。
/// - 保活联动与 HTTP 下载一致：有活跃任务且设置允许时开静音保活，
///   全部结束关掉自己打开的（不覆盖用户手动开启）。
/// - 引擎未编入（fetch-libtorrent 失败降级）时明确报错，不假装可用。
final class TorrentManager: NSObject, ObservableObject {
    static let shared = TorrentManager()

    struct LiveInfo: Equatable {
        var downloadRate: Int64 = 0
        var uploadRate: Int64 = 0
        var peers: Int = 0
        var seeds: Int = 0
        var stateText: String = ""
        var hasMetadata: Bool = false
    }

    @Published private(set) var liveInfo: [UUID: LiveInfo] = [:]

    #if MM_BT_ENGINE
    private var session: Session?
    private var handles: [UUID: TorrentHandle] = [:]
    #endif
    private var pollTimer: Timer?
    private var keepAliveOwnedByTorrents = false

    static var isEngineAvailable: Bool {
        #if MM_BT_ENGINE
        return true
        #else
        return false
        #endif
    }

    private override init() {
        super.init()
        #if MM_BT_ENGINE
        // 延迟到首次使用再建 Session，避免无 BT 任务时也起 DHT 线程。
        #endif
    }

    // MARK: - 目录

    private var torrentsDirectory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie/torrents", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var fastResumeDirectory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie/fast-resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 入队

    /// 磁力链接入队。标题缺省用 dn，无 dn 用 infohash 前缀，元数据到达后更新。
    @discardableResult
    func enqueueMagnet(_ uri: String, title: String? = nil) -> DownloadRecord? {
        guard let magnet = TorrentMagnet.parse(uri) else {
            AppLogger.shared.log("BT", "磁力链接无效: \(uri.prefix(80))")
            return nil
        }
        if let existing = AppStore.shared.downloads.first(where: {
            $0.isTorrent && $0.infoHash == magnet.infoHash
        }) {
            AppLogger.shared.log("BT", "磁力已在下载列表: \(existing.title)")
            return existing
        }
        let record = DownloadRecord(
            title: title ?? magnet.displayName ?? "磁力 \(magnet.infoHash.prefix(8))",
            url: magnet.uri, state: "pending",
            kind: "torrent", infoHash: magnet.infoHash)
        AppStore.shared.addDownload(record)
        start(record)
        return record
    }

    /// .torrent 文件数据入队（文件选择器/分享导入）。
    @discardableResult
    func enqueueTorrentFile(data: Data, title: String? = nil) -> DownloadRecord? {
        #if MM_BT_ENGINE
        guard let file = TorrentFile(with: data) else {
            AppLogger.shared.log("BT", ".torrent 文件无效")
            return nil
        }
        let hash = file.infoHashes.best.hex.lowercased()
        if let existing = AppStore.shared.downloads.first(where: {
            $0.isTorrent && $0.infoHash == hash
        }) {
            return existing
        }
        // 种子文件落盘，重启恢复与再次添加都靠它。
        let stored = torrentsDirectory.appendingPathComponent("\(hash).torrent")
        try? data.write(to: stored, options: .atomic)
        let record = DownloadRecord(
            title: title ?? file.name, url: stored.path, state: "pending",
            kind: "torrent", infoHash: hash)
        AppStore.shared.addDownload(record)
        start(record)
        return record
        #else
        AppLogger.shared.log("BT", "BT 引擎未编入，无法添加 .torrent")
        return nil
        #endif
    }

    /// App 启动恢复：未完成/做种中的 BT 任务重新认领（fast-resume 续传）。
    /// 无 BT 记录时不建 Session，避免无谓 DHT 线程。
    func restoreOnLaunch() {
        let pending = AppStore.shared.downloads.filter {
            $0.isTorrent && ($0.state == "downloading" || $0.state == "pending"
                             || $0.state == "completed")
        }
        guard !pending.isEmpty else { return }
        AppLogger.shared.log("BT", "启动恢复 BT 任务 \(pending.count) 个")
        for record in pending where record.state != "completed" {
            start(record)
        }
        #if MM_BT_ENGINE
        // 已完成任务认领 handle 以便继续做种（不改状态）。
        for record in pending where record.state == "completed" {
            start(record)
            update(record.id) { $0.state = "completed"; $0.progress = 1 }
        }
        #endif
    }

    // MARK: - 操作

    func start(_ record: DownloadRecord) {
        #if MM_BT_ENGINE
        guard handles[record.id] == nil else {
            handles[record.id]?.resume()
            update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
            refreshKeepAlive()
            return
        }
        guard let session = ensureSession() else {
            update(record.id) {
                $0.state = "failed"
                $0.errorMessage = "BT 引擎初始化失败"
            }
            return
        }
        // restoreSession 可能已恢复该种子（重启后），先按 infohash 认领。
        if let hash = record.infoHash,
           let restored = session.torrents.first(where: { handle in
               handle.infoHashes.best.hex.lowercased() == hash
                   || handle.infoHashes.v1.hex.lowercased() == hash
           }) {
            adopt(restored, for: record)
            return
        }
        let downloadable: (any Downloadable)?
        if TorrentMagnet.isMagnet(record.url) {
            downloadable = URL(string: record.url).flatMap { MagnetURI(with: $0) }
        } else if let data = try? Data(contentsOf: URL(fileURLWithPath: record.url)) {
            downloadable = TorrentFile(with: data)
        } else {
            downloadable = nil
        }
        guard let downloadable, let handle = session.addTorrent(downloadable) else {
            update(record.id) {
                $0.state = "failed"
                $0.errorMessage = "添加种子失败（链接或文件无效）"
            }
            AppLogger.shared.log("BT", "添加种子失败 \(record.title)")
            return
        }
        adopt(handle, for: record)
        #else
        update(record.id) {
            $0.state = "failed"
            $0.errorMessage = "BT 引擎未编入此构建"
        }
        #endif
    }

    func pause(_ record: DownloadRecord) {
        #if MM_BT_ENGINE
        handles[record.id]?.pause()
        #endif
        update(record.id) { $0.state = "paused" }
        refreshKeepAlive()
    }

    func resume(_ record: DownloadRecord) {
        start(record)
    }

    func cancel(_ record: DownloadRecord) {
        pause(record)
        update(record.id) { $0.state = "failed"; $0.errorMessage = "已取消" }
        refreshKeepAlive()
    }

    /// 删除记录：移除种子并删已下载文件与 fast-resume。
    func delete(_ record: DownloadRecord) {
        #if MM_BT_ENGINE
        if let handle = handles[record.id] {
            session?.removeTorrent(handle, deleteFiles: true)
            handles[record.id] = nil
        }
        if let hash = record.infoHash {
            TorrentStreamServer.shared.unregister(token: hash)
            // infoHash 只允许 hex，防 ../ 路径穿越删任意 .torrent 外文件。
            let safeHash = hash.lowercased()
            if !safeHash.isEmpty,
               safeHash.allSatisfy({ $0.isHexDigit }) {
                try? FileManager.default.removeItem(
                    at: torrentsDirectory.appendingPathComponent("\(safeHash).torrent"))
            }
        }
        #endif
        liveInfo[record.id] = nil
        AppStore.shared.deleteDownload(id: record.id)
        refreshKeepAlive()
    }

    func isActive(_ record: DownloadRecord) -> Bool {
        #if MM_BT_ENGINE
        return handles[record.id] != nil && record.state == "downloading"
        #else
        return false
        #endif
    }

    /// 边下边播：元数据到达且主视频文件已选定时返回本地 Range 播放 URL。
    /// 修复快照冻结 bug：闭包按区间实时查询 libtorrent 活跃分片位图，支持尾部 moov 原子与任意拖动。
    func streamingURL(for record: DownloadRecord) -> URL? {
        #if MM_BT_ENGINE
        guard let handle = handles[record.id] else { return nil }
        handle.updateSnapshot()
        let snapshot = handle.snapshot
        guard snapshot.hasMetadata,
              let file = mainVideoFile(in: snapshot, preferredIndex: record.fileIndex)
        else { return nil }
        // 多文件种子优先把带宽集中到当前播放的视频文件，同时开启顺序 + 首尾片优先。
        if snapshot.files.count > 1 {
            handle.setAllFilesPriority(.lowPriority)
            handle.setFilePriority(.topPriority, at: Int(file.index))
        }
        handle.setSequentialDownload(true)
        handle.setFirstLastPriorityDownload(true)

        let fileURL = DownloadManager.downloadsDirectory
            .appendingPathComponent(file.path)
        let begin = Int(file.begin_idx)
        let end = Int(file.end_idx)
        let fileSize = Int64(file.size)
        let targetFileIndex = file.index

        // 计算目标文件在整个种子字节流里的精确偏移与标准分片长度。
        var fileByteOffset: Int64 = 0
        for entry in snapshot.files {
            if entry.index == targetFileIndex { break }
            fileByteOffset += Int64(entry.size)
        }
        let totalPieces = snapshot.pieces?.count ?? 0
        let pieceLength = Self.inferPieceLength(totalBytes: Int64(snapshot.total),
                                                totalPieces: totalPieces,
                                                fallbackFileSize: fileSize,
                                                filePieceCount: max(1, end - begin + 1))
        let snapshotLock = NSLock()
        var lastRefresh = Date()

        return TorrentStreamServer.shared.register(
            token: record.infoHash ?? record.id.uuidString,
            target: .init(
                fileURL: fileURL,
                fileSize: fileSize,
                contentType: Self.contentType(for: file.path),
                isRangeAvailable: { [weak handle] start, endInclusive in
                    guard let handle else { return false }
                    // 节流刷新快照（最多 ~10Hz），确保边下边播能实时看到新落盘的分片。
                    snapshotLock.withLock {
                        let now = Date()
                        if now.timeIntervalSince(lastRefresh) >= 0.1 {
                            lastRefresh = now
                            handle.updateSnapshot()
                        }
                    }
                    let live = handle.snapshot
                    if live.isFinished || live.isSeed { return true }
                    guard let livePieces = live.pieces, !livePieces.isEmpty else {
                        if let liveFile = live.files.first(where: { $0.index == targetFileIndex }) {
                            return Int64(liveFile.downloaded) > endInclusive
                        }
                        return false
                    }
                    guard pieceLength > 0 else { return false }
                    let firstPiece = max(begin, min(end, Int((fileByteOffset + start) / pieceLength)))
                    let lastPiece = max(begin, min(end, Int((fileByteOffset + endInclusive) / pieceLength)))
                    guard firstPiece <= lastPiece, lastPiece < livePieces.count else { return false }
                    for idx in firstPiece...lastPiece {
                        if !livePieces[idx].boolValue { return false }
                    }
                    return true
                }))
        #else
        return nil
        #endif
    }

    /// 推断标准 BT 分片大小（通常为 2 的幂且 >= 16KiB），确保任意偏移→分片映射精确。
    static func inferPieceLength(totalBytes: Int64, totalPieces: Int,
                                 fallbackFileSize: Int64, filePieceCount: Int) -> Int64 {
        if totalPieces > 1, totalBytes > 0 {
            var p: Int64 = 16 * 1024
            while p <= 64 * 1024 * 1024 {
                if Int64(totalPieces - 1) * p < totalBytes && totalBytes <= Int64(totalPieces) * p {
                    return p
                }
                p <<= 1
            }
            return (totalBytes + Int64(totalPieces) - 1) / Int64(totalPieces)
        }
        return max(1, (fallbackFileSize + Int64(filePieceCount) - 1) / Int64(filePieceCount))
    }

    static func contentType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "mov": return "video/quicktime"
        case "ts": return "video/mp2t"
        default: return "application/octet-stream"
        }
    }

    static let videoExtensions: Set<String> = [
        "mp4", "mkv", "webm", "avi", "mov", "m4v", "ts", "flv", "wmv", "mpg", "mpeg",
    ]

    // MARK: - 内部

    #if MM_BT_ENGINE
    private func ensureSession() -> Session? {
        if let session { return session }
        let settings = Session.Settings()
        settings.agentName = "MarcoMovie/0.1.0 libtorrent"
        settings.peerFingerprint = "-MM0100-"
        // 上游默认值多为 0/false，必须显式给（否则 active_limit=0 不下载）。
        settings.maxActiveTorrents = 8
        settings.maxDownloadingTorrents = 4
        settings.maxUploadingTorrents = 4
        settings.maxDownloadSpeed = 0 // 不限速
        settings.maxUploadSpeed = 0
        settings.isDhtEnabled = true
        settings.isLsdEnabled = true
        settings.isUtpEnabled = true
        settings.isUpnpEnabled = true
        settings.isNatEnabled = true
        settings.preallocateStorage = false
        let session = Session(
            DownloadManager.downloadsDirectory,
            torrentsPath: torrentsDirectory,
            fastResumePath: fastResumeDirectory,
            settings: settings,
            storages: [:])
        session.add(self)
        self.session = session
        AppLogger.shared.log("BT", "libtorrent Session 已创建，恢复种子 \(session.torrents.count) 个")
        return session
    }

    private func adopt(_ handle: TorrentHandle, for record: DownloadRecord) {
        handles[record.id] = handle
        // 边下边播配置：顺序下载 + 首尾片优先（起播与拖动尾部索引）。
        handle.setSequentialDownload(true)
        handle.setFirstLastPriorityDownload(true)
        handle.resume()
        update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
        startPolling()
        refreshKeepAlive()
        AppLogger.shared.log("BT", "开始下载 \(record.title) hash=\(record.infoHash?.prefix(8) ?? "-")")
    }

    private func mainVideoFile(in snapshot: TorrentHandle.Snapshot,
                               preferredIndex: Int?) -> FileEntry? {
        let files = snapshot.files
        if let preferredIndex,
           let preferred = files.first(where: { Int($0.index) == preferredIndex }) {
            return preferred
        }
        let videos = files.filter {
            Self.videoExtensions.contains(
                ($0.path as NSString).pathExtension.lowercased())
        }
        return (videos.isEmpty ? files : videos).max(by: { $0.size < $1.size })
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        var anyActive = false
        for (id, handle) in handles {
            guard let record = AppStore.shared.downloads.first(where: { $0.id == id })
            else { continue }
            handle.updateSnapshot()
            let snapshot = handle.snapshot
            liveInfo[id] = LiveInfo(
                downloadRate: Int64(snapshot.downloadRate),
                uploadRate: Int64(snapshot.uploadRate),
                peers: Int(snapshot.numberOfPeers),
                seeds: Int(snapshot.numberOfSeeds),
                stateText: Self.stateText(snapshot.state),
                hasMetadata: snapshot.hasMetadata)
            if record.state == "downloading" { anyActive = true }

            let finished = snapshot.isFinished || snapshot.isSeed
                || snapshot.state == .finished || snapshot.state == .seeding
            update(id) { r in
                if snapshot.hasMetadata, !snapshot.name.isEmpty,
                   r.title.hasPrefix("磁力 ") {
                    r.title = snapshot.name
                }
                r.progress = snapshot.progressWanted
                r.downloadedBytes = Int64(snapshot.totalWantedDone)
                r.totalBytes = Int64(snapshot.totalWanted)
                if let file = self.mainVideoFile(in: snapshot, preferredIndex: r.fileIndex) {
                    r.fileIndex = Int(file.index)
                    r.fileName = file.path
                }
                if finished {
                    r.state = "completed"
                    r.progress = 1
                } else if r.state != "paused" {
                    r.state = "downloading"
                }
            }
            if finished {
                AppLogger.shared.log("BT", "下载完成 \(record.title)")
            }
        }
        if !anyActive {
            pollTimer?.invalidate()
            pollTimer = nil
        }
        TorrentStreamServer.shared.notifyDataAvailable()
        refreshKeepAlive()
    }

    private static func stateText(_ state: TorrentHandle.State) -> String {
        switch state {
        case .checkingFiles: return "校验文件中"
        case .downloadingMetadata: return "获取元数据中"
        case .downloading: return "下载中"
        case .finished: return "已完成"
        case .seeding: return "做种中"
        case .checkingResumeData: return "校验续传数据"
        case .paused: return "已暂停"
        case .storageError: return "存储错误"
        @unknown default: return "下载中"
        }
    }
    #endif

    private func update(_ id: UUID, mutate: (inout DownloadRecord) -> Void) {
        guard var record = AppStore.shared.downloads.first(where: { $0.id == id })
        else { return }
        let before = record
        mutate(&record)
        // 进度每秒回写会触发整页刷新与落盘；无实质变化时跳过。
        if record.title == before.title, record.state == before.state,
           record.fileName == before.fileName, record.fileIndex == before.fileIndex,
           abs(record.progress - before.progress) < 0.001,
           record.downloadedBytes == before.downloadedBytes {
            return
        }
        AppStore.shared.updateDownload(record)
    }

    /// 有活跃 BT 下载且设置允许时开静音保活；无活跃或设置关闭时
    /// 立即关掉自己开的。设置页切换开关时也会调用，语义即时生效。
    func refreshKeepAlive() {
        let hasActive = AppStore.shared.downloads.contains {
            $0.isTorrent && $0.state == "downloading"
        }
        if !AppStore.shared.settings.keepAliveEnabled, keepAliveOwnedByTorrents {
            KeepAliveManager.shared.setKeepAlive(false)
            keepAliveOwnedByTorrents = false
            AppLogger.shared.log("BT", "保活设置已关闭，停止静音保活")
        } else if hasActive, AppStore.shared.settings.keepAliveEnabled,
           !KeepAliveManager.shared.keepAliveOn {
            KeepAliveManager.shared.setKeepAlive(true)
            keepAliveOwnedByTorrents = true
            AppLogger.shared.log("BT", "下载中，自动开启静音保活")
        } else if !hasActive, keepAliveOwnedByTorrents {
            KeepAliveManager.shared.setKeepAlive(false)
            keepAliveOwnedByTorrents = false
            AppLogger.shared.log("BT", "下载结束，关闭静音保活")
        }
    }
}

#if MM_BT_ENGINE
extension TorrentManager: SessionDelegate {
    func torrentManager(_ manager: Session, didAddTorrent torrent: TorrentHandle) {
        AppLogger.shared.log("BT", "种子已添加 hash=\(torrent.infoHashes.best.hex.prefix(8))")
    }

    func torrentManager(_ manager: Session,
                        didRemoveTorrentWithHash hashesData: TorrentHashes) {
        AppLogger.shared.log("BT", "种子已移除 hash=\(hashesData.best.hex.prefix(8))")
    }

    func torrentManager(_ manager: Session,
                        didReceiveUpdateForTorrent torrent: TorrentHandle) {
        // 立刻唤醒正在等分片落盘的边下边播连接（消除 250ms 盲轮询延迟）。
        TorrentStreamServer.shared.notifyDataAvailable()
    }

    func torrentManager(_ manager: Session, didErrorOccur error: Error) {
        AppLogger.shared.log("BT", "Session 错误: \(error.localizedDescription)")
    }
}
#endif
