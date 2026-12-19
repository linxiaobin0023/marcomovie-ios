import Foundation
import LibTorrent

// MARK: - BTRuntime 动态插件 C ABI 桥接层
//
// 编译进独立动态框架 BTRuntime.framework（链接 LibTorrent.xcframework / OpenSSL.xcframework）。
// 宿主仅 embed 不 link，冷启动零映射、零 334 个 C++ 静态构造器；
// 首次有 BT/磁力任务或用户发起磁力下载时才由 TorrentManager 按需 dlopen。

private final class BTRuntimeRegistry: NSObject, SessionDelegate {
    static let shared = BTRuntimeRegistry()

    private let lock = NSLock()
    private var nextId: Int64 = 1
    private var sessions: [Int64: Session] = [:]
    private var handles: [Int64: TorrentHandle] = [:]
    private var handleLastRefresh: [Int64: CFAbsoluteTime] = [:]
    private var updateCallbacks: [ObjectIdentifier: @convention(c) () -> Void] = [:]
    private var logCallbacks: [ObjectIdentifier: @convention(c) (UnsafePointer<CChar>?) -> Void] = [:]

    private func allocIdLocked() -> Int64 {
        let id = nextId
        nextId += 1
        return id
    }

    private func emitLog(_ session: Session, _ msg: String) {
        let cb = lock.withLock { logCallbacks[ObjectIdentifier(session)] }
        guard let cb else { return }
        msg.withCString { cb($0) }
    }

    func createSession(downloadsURL: URL,
                       torrentsURL: URL,
                       fastResumeURL: URL,
                       onUpdate: (@convention(c) () -> Void)?,
                       onLog: (@convention(c) (UnsafePointer<CChar>?) -> Void)?) -> Int64 {
        let settings = Session.Settings()
        settings.agentName = "MarcoMovie/0.1.0 libtorrent"
        settings.peerFingerprint = "-MM0100-"
        settings.maxActiveTorrents = 8
        settings.maxDownloadingTorrents = 4
        settings.maxUploadingTorrents = 4
        settings.maxDownloadSpeed = 0
        settings.maxUploadSpeed = 0
        settings.isDhtEnabled = true
        settings.isLsdEnabled = true
        settings.isUtpEnabled = true
        settings.isUpnpEnabled = true
        settings.isNatEnabled = true
        settings.preallocateStorage = false
        // LibTorrent 内部 settingsPack 直接对这几个 NSString 调 UTF8String -> strlen，
        // 若不显式赋非 nil 初值会触发 NULL 解引用崩溃。
        settings.outgoingInterfaces = ""
        settings.listenInterfaces = "0.0.0.0:6881,[::]:6881"
        settings.port = 6881
        settings.portBindRetries = 10
        settings.proxyType = .none
        settings.proxyHostname = ""
        settings.proxyUsername = ""
        settings.proxyPassword = ""

        let session = Session(
            downloadsURL,
            torrentsPath: torrentsURL,
            fastResumePath: fastResumeURL,
            settings: settings,
            storages: [:]
        )
        let key = ObjectIdentifier(session)
        let id: Int64 = lock.withLock {
            let sid = allocIdLocked()
            sessions[sid] = session
            if let onUpdate { updateCallbacks[key] = onUpdate }
            if let onLog { logCallbacks[key] = onLog }
            return sid
        }
        session.add(self)
        emitLog(session, "libtorrent Session 已创建，恢复种子 \(session.torrents.count) 个")
        return id
    }

    func findOrAdd(sessionId: Int64, infoHash: String?, urlOrPath: String, isMagnet: Bool) -> Int64 {
        guard let session = lock.withLock({ sessions[sessionId] }) else { return 0 }
        let handle: TorrentHandle?
        if let hash = infoHash?.lowercased(), !hash.isEmpty,
           let restored = session.torrents.first(where: { h in
               h.infoHashes.best.hex.lowercased() == hash
                   || h.infoHashes.v1.hex.lowercased() == hash
           }) {
            handle = restored
        } else {
            let downloadable: (any Downloadable)?
            if isMagnet {
                downloadable = URL(string: urlOrPath).flatMap { MagnetURI(with: $0) }
            } else if let data = try? Data(contentsOf: URL(fileURLWithPath: urlOrPath)) {
                downloadable = TorrentFile(with: data)
            } else {
                downloadable = nil
            }
            handle = downloadable.flatMap { session.addTorrent($0) }
        }
        guard let handle else { return 0 }
        return lock.withLock {
            let hid = allocIdLocked()
            handles[hid] = handle
            return hid
        }
    }

    func handle(for id: Int64) -> TorrentHandle? {
        lock.withLock { handles[id] }
    }

    func remove(sessionId: Int64, handleId: Int64, deleteFiles: Bool) {
        let pair: (Session?, TorrentHandle?) = lock.withLock {
            let s = sessions[sessionId]
            let h = handles.removeValue(forKey: handleId)
            handleLastRefresh.removeValue(forKey: handleId)
            return (s, h)
        }
        if let session = pair.0, let handle = pair.1 {
            session.removeTorrent(handle, deleteFiles: deleteFiles)
        }
    }

    func isRangeAvailable(handleId: Int64,
                          targetFileIndex: Int32,
                          fileByteOffset: Int64,
                          pieceLength: Int64,
                          beginPiece: Int,
                          endPiece: Int,
                          startOffset: Int64,
                          endInclusive: Int64) -> Bool {
        guard let handle = lock.withLock({ handles[handleId] }) else { return false }
        let shouldRefresh: Bool = lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            let prev = handleLastRefresh[handleId] ?? 0
            if now - prev >= 0.1 {
                handleLastRefresh[handleId] = now
                return true
            }
            return false
        }
        if shouldRefresh {
            handle.updateSnapshot()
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
        let firstPiece = max(beginPiece, min(endPiece, Int((fileByteOffset + startOffset) / pieceLength)))
        let lastPiece = max(beginPiece, min(endPiece, Int((fileByteOffset + endInclusive) / pieceLength)))
        guard firstPiece <= lastPiece, lastPiece < livePieces.count else { return false }
        for idx in firstPiece...lastPiece {
            if !livePieces[idx].boolValue { return false }
        }
        return true
    }

    // MARK: - SessionDelegate

    func torrentManager(_ manager: Session, didAddTorrent torrent: TorrentHandle) {
        emitLog(manager, "种子已添加 hash=\(torrent.infoHashes.best.hex.prefix(8))")
    }

    func torrentManager(_ manager: Session, didRemoveTorrentWithHash hashesData: TorrentHashes) {
        emitLog(manager, "种子已移除 hash=\(hashesData.best.hex.prefix(8))")
    }

    func torrentManager(_ manager: Session, didReceiveUpdateForTorrent torrent: TorrentHandle) {
        let cb = lock.withLock { updateCallbacks[ObjectIdentifier(manager)] }
        cb?()
    }

    func torrentManager(_ manager: Session, didErrorOccur error: Error) {
        emitLog(manager, "Session 错误: \(error.localizedDescription)")
    }
}

private func makeCString(_ string: String) -> UnsafeMutablePointer<CChar>? {
    string.withCString { strdup($0) }
}

private func stateCode(_ state: TorrentHandle.State) -> Int {
    switch state {
    case .checkingFiles: return 0
    case .downloadingMetadata: return 1
    case .downloading: return 2
    case .finished: return 3
    case .seeding: return 4
    case .checkingResumeData: return 5
    case .paused: return 6
    case .storageError: return 7
    @unknown default: return 2
    }
}

@_cdecl("mm_bt_free_str")
public func mm_bt_free_str(_ ptr: UnsafeMutablePointer<CChar>?) {
    guard let ptr else { return }
    free(ptr)
}

@_cdecl("mm_bt_parse_torrent_data")
public func mm_bt_parse_torrent_data(_ bytes: UnsafePointer<UInt8>?, _ length: Int32) -> UnsafeMutablePointer<CChar>? {
    guard let bytes, length > 0 else { return nil }
    let data = Data(bytes: bytes, count: Int(length))
    guard let file = TorrentFile(with: data) else { return nil }
    let payload: [String: String] = [
        "hash": file.infoHashes.best.hex.lowercased(),
        "name": file.name,
    ]
    guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
          let json = String(data: jsonData, encoding: .utf8)
    else { return nil }
    return makeCString(json)
}

@_cdecl("mm_bt_session_create")
public func mm_bt_session_create(
    _ downloadsPath: UnsafePointer<CChar>?,
    _ torrentsPath: UnsafePointer<CChar>?,
    _ fastResumePath: UnsafePointer<CChar>?,
    _ updateCallback: (@convention(c) () -> Void)?,
    _ logCallback: (@convention(c) (UnsafePointer<CChar>?) -> Void)?
) -> Int64 {
    guard let downloadsPath, let torrentsPath, let fastResumePath else { return 0 }
    return BTRuntimeRegistry.shared.createSession(
        downloadsURL: URL(fileURLWithPath: String(cString: downloadsPath)),
        torrentsURL: URL(fileURLWithPath: String(cString: torrentsPath)),
        fastResumeURL: URL(fileURLWithPath: String(cString: fastResumePath)),
        onUpdate: updateCallback,
        onLog: logCallback
    )
}

@_cdecl("mm_bt_session_find_or_add")
public func mm_bt_session_find_or_add(
    _ sessionId: Int64,
    _ infoHash: UnsafePointer<CChar>?,
    _ urlOrPath: UnsafePointer<CChar>?,
    _ isMagnet: Int32
) -> Int64 {
    guard let urlOrPath else { return 0 }
    return BTRuntimeRegistry.shared.findOrAdd(
        sessionId: sessionId,
        infoHash: infoHash.map { String(cString: $0) },
        urlOrPath: String(cString: urlOrPath),
        isMagnet: isMagnet != 0
    )
}

@_cdecl("mm_bt_handle_resume")
public func mm_bt_handle_resume(_ handleId: Int64) {
    BTRuntimeRegistry.shared.handle(for: handleId)?.resume()
}

@_cdecl("mm_bt_handle_pause")
public func mm_bt_handle_pause(_ handleId: Int64) {
    BTRuntimeRegistry.shared.handle(for: handleId)?.pause()
}

@_cdecl("mm_bt_handle_configure_streaming")
public func mm_bt_handle_configure_streaming(_ handleId: Int64, _ prioritizeFileIndex: Int32) {
    guard let handle = BTRuntimeRegistry.shared.handle(for: handleId) else { return }
    if prioritizeFileIndex >= 0 {
        handle.setAllFilesPriority(.lowPriority)
        handle.setFilePriority(.topPriority, at: Int(prioritizeFileIndex))
    }
    handle.setSequentialDownload(true)
    handle.setFirstLastPriorityDownload(true)
}

@_cdecl("mm_bt_session_remove_handle")
public func mm_bt_session_remove_handle(_ sessionId: Int64, _ handleId: Int64, _ deleteFiles: Int32) {
    BTRuntimeRegistry.shared.remove(sessionId: sessionId, handleId: handleId, deleteFiles: deleteFiles != 0)
}

@_cdecl("mm_bt_handle_snapshot_json")
public func mm_bt_handle_snapshot_json(_ handleId: Int64) -> UnsafeMutablePointer<CChar>? {
    guard let handle = BTRuntimeRegistry.shared.handle(for: handleId) else { return nil }
    handle.updateSnapshot()
    let s = handle.snapshot
    let filesPayload: [[String: Any]] = s.files.map { f in
        [
            "index": Int(f.index),
            "path": f.path,
            "size": Int64(f.size),
            "downloaded": Int64(f.downloaded),
            "begin": Int(f.begin_idx),
            "end": Int(f.end_idx),
        ]
    }
    let payload: [String: Any] = [
        "hasMetadata": s.hasMetadata,
        "isFinished": s.isFinished,
        "isSeed": s.isSeed,
        "state": stateCode(s.state),
        "name": s.name,
        "progressWanted": s.progressWanted,
        "total": Int64(s.total),
        "totalWanted": Int64(s.totalWanted),
        "totalWantedDone": Int64(s.totalWantedDone),
        "downloadRate": Int64(s.downloadRate),
        "uploadRate": Int64(s.uploadRate),
        "peers": Int(s.numberOfPeers),
        "seeds": Int(s.numberOfSeeds),
        "piecesCount": s.pieces?.count ?? 0,
        "files": filesPayload,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let json = String(data: data, encoding: .utf8)
    else { return nil }
    return makeCString(json)
}

@_cdecl("mm_bt_handle_is_range_available")
public func mm_bt_handle_is_range_available(
    _ handleId: Int64,
    _ targetFileIndex: Int32,
    _ fileByteOffset: Int64,
    _ pieceLength: Int64,
    _ beginPiece: Int32,
    _ endPiece: Int32,
    _ startOffset: Int64,
    _ endInclusive: Int64
) -> Int32 {
    let ok = BTRuntimeRegistry.shared.isRangeAvailable(
        handleId: handleId,
        targetFileIndex: targetFileIndex,
        fileByteOffset: fileByteOffset,
        pieceLength: pieceLength,
        beginPiece: Int(beginPiece),
        endPiece: Int(endPiece),
        startOffset: startOffset,
        endInclusive: endInclusive
    )
    return ok ? 1 : 0
}
