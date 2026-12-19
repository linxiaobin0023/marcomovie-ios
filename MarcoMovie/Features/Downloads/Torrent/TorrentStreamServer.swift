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
        /// 文件内从 0 起连续已下载字节数（边下边播可用水位）。
        var availableBytes: () -> Int64
    }

    private var listener: NWListener?
    private var targets: [String: StreamTarget] = [:]
    private let lock = NSLock()
    private(set) var port: UInt16 = 0

    private init() {}

    /// 注册一个可播文件，返回播放 URL（服务未启动时自动启动）。
    func register(token: String, target: StreamTarget) -> URL? {
        lock.lock()
        targets[token] = target
        lock.unlock()
        guard startIfNeeded() else { return nil }
        // listener 就绪是异步的，端口可能尚未分配；短暂等待。
        for _ in 0..<50 where port == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard port != 0 else { return nil }
        let ext = target.fileURL.pathExtension
        let name = ext.isEmpty ? "stream" : "stream.\(ext)"
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(name)")
    }

    func unregister(token: String) {
        lock.lock()
        targets[token] = nil
        lock.unlock()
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
                if case .ready = state {
                    self?.port = listener.port?.rawValue ?? 0
                    AppLogger.shared.log("BT", "边下边播服务就绪 port=\(self?.port ?? 0)")
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
            return true
        } catch {
            AppLogger.shared.log("BT", "边下边播服务启动失败: \(error.localizedDescription)")
            return false
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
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
                self.respond(connection, header: header)
            } else if isComplete || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, header: String) {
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
        lock.lock()
        let target = targets[token]
        lock.unlock()
        guard let target else {
            send(connection, status: "404 Not Found", headers: [:], body: nil)
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard let range = HTTPRange.parse(rangeHeader, fileSize: target.fileSize) else {
            send(connection, status: "416 Range Not Satisfiable",
                 headers: ["Content-Range": "bytes */\(target.fileSize)"], body: nil)
            return
        }

        let isPartial = rangeHeader != nil
        let length = range.upperBound - range.lowerBound + 1
        var headers: [String: String] = [
            "Content-Type": target.contentType,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Connection": "close",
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
                connection.cancel()
                return
            }
            self.streamBody(connection, target: target,
                            offset: range.lowerBound, remaining: length)
        })
    }

    /// 分块发送，发送前等待数据落盘（最长挂起 120 秒/块）。
    private func streamBody(_ connection: NWConnection, target: StreamTarget,
                            offset: Int64, remaining: Int64, waited: TimeInterval = 0) {
        guard remaining > 0 else {
            connection.cancel()
            return
        }
        let chunkSize = min(Int64(256 * 1024), remaining)
        let needed = offset + chunkSize
        if target.availableBytes() < needed {
            if waited > 120 {
                AppLogger.shared.log("BT", "边下边播等待数据超时 offset=\(offset)")
                connection.cancel()
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) {
                [weak self] in
                self?.streamBody(connection, target: target, offset: offset,
                                 remaining: remaining, waited: waited + 0.25)
            }
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: target.fileURL) else {
            connection.cancel()
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readData(ofLength: Int(chunkSize))
            guard !data.isEmpty else {
                connection.cancel()
                return
            }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard error == nil, let self else {
                    connection.cancel()
                    return
                }
                self.streamBody(connection, target: target,
                                offset: offset + Int64(data.count),
                                remaining: remaining - Int64(data.count))
            })
        } catch {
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
