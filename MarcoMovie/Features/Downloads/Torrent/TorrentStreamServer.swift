import Foundation
import Network

/// 边下边播本地 HTTP 服务：把正在下载的种子文件以 Range 方式喂给播放器。
///
/// - 仅监听 127.0.0.1 随机端口，路径带一次性 token，外部不可达。
/// - 顺序下载 + 首尾片优先由 TorrentManager 设置；本服务在发送每块前
///   等待该区间数据落盘（availability 回调报告文件内连续可用字节），
///   未就绪时挂起响应而非断开，播放器表现为缓冲。
/// - 支持 AVPlayer / mpv 的单段 Range 请求与拖动（新 Range 新连接）。
final class TorrentStreamServer {
    static let shared = TorrentStreamServer()

    struct StreamTarget {
        var fileURL: URL
        var fileSize: Int64
        var contentType: String
        /// 实时按字节区间 [start, endInclusive] 查询是否已落盘（支持尾部 moov 与任意拖动）。
        var isRangeAvailable: (_ start: Int64, _ endInclusive: Int64) -> Bool

        init(fileURL: URL,
             fileSize: Int64,
             contentType: String,
             isRangeAvailable: @escaping (_ start: Int64, _ endInclusive: Int64) -> Bool) {
            self.fileURL = fileURL
            self.fileSize = fileSize
            self.contentType = contentType
            self.isRangeAvailable = isRangeAvailable
        }

        /// 兼容按连续可用字节数初始化。
        init(fileURL: URL,
             fileSize: Int64,
             contentType: String,
             availableBytes: @escaping () -> Int64) {
            self.fileURL = fileURL
            self.fileSize = fileSize
            self.contentType = contentType
            self.isRangeAvailable = { _, endInclusive in
                availableBytes() > endInclusive
            }
        }
    }

    private var listener: NWListener?
    private var targets: [String: StreamTarget] = [:]
    private var waiters: [UUID: () -> Void] = [:]
    private let lock = NSLock()
    private let readySemaphore = DispatchSemaphore(value: 0)
    private var didSignalReady = false
    private let ioQueue = DispatchQueue(label: "app.marcomovie.bt.stream", qos: .userInitiated, attributes: .concurrent)
    private(set) var port: UInt16 = 0

    private init() {}

    /// 注册一个可播文件，返回播放 URL（服务未启动时自动启动）。
    func register(token: String, target: StreamTarget) -> URL? {
        lock.withLock { targets[token] = target }
        guard startIfNeeded() else { return nil }
        if port == 0 {
            _ = readySemaphore.wait(timeout: .now() + 1.5)
        }
        guard port != 0 else { return nil }
        let ext = target.fileURL.pathExtension
        let name = ext.isEmpty ? "stream" : "stream.\(ext)"
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(name)")
    }

    func unregister(token: String) {
        lock.withLock { targets[token] = nil }
    }

    /// 收到新 BT 分片更新时立刻唤醒所有挂起等待数据的边下边播连接。
    func notifyDataAvailable() {
        let callbacks: [() -> Void] = lock.withLock {
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for cb in callbacks {
            ioQueue.async(execute: cb)
        }
    }

    private func startIfNeeded() -> Bool {
        if listener != nil { return true }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state {
                    self.port = listener.port?.rawValue ?? 0
                    self.lock.withLock {
                        if !self.didSignalReady {
                            self.didSignalReady = true
                            self.readySemaphore.signal()
                        }
                    }
                    AppLogger.shared.log("BT", "边下边播服务就绪 port=\(self.port)")
                } else if case .failed = state {
                    self.lock.withLock {
                        if !self.didSignalReady {
                            self.didSignalReady = true
                            self.readySemaphore.signal()
                        }
                    }
                }
            }
            listener.start(queue: ioQueue)
            self.listener = listener
            return true
        } catch {
            AppLogger.shared.log("BT", "边下边播服务启动失败: \(error.localizedDescription)")
            return false
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: ioQueue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
                let leftover = Data(buffer[headerEnd.upperBound...])
                self.respond(connection, header: header, leftover: leftover)
            } else if isComplete || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, header: String, leftover: Data) {
        let lines = header.split(separator: "\r\n").map(String.init)
        guard let requestLine = lines.first else {
            connection.cancel()
            return
        }
        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else {
            send(connection, status: "405 Method Not Allowed", headers: [:], body: nil)
            return
        }
        // 路径 /<token>/<name>
        let path = parts[1].split(separator: "?").first.map(String.init) ?? parts[1]
        let segments = path.split(separator: "/").map(String.init)
        guard let token = segments.first else {
            send(connection, status: "404 Not Found", headers: [:], body: nil)
            return
        }
        let target = lock.withLock { targets[token] }
        guard let target else {
            send(connection, status: "404 Not Found", headers: [:], body: nil)
            return
        }

        var rangeHeader: String?
        var wantsClose = false
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("connection:") && lower.contains("close") {
                wantsClose = true
            }
        }
        guard let range = HTTPRange.parse(rangeHeader, fileSize: target.fileSize) else {
            send(connection, status: "416 Range Not Satisfiable",
                 headers: ["Content-Range": "bytes */\(target.fileSize)"], body: nil)
            return
        }

        let keepAlive = !wantsClose
        let isPartial = rangeHeader != nil
        let length = range.upperBound - range.lowerBound + 1
        var headers: [String: String] = [
            "Content-Type": target.contentType,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Connection": keepAlive ? "keep-alive" : "close",
        ]
        if isPartial {
            headers["Content-Range"] =
                "bytes \(range.lowerBound)-\(range.upperBound)/\(target.fileSize)"
        }
        let head = "HTTP/1.1 \(isPartial ? "206 Partial Content" : "200 OK")\r\n"
            + headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
            + "\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                connection.cancel()
                return
            }
            if parts[0] == "HEAD" {
                if keepAlive {
                    self.receiveRequest(connection, buffer: leftover)
                } else {
                    connection.cancel()
                }
                return
            }
            // 单次 Range 请求只打开一次 FileHandle（复用直至本 Range 发送完成）。
            self.streamBody(connection, target: target, fileHandle: nil,
                            offset: range.lowerBound, remaining: length,
                            keepAlive: keepAlive, leftover: leftover,
                            startedWaitingAt: nil)
        })
    }

    /// 分块发送，等待该区间分片落盘时优先由 notifyDataAvailable 立即唤醒（80ms 兜底），
    /// 复用同一个 FileHandle 消除每 256KiB 开关文件句柄的开销。
    private func streamBody(_ connection: NWConnection,
                            target: StreamTarget,
                            fileHandle: FileHandle?,
                            offset: Int64,
                            remaining: Int64,
                            keepAlive: Bool,
                            leftover: Data,
                            startedWaitingAt: Date?) {
        func closeAndFinish(keep: Bool) {
            try? fileHandle?.close()
            if keep {
                receiveRequest(connection, buffer: leftover)
            } else {
                connection.cancel()
            }
        }
        guard remaining > 0 else {
            closeAndFinish(keep: keepAlive)
            return
        }
        let chunkSize = min(Int64(256 * 1024), remaining)
        let endInclusive = offset + chunkSize - 1
        if !target.isRangeAvailable(offset, endInclusive) {
            let waitStart = startedWaitingAt ?? Date()
            if Date().timeIntervalSince(waitStart) > 120 {
                AppLogger.shared.log("BT", "边下边播等待数据超时 offset=\(offset)")
                closeAndFinish(keep: false)
                return
            }
            let waiterId = UUID()
            var fired = false
            let fireLock = NSLock()
            let resume: () -> Void = { [weak self] in
                let shouldRun: Bool = fireLock.withLock {
                    if fired { return false }
                    fired = true
                    return true
                }
                guard shouldRun, let self else { return }
                self.lock.withLock { _ = self.waiters.removeValue(forKey: waiterId) }
                self.streamBody(connection, target: target, fileHandle: fileHandle,
                                offset: offset, remaining: remaining,
                                keepAlive: keepAlive, leftover: leftover,
                                startedWaitingAt: waitStart)
            }
            lock.withLock { waiters[waiterId] = resume }
            ioQueue.asyncAfter(deadline: .now() + 0.08, execute: resume)
            return
        }

        let handle: FileHandle
        if let existing = fileHandle {
            handle = existing
        } else if let opened = try? FileHandle(forReadingFrom: target.fileURL) {
            handle = opened
        } else {
            // 文件刚创建尚未在磁盘可见时短暂等待再重试。
            let waitStart = startedWaitingAt ?? Date()
            if Date().timeIntervalSince(waitStart) > 30 {
                closeAndFinish(keep: false)
                return
            }
            ioQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.streamBody(connection, target: target, fileHandle: nil,
                                 offset: offset, remaining: remaining,
                                 keepAlive: keepAlive, leftover: leftover,
                                 startedWaitingAt: waitStart)
            }
            return
        }

        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readData(ofLength: Int(chunkSize))
            guard !data.isEmpty else {
                try? handle.close()
                connection.cancel()
                return
            }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard error == nil, let self else {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                self.streamBody(connection, target: target, fileHandle: handle,
                                offset: offset + Int64(data.count),
                                remaining: remaining - Int64(data.count),
                                keepAlive: keepAlive, leftover: leftover,
                                startedWaitingAt: nil)
            })
        } catch {
            try? handle.close()
            connection.cancel()
        }
    }

    private func send(_ connection: NWConnection, status: String,
                      headers: [String: String], body: Data?) {
        var all = headers
        all["Content-Length"] = "\(body?.count ?? 0)"
        all["Connection"] = "close"
        let head = "HTTP/1.1 \(status)\r\n"
            + all.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
            + "\r\n\r\n"
        var payload = Data(head.utf8)
        if let body { payload.append(body) }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
