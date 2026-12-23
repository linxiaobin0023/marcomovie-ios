import Foundation
import Network

/// 纯 Swift 本地原生流媒体代理（127.0.0.1:0）：
///
/// 使用 Apple Network.framework + URLSession（硬件加速 BoringSSL AES-GCM、HTTP/2、Keep-Alive），
/// 替代 OpenJDK Zero 解释执行的 Java TLS + 16KB 拷贝循环，用于：
/// 1. 承接 CSP 插件返回带自定义请求头（Referer/User-Agent/Cookie/Origin）的上游直链，
///    解决 AVPlayer 忽略或丢失部分自定义请求头的问题同时保持原生满速流式传输；
/// 2. 供 CspProxyServer.java 通过本机鉴权端点 `POST /register` 交棒带头 302 重定向。
final class NativeMediaProxyServer {
    static let shared = NativeMediaProxyServer()

    private struct Target {
        let url: URL
        let headers: [String: String]
        let createdAt: Date
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.marcomovie.native-media-proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var targets: [String: Target] = [:]
    private let maxTargets = 128
    private let targetTTL: TimeInterval = 3600

    /// 进程级随机本机注册鉴权密钥（只传递给同进程 Java CspProxyServer）。
    let controlSecret: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    private lazy var upstreamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 0 // 媒体流不限制总播放时长
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: streamDelegate, delegateQueue: nil)
    }()
    private let streamDelegate = StreamDelegate()

    private init() {}

    /// 启动（幂等）并返回绑定端口（127.0.0.1:<port>）。
    @discardableResult
    func ensureStarted() -> Int? {
        lock.lock()
        if boundPort > 0, listener != nil {
            let p = Int(boundPort)
            lock.unlock()
            return p
        }
        lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        guard let newListener = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        var resolvedPort: UInt16 = 0

        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let port = newListener.port?.rawValue, port > 0 {
                    resolvedPort = port
                    self?.lock.lock()
                    self?.boundPort = port
                    self?.lock.unlock()
                }
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        lock.lock()
        if boundPort > 0, listener != nil {
            let p = Int(boundPort)
            lock.unlock()
            newListener.cancel()
            return p
        }
        listener = newListener
        lock.unlock()

        newListener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2.0)

        lock.lock()
        let finalPort = boundPort > 0 ? Int(boundPort) : (resolvedPort > 0 ? Int(resolvedPort) : nil)
        if finalPort == nil {
            listener?.cancel()
            listener = nil
        }
        lock.unlock()
        return finalPort
    }

    /// 注册一个上游媒体地址和请求头，返回本机原生代理 URL。
    /// 网盘直链且加速开启时交棒多连接 Range 代理（突破单连接限速）。
    func register(url: URL, headers: [String: String]) -> String? {
        if let cloud = CloudRangeProxy.shared.registerUpstream(url: url, headers: headers) {
            return cloud
        }
        guard let port = ensureStarted() else { return nil }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let now = Date()
        lock.lock()
        if targets.count >= maxTargets {
            let expired = targets.filter { now.timeIntervalSince($0.value.createdAt) > targetTTL }.map(\.key)
            for k in expired { targets.removeValue(forKey: k) }
            if targets.count >= maxTargets,
               let oldest = targets.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                targets.removeValue(forKey: oldest)
            }
        }
        targets[token] = Target(url: url, headers: headers, createdAt: now)
        lock.unlock()
        let ext = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
        return "http://127.0.0.1:\(port)/stream/\(token)\(ext)"
    }

    private func target(for token: String) -> Target? {
        lock.lock()
        defer { lock.unlock() }
        return targets[token]
    }

    // MARK: - HTTP 连接处理

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > 128 * 1024 {
                self.sendSimple(on: connection, status: 431, reason: "Headers Too Large", body: Data())
                return
            }
            if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headData = acc[..<sep.lowerBound]
                let restData = acc[sep.upperBound...]
                self.dispatchRequest(headData: Data(headData), initialBody: Data(restData), on: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, buffer: acc)
        }
    }

    private func dispatchRequest(headData: Data, initialBody: Data, on connection: NWConnection) {
        guard let headText = String(data: headData, encoding: .isoLatin1) else {
            sendSimple(on: connection, status: 400, reason: "Bad Request", body: Data())
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else {
            sendSimple(on: connection, status: 400, reason: "Bad Request", body: Data())
            return
        }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(on: connection, status: 400, reason: "Bad Request", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let pathOnly = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var reqHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            reqHeaders[k] = v
        }

        if method == "POST", pathOnly == "/register" {
            let contentLength = Int(reqHeaders["content-length"] ?? "") ?? 0
            if initialBody.count >= contentLength {
                handleRegister(headers: reqHeaders, body: Data(initialBody.prefix(contentLength)), on: connection)
            } else {
                readRemainingBody(on: connection, acc: initialBody, targetLength: contentLength) { [weak self] body in
                    self?.handleRegister(headers: reqHeaders, body: body, on: connection)
                }
            }
            return
        }

        if pathOnly == "/health" {
            sendSimple(on: connection, status: 200, reason: "OK", body: Data("ok".utf8))
            return
        }

        guard (method == "GET" || method == "HEAD"), pathOnly.hasPrefix("/stream/") else {
            sendSimple(on: connection, status: 404, reason: "Not Found", body: Data())
            return
        }
        let rest = String(pathOnly.dropFirst("/stream/".count))
        let token = rest.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rest
        guard let target = target(for: token) else {
            sendSimple(on: connection, status: 404, reason: "Not Found", body: Data())
            return
        }
        proxyStream(method: method, target: target, clientHeaders: reqHeaders, on: connection)
    }

    private func readRemainingBody(on connection: NWConnection, acc: Data, targetLength: Int,
                                   completion: @escaping (Data) -> Void) {
        if targetLength <= 0 || targetLength > 256 * 1024 {
            sendSimple(on: connection, status: 400, reason: "Bad Request", body: Data())
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: targetLength - acc.count) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var next = acc
            if let data { next.append(data) }
            if next.count >= targetLength {
                completion(Data(next.prefix(targetLength)))
                return
            }
            if isComplete {
                completion(next)
                return
            }
            self.readRemainingBody(on: connection, acc: next, targetLength: targetLength, completion: completion)
        }
    }

    private func handleRegister(headers: [String: String], body: Data, on connection: NWConnection) {
        guard headers["x-proxy-secret"] == controlSecret else {
            sendSimple(on: connection, status: 403, reason: "Forbidden", body: Data())
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let urlStr = obj["url"] as? String,
              let url = URL(string: urlStr),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            sendSimple(on: connection, status: 400, reason: "Bad Request", body: Data())
            return
        }
        let rawHeaders = obj["headers"] as? [String: Any] ?? [:]
        var cleanHeaders: [String: String] = [:]
        for (k, v) in rawHeaders {
            if let s = v as? String, !s.isEmpty { cleanHeaders[k] = s }
        }
        guard let proxied = register(url: url, headers: cleanHeaders) else {
            sendSimple(on: connection, status: 500, reason: "Internal Server Error", body: Data())
            return
        }
        sendSimple(on: connection, status: 200, reason: "OK", body: Data(proxied.utf8))
    }

    private func proxyStream(method: String, target: Target,
                             clientHeaders: [String: String], on connection: NWConnection) {
        var req = URLRequest(url: target.url)
        req.httpMethod = method
        req.timeoutInterval = 25
        for (k, v) in target.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        // 透传客户端 Range / If-Range / Accept 请求头，保持 206 拖拽和断点续传语义
        if let range = clientHeaders["range"] {
            req.setValue(range, forHTTPHeaderField: "Range")
        }
        if let ifRange = clientHeaders["if-range"] {
            req.setValue(ifRange, forHTTPHeaderField: "If-Range")
        }

        let task = upstreamSession.dataTask(with: req)
        streamDelegate.attach(task: task, connection: connection, headOnly: method == "HEAD")
        connection.stateUpdateHandler = { [weak task] state in
            if case .cancelled = state { task?.cancel() }
            if case .failed = state { task?.cancel() }
        }
        task.resume()
    }

    private func sendSimple(on connection: NWConnection, status: Int, reason: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 流式零缓冲转发代理

    private final class StreamDelegate: NSObject, URLSessionDataDelegate {
        private struct Binding {
            let connection: NWConnection
            let headOnly: Bool
            var headersSent: Bool
        }

        private let lock = NSLock()
        private var bindings: [Int: Binding] = [:]

        func attach(task: URLSessionTask, connection: NWConnection, headOnly: Bool) {
            lock.lock()
            bindings[task.taskIdentifier] = Binding(connection: connection, headOnly: headOnly, headersSent: false)
            lock.unlock()
        }

        private func removeBinding(taskId: Int) -> Binding? {
            lock.lock()
            defer { lock.unlock() }
            return bindings.removeValue(forKey: taskId)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            guard var binding = bindings[dataTask.taskIdentifier] else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            binding.headersSent = true
            bindings[dataTask.taskIdentifier] = binding
            lock.unlock()

            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            let reason = HTTPURLResponse.localizedString(forStatusCode: status)
            var out = "HTTP/1.1 \(status) \(reason)\r\n"
            out += "Connection: close\r\n"
            // 不发 CORS *：stream URL 带 token，任意网页不得跨域读流；
            // AVPlayer/mpv 原生客户端不需要 CORS。

            var hasContentType = false
            var hasContentLength = false
            if let fields = http?.allHeaderFields {
                for (rawKey, rawVal) in fields {
                    let k = String(describing: rawKey)
                    let lower = k.lowercased()
                    if lower == "transfer-encoding" || lower == "connection"
                        || lower == "content-encoding" || lower == "keep-alive"
                        || lower.hasPrefix("access-control-") {
                        continue
                    }
                    if lower == "content-type" { hasContentType = true }
                    if lower == "content-length" { hasContentLength = true }
                    let v = String(describing: rawVal).replacingOccurrences(of: "\r", with: "")
                        .replacingOccurrences(of: "\n", with: "")
                    out += "\(k): \(v)\r\n"
                }
            }
            if !hasContentType, let mime = response.mimeType {
                out += "Content-Type: \(mime)\r\n"
            }
            if !hasContentLength, response.expectedContentLength >= 0 {
                out += "Content-Length: \(response.expectedContentLength)\r\n"
            }
            out += "\r\n"

            binding.connection.send(content: Data(out.utf8), completion: .contentProcessed { [weak dataTask] err in
                if err != nil { dataTask?.cancel() }
            })
            completionHandler(binding.headOnly ? .cancel : .allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            let binding = bindings[dataTask.taskIdentifier]
            lock.unlock()
            guard let binding, !binding.headOnly, !data.isEmpty else { return }
            binding.connection.send(content: data, completion: .contentProcessed { [weak dataTask] err in
                if err != nil { dataTask?.cancel() }
            })
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let binding = removeBinding(taskId: task.taskIdentifier) else { return }
            if !binding.headersSent, let error {
                let msg = Data("upstream error: \(error.localizedDescription)".utf8)
                let resp = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: \(msg.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(resp.utf8)
                payload.append(msg)
                binding.connection.send(content: payload, completion: .contentProcessed { _ in
                    binding.connection.cancel()
                })
            } else {
                // 等待队列里所有数据块刷出后再优雅关闭连接
                binding.connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                    binding.connection.cancel()
                })
            }
        }
    }
}
