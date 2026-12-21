import Foundation
#if MM_BT_ENGINE
import Darwin
#endif

#if MM_BT_ENGINE
/// BTRuntime.framework 动态加载器：
/// 将 LibTorrent.framework（3.04MB，334 个 C++ 静态构造器）与 OpenSSL.framework（4.56MB）
/// 移出宿主 `otool -L`，冷启动零映射；仅在首次解析 .torrent 或启动 BT 任务时按需 `dlopen`。
final class BTRuntimeAPI {
    typealias FreeStrFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias ParseTorrentDataFn = @convention(c) (UnsafePointer<UInt8>?, Int32) -> UnsafeMutablePointer<CChar>?
    typealias UpdateCallback = @convention(c) () -> Void
    typealias LogCallback = @convention(c) (UnsafePointer<CChar>?) -> Void
    typealias SessionCreateFn = @convention(c) (
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        UpdateCallback?,
        LogCallback?
    ) -> Int64
    typealias SessionFindOrAddFn = @convention(c) (Int64, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int64
    typealias HandleVoidFn = @convention(c) (Int64) -> Void
    typealias HandleConfigureStreamingFn = @convention(c) (Int64, Int32) -> Void
    typealias SessionRemoveHandleFn = @convention(c) (Int64, Int64, Int32) -> Void
    typealias HandleSnapshotJsonFn = @convention(c) (Int64) -> UnsafeMutablePointer<CChar>?
    typealias HandleIsRangeAvailableFn = @convention(c) (Int64, Int32, Int64, Int64, Int32, Int32, Int64, Int64) -> Int32

    let freeStr: FreeStrFn
    let parseTorrentData: ParseTorrentDataFn
    let sessionCreate: SessionCreateFn
    let sessionFindOrAdd: SessionFindOrAddFn
    let handleResume: HandleVoidFn
    let handlePause: HandleVoidFn
    let handleConfigureStreaming: HandleConfigureStreamingFn
    let sessionRemoveHandle: SessionRemoveHandleFn
    let handleSnapshotJson: HandleSnapshotJsonFn
    let handleIsRangeAvailable: HandleIsRangeAvailableFn

    private static let lock = NSLock()
    private static var cached: BTRuntimeAPI?
    private static var lastError: String?

    static var isLoaded: Bool {
        lock.withLock { cached != nil }
    }

    static var loadError: String? {
        lock.withLock { lastError }
    }

    static func load() -> BTRuntimeAPI? {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let start = CFAbsoluteTimeGetCurrent()
        // 优先 privateFrameworksURL（兼容 LiveContainer 路径重映射），并按依赖链显式预加载
        // OpenSSL -> LibTorrent -> BTRuntime：预编译 LibTorrent.framework 的 LC_RPATH 不含 @loader_path/..，
        // 先以绝对路径加载 OpenSSL/LibTorrent 让 dyld 按 install_name 命中已映射映像，彻底脱离 @executable_path 赌博。
        var fwDirs: [URL] = []
        if let fwDir = Bundle.main.privateFrameworksURL {
            fwDirs.append(fwDir)
        }
        let bundleFwDir = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        if !fwDirs.contains(where: { $0.standardizedFileURL.path == bundleFwDir.standardizedFileURL.path }) {
            fwDirs.append(bundleFwDir)
        }
        for dep in ["OpenSSL.framework/OpenSSL", "LibTorrent.framework/LibTorrent"] {
            var depLoaded = false
            for dir in fwDirs {
                let p = dir.appendingPathComponent(dep).path
                if FileManager.default.fileExists(atPath: p),
                   dlopen(p, RTLD_NOW | RTLD_GLOBAL) != nil {
                    depLoaded = true
                    break
                }
            }
            if !depLoaded {
                _ = dlopen("@rpath/\(dep)", RTLD_NOW | RTLD_GLOBAL)
            }
        }
        var candidates = fwDirs.map { $0.appendingPathComponent("BTRuntime.framework/BTRuntime").path }
        candidates.append("@rpath/BTRuntime.framework/BTRuntime")
        var handle: UnsafeMutableRawPointer?
        var errMsg = ""
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                break
            }
            if let cErr = dlerror() {
                errMsg = String(cString: cErr)
            }
        }
        guard let handle else {
            let message = "BTRuntime.framework 加载失败：\(errMsg)"
            lock.withLock { lastError = message }
            AppLogger.shared.log("BT", message)
            return nil
        }

        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let freeStr: FreeStrFn = sym("mm_bt_free_str"),
              let parseTorrentData: ParseTorrentDataFn = sym("mm_bt_parse_torrent_data"),
              let sessionCreate: SessionCreateFn = sym("mm_bt_session_create"),
              let sessionFindOrAdd: SessionFindOrAddFn = sym("mm_bt_session_find_or_add"),
              let handleResume: HandleVoidFn = sym("mm_bt_handle_resume"),
              let handlePause: HandleVoidFn = sym("mm_bt_handle_pause"),
              let handleConfigureStreaming: HandleConfigureStreamingFn = sym("mm_bt_handle_configure_streaming"),
              let sessionRemoveHandle: SessionRemoveHandleFn = sym("mm_bt_session_remove_handle"),
              let handleSnapshotJson: HandleSnapshotJsonFn = sym("mm_bt_handle_snapshot_json"),
              let handleIsRangeAvailable: HandleIsRangeAvailableFn = sym("mm_bt_handle_is_range_available")
        else {
            let message = "BTRuntime.framework 符号缺失"
            lock.withLock { lastError = message }
            AppLogger.shared.log("BT", message)
            return nil
        }

        let api = BTRuntimeAPI(
            freeStr: freeStr,
            parseTorrentData: parseTorrentData,
            sessionCreate: sessionCreate,
            sessionFindOrAdd: sessionFindOrAdd,
            handleResume: handleResume,
            handlePause: handlePause,
            handleConfigureStreaming: handleConfigureStreaming,
            sessionRemoveHandle: sessionRemoveHandle,
            handleSnapshotJson: handleSnapshotJson,
            handleIsRangeAvailable: handleIsRangeAvailable
        )
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        AppLogger.shared.log("BT", "BTRuntime.framework（含 LibTorrent/OpenSSL）按需 dlopen 就绪 耗时=\(ms)ms")
        return lock.withLock {
            if let existing = cached { return existing }
            cached = api
            lastError = nil
            return api
        }
    }

    private init(
        freeStr: @escaping FreeStrFn,
        parseTorrentData: @escaping ParseTorrentDataFn,
        sessionCreate: @escaping SessionCreateFn,
        sessionFindOrAdd: @escaping SessionFindOrAddFn,
        handleResume: @escaping HandleVoidFn,
        handlePause: @escaping HandleVoidFn,
        handleConfigureStreaming: @escaping HandleConfigureStreamingFn,
        sessionRemoveHandle: @escaping SessionRemoveHandleFn,
        handleSnapshotJson: @escaping HandleSnapshotJsonFn,
        handleIsRangeAvailable: @escaping HandleIsRangeAvailableFn
    ) {
        self.freeStr = freeStr
        self.parseTorrentData = parseTorrentData
        self.sessionCreate = sessionCreate
        self.sessionFindOrAdd = sessionFindOrAdd
        self.handleResume = handleResume
        self.handlePause = handlePause
        self.handleConfigureStreaming = handleConfigureStreaming
        self.sessionRemoveHandle = sessionRemoveHandle
        self.handleSnapshotJson = handleSnapshotJson
        self.handleIsRangeAvailable = handleIsRangeAvailable
    }

    struct ParsedTorrent: Decodable {
        let hash: String
        let name: String
    }

    struct SnapshotFile: Decodable {
        let index: Int
        let path: String
        let size: Int64
        let downloaded: Int64
        let begin: Int
        let end: Int
    }

    struct Snapshot: Decodable {
        let hasMetadata: Bool
        let isFinished: Bool
        let isSeed: Bool
        let state: Int
        let name: String
        let progressWanted: Double
        let total: Int64
        let totalWanted: Int64
        let totalWantedDone: Int64
        let downloadRate: Int64
        let uploadRate: Int64
        let peers: Int
        let seeds: Int
        let piecesCount: Int
        let files: [SnapshotFile]
    }

    func decodeCString<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?, as type: T.Type) -> T? {
        guard let ptr else { return nil }
        defer { freeStr(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

private let btSessionUpdateCallback: @convention(c) () -> Void = {
    // 立刻唤醒正在等分片落盘的边下边播连接（消除 250ms 盲轮询延迟）。
    TorrentStreamServer.shared.notifyDataAvailable()
}

private let btSessionLogCallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { msg in
    guard let msg else { return }
    AppLogger.shared.log("BT", String(cString: msg))
}
#endif

/// BT/磁力下载管理（libtorrent，经 BTRuntime.framework 按需 dlopen 加载）。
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
    private var api: BTRuntimeAPI?
    private var sessionId: Int64 = 0
    private var handles: [UUID: Int64] = [:]
    #endif
    private var pollTimer: Timer?
    private let pollQueue = DispatchQueue(label: "app.marcomovie.bt.poll", qos: .utility)
    private var pollInFlight = false
    private var keepAliveOwnedByTorrents = false

    static var isEngineAvailable: Bool {
        #if MM_BT_ENGINE
        return true
        #else
        return false
        #endif
    }

    static var isRuntimeLoaded: Bool {
        #if MM_BT_ENGINE
        return BTRuntimeAPI.isLoaded
        #else
        return false
        #endif
    }

    /// 供单元测试调用：真实执行 BTRuntime.framework（含 LibTorrent/OpenSSL）按需 dlopen + 校验 + Session 创建。
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? {
        #if MM_BT_ENGINE
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let api = BTRuntimeAPI.load() else {
            return (false, 0, BTRuntimeAPI.loadError ?? "load failed")
        }
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let junk = Data("not-a-torrent".utf8)
        let parsed: BTRuntimeAPI.ParsedTorrent? = junk.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return api.decodeCString(api.parseTorrentData(ptr, Int32(junk.count)), as: BTRuntimeAPI.ParsedTorrent.self)
        }
        guard parsed == nil else {
            return (false, loadMs, "invalid torrent unexpectedly parsed")
        }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("bt-dlopen-\(UUID().uuidString)", isDirectory: true)
        let dlDir = base.appendingPathComponent("downloads", isDirectory: true)
        let torDir = base.appendingPathComponent("torrents", isDirectory: true)
        let frDir = base.appendingPathComponent("fast-resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: torDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: frDir, withIntermediateDirectories: true)
        let sid: Int64 = dlDir.path.withCString { dl in
            torDir.path.withCString { tor in
                frDir.path.withCString { fr in
                    api.sessionCreate(dl, tor, fr, nil, nil)
                }
            }
        }
        return (sid > 0, loadMs, "sid=\(sid)")
        #else
        return nil
        #endif
    }

    private override init() {
        super.init()
        #if MM_BT_ENGINE
        // 延迟到首次使用再 dlopen BTRuntime + 建 Session，避免无 BT 任务时映射库或起 DHT 线程。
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
        guard let runtime = ensureAPI() else {
            AppLogger.shared.log("BT", BTRuntimeAPI.loadError ?? "BTRuntime 加载失败")
            return nil
        }
        let parsed: BTRuntimeAPI.ParsedTorrent? = data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return runtime.decodeCString(
                runtime.parseTorrentData(ptr, Int32(data.count)),
                as: BTRuntimeAPI.ParsedTorrent.self
            )
        }
        guard let file = parsed else {
            AppLogger.shared.log("BT", ".torrent 文件无效")
            return nil
        }
        let hash = file.hash.lowercased()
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
        if let existingHandle = handles[record.id], let runtime = api {
            runtime.handleResume(existingHandle)
            update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
            refreshKeepAlive()
            return
        }
        guard let (runtime, sid) = ensureSession() else {
            update(record.id) {
                $0.state = "failed"
                $0.errorMessage = "BT 引擎初始化失败"
            }
            return
        }
        let isMagnet: Int32 = TorrentMagnet.isMagnet(record.url) ? 1 : 0
        let handleId: Int64 = record.url.withCString { urlCStr in
            if let hash = record.infoHash {
                return hash.withCString { hashCStr in
                    runtime.sessionFindOrAdd(sid, hashCStr, urlCStr, isMagnet)
                }
            }
            return runtime.sessionFindOrAdd(sid, nil, urlCStr, isMagnet)
        }
        guard handleId != 0 else {
            update(record.id) {
                $0.state = "failed"
                $0.errorMessage = "添加种子失败（链接或文件无效）"
            }
            AppLogger.shared.log("BT", "添加种子失败 \(record.title)")
            return
        }
        adopt(handleId, runtime: runtime, for: record)
        #else
        update(record.id) {
            $0.state = "failed"
            $0.errorMessage = "BT 引擎未编入此构建"
        }
        #endif
    }

    func pause(_ record: DownloadRecord) {
        #if MM_BT_ENGINE
        if let handleId = handles[record.id], let runtime = api {
            runtime.handlePause(handleId)
        }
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
        if let handleId = handles[record.id], let runtime = api, sessionId != 0 {
            runtime.sessionRemoveHandle(sessionId, handleId, 1)
            handles[record.id] = nil
        }
        if let hash = record.infoHash {
            TorrentStreamServer.shared.unregister(token: hash)
            try? FileManager.default.removeItem(
                at: torrentsDirectory.appendingPathComponent("\(hash).torrent"))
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

    /// 供 DownloadsView.body 渲染期 O(1) 判断是否已拿到元数据可边下边播（零 C++ IPC、零 JSON 解码）。
    func canStream(_ record: DownloadRecord) -> Bool {
        liveInfo[record.id]?.hasMetadata == true
    }

    /// 边下边播：元数据到达且主视频文件已选定时返回本地 Range 播放 URL。
    /// 闭包按区间实时查询 libtorrent 活跃分片位图，支持尾部 moov 原子与任意拖动。
    func streamingURL(for record: DownloadRecord) -> URL? {
        #if MM_BT_ENGINE
        guard let handleId = handles[record.id],
              let runtime = api,
              let snapshot = runtime.decodeCString(runtime.handleSnapshotJson(handleId), as: BTRuntimeAPI.Snapshot.self),
              snapshot.hasMetadata,
              let file = mainVideoFile(in: snapshot, preferredIndex: record.fileIndex)
        else { return nil }

        // 多文件种子优先把带宽集中到当前播放的视频文件，同时开启顺序 + 首尾片优先。
        let priorityTarget: Int32 = snapshot.files.count > 1 ? Int32(file.index) : -1
        runtime.handleConfigureStreaming(handleId, priorityTarget)

        let fileURL = DownloadManager.downloadsDirectory
            .appendingPathComponent(file.path)
        let begin = Int32(file.begin)
        let end = Int32(file.end)
        let fileSize = file.size
        let targetFileIndex = Int32(file.index)

        // 计算目标文件在整个种子字节流里的精确偏移与标准分片长度。
        var fileByteOffset: Int64 = 0
        for entry in snapshot.files {
            if entry.index == file.index { break }
            fileByteOffset += entry.size
        }
        let pieceLength = Self.inferPieceLength(totalBytes: snapshot.total,
                                                totalPieces: snapshot.piecesCount,
                                                fallbackFileSize: fileSize,
                                                filePieceCount: max(1, file.end - file.begin + 1))

        return TorrentStreamServer.shared.register(
            token: record.infoHash ?? record.id.uuidString,
            target: .init(
                fileURL: fileURL,
                fileSize: fileSize,
                contentType: Self.contentType(for: file.path),
                isRangeAvailable: { start, endInclusive in
                    runtime.handleIsRangeAvailable(
                        handleId,
                        targetFileIndex,
                        fileByteOffset,
                        pieceLength,
                        begin,
                        end,
                        start,
                        endInclusive
                    ) != 0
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
    private func ensureAPI() -> BTRuntimeAPI? {
        if let api { return api }
        guard let loaded = BTRuntimeAPI.load() else { return nil }
        api = loaded
        return loaded
    }

    private func ensureSession() -> (BTRuntimeAPI, Int64)? {
        guard let runtime = ensureAPI() else { return nil }
        if sessionId != 0 { return (runtime, sessionId) }
        let sid: Int64 = DownloadManager.downloadsDirectory.path.withCString { dl in
            torrentsDirectory.path.withCString { tor in
                fastResumeDirectory.path.withCString { fr in
                    runtime.sessionCreate(dl, tor, fr, btSessionUpdateCallback, btSessionLogCallback)
                }
            }
        }
        guard sid != 0 else { return nil }
        sessionId = sid
        return (runtime, sid)
    }

    private func adopt(_ handleId: Int64, runtime: BTRuntimeAPI, for record: DownloadRecord) {
        handles[record.id] = handleId
        // 边下边播配置：顺序下载 + 首尾片优先（起播与拖动尾部索引）。
        runtime.handleConfigureStreaming(handleId, -1)
        runtime.handleResume(handleId)
        update(record.id) { $0.state = "downloading"; $0.errorMessage = nil }
        startPolling()
        refreshKeepAlive()
        AppLogger.shared.log("BT", "开始下载 \(record.title) hash=\(record.infoHash?.prefix(8) ?? "-")")
    }

    private func mainVideoFile(in snapshot: BTRuntimeAPI.Snapshot,
                               preferredIndex: Int?) -> BTRuntimeAPI.SnapshotFile? {
        let files = snapshot.files
        if let preferredIndex,
           let preferred = files.first(where: { $0.index == preferredIndex }) {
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
        guard let runtime = api, !pollInFlight else { return }
        let handleSnapshot = handles
        guard !handleSnapshot.isEmpty else {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        let recordsById = Dictionary(uniqueKeysWithValues: AppStore.shared.downloads.map { ($0.id, $0) })
        pollInFlight = true
        // C++ snapshot 采集与 JSON 解码全部在后台串行队列完成，主线程仅做单次差分合并更新。
        pollQueue.async { [weak self] in
            guard let self else { return }
            var results: [(UUID, LiveInfo, BTRuntimeAPI.Snapshot, BTRuntimeAPI.SnapshotFile?, Bool)] = []
            results.reserveCapacity(handleSnapshot.count)
            for (id, handleId) in handleSnapshot {
                guard let record = recordsById[id],
                      let snapshot = runtime.decodeCString(runtime.handleSnapshotJson(handleId), as: BTRuntimeAPI.Snapshot.self)
                else { continue }
                let info = LiveInfo(
                    downloadRate: snapshot.downloadRate,
                    uploadRate: snapshot.uploadRate,
                    peers: snapshot.peers,
                    seeds: snapshot.seeds,
                    stateText: Self.stateText(snapshot.state),
                    hasMetadata: snapshot.hasMetadata)
                let mainFile = self.mainVideoFile(in: snapshot, preferredIndex: record.fileIndex)
                let finished = snapshot.isFinished || snapshot.isSeed
                    || snapshot.state == 3 || snapshot.state == 4
                results.append((id, info, snapshot, mainFile, finished))
            }
            DispatchQueue.main.async {
                self.pollInFlight = false
                var anyActive = false
                var newLive = self.liveInfo
                var liveChanged = false
                var finishedTitles: [String] = []
                AppStore.shared.performBatch {
                    for (id, info, snapshot, mainFile, finished) in results {
                        if newLive[id] != info {
                            newLive[id] = info
                            liveChanged = true
                        }
                        guard var record = AppStore.shared.downloads.first(where: { $0.id == id }) else { continue }
                        if record.state == "downloading" { anyActive = true }
                        let oldRecord = record
                        if snapshot.hasMetadata, !snapshot.name.isEmpty,
                           record.title.hasPrefix("磁力 ") {
                            record.title = snapshot.name
                        }
                        record.progress = snapshot.progressWanted
                        record.downloadedBytes = snapshot.totalWantedDone
                        record.totalBytes = snapshot.totalWanted
                        if let file = mainFile {
                            record.fileIndex = file.index
                            record.fileName = file.path
                        }
                        if finished {
                            record.state = "completed"
                            record.progress = 1
                        } else if record.state != "paused" {
                            record.state = "downloading"
                        }
                        if record != oldRecord {
                            AppStore.shared.updateDownload(record)
                        }
                        if finished && oldRecord.state != "completed" {
                            finishedTitles.append(record.title)
                        }
                    }
                }
                if liveChanged {
                    self.liveInfo = newLive
                }
                for title in finishedTitles {
                    AppLogger.shared.log("BT", "下载完成 \(title)")
                }
                if !anyActive {
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                }
                TorrentStreamServer.shared.notifyDataAvailable()
                self.refreshKeepAlive()
            }
        }
    }

    private static func stateText(_ state: Int) -> String {
        switch state {
        case 0: return "校验文件中"
        case 1: return "获取元数据中"
        case 2: return "下载中"
        case 3: return "已完成"
        case 4: return "做种中"
        case 5: return "校验续传数据"
        case 6: return "已暂停"
        case 7: return "存储错误"
        default: return "下载中"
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
