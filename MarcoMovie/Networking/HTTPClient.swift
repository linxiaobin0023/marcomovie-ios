import Foundation

/// HTTP 错误。httpStatus 携带状态码与响应体片段，便于定位源站问题。
enum HTTPError: Error, LocalizedError {
    case invalidURL(String)
    case httpStatus(code: Int, body: String?)
    case emptyResponse
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "无效的 URL: \(url)"
        case .httpStatus(let code, let body):
            if let body = body, !body.isEmpty {
                return "HTTP \(code): \(body.prefix(200))"
            }
            return "HTTP \(code)"
        case .emptyResponse:
            return "服务器返回空响应"
        case .transport(let message):
            return "网络错误: \(message)"
        }
    }
}

/// URLSession 封装：统一 User-Agent、默认请求头合并、共享 Cookie 存储、超时与日志。
/// 引擎层统一走这里，不要各自建 URLSession（Cookie/UA 一致性依赖此单例）。
final class HTTPClient {
    static let shared = HTTPClient()

    /// 统一 UA：TVBox/CatVod 生态常用 okhttp UA，订阅与采集接口按此分流。
    static let userAgent = "okhttp/4.12.0"

    /// 浏览器级 UA：脚本文件下载用（GitLab/GitHub 类托管对 okhttp UA 易 403）。
    static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 12
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BingTVHTTP", isDirectory: true)
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024,
                                   diskCapacity: 48 * 1024 * 1024,
                                   directory: cacheDir)
        session = URLSession(configuration: config)
    }

    // MARK: - GET

    func getData(url: URL, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(headers, to: &request)
        return try await perform(request)
    }

    func getData(url: String, headers: [String: String] = [:]) async throws -> Data {
        guard let parsed = URL(string: url) else { throw HTTPError.invalidURL(url) }
        return try await getData(url: parsed, headers: headers)
    }

    func getString(url: URL, headers: [String: String] = [:], encoding: String.Encoding = .utf8) async throws -> String {
        let data = try await getData(url: url, headers: headers)
        if let text = String(data: data, encoding: encoding) {
            return text
        }
        // 源站编码五花八门：指定编码解码失败时用 UTF-8 有损解码兜底，保证不抛错丢数据。
        return String(decoding: data, as: UTF8.self)
    }

    func getString(url: String, headers: [String: String] = [:], encoding: String.Encoding = .utf8) async throws -> String {
        guard let parsed = URL(string: url) else { throw HTTPError.invalidURL(url) }
        return try await getString(url: parsed, headers: headers, encoding: encoding)
    }

    // MARK: - 原始请求（JS 宿主桥 req 用：不因状态码抛错）

    /// 发送任意请求，返回 (数据, 状态码, 响应头)。仅传输层失败抛错。
    func send(request: URLRequest) async throws -> (data: Data, status: Int, headers: [String: String]) {
        var req = request
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        }
        let start = Date()
        do {
            let (data, response) = try await session.data(for: req)
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            if let http {
                for (key, value) in http.allHeaderFields {
                    headers[String(describing: key)] = String(describing: value)
                }
            }
            AppLogger.shared.log("HTTP", "\(req.httpMethod ?? "GET") host=\(req.url?.host ?? "-") -> \(http?.statusCode ?? 0) \(data.count)B \(elapsed)ms")
            return (data, http?.statusCode ?? 0, headers)
        } catch {
            AppLogger.shared.log("HTTP", "\(req.httpMethod ?? "GET") host=\(req.url?.host ?? "-") 失败: \(error.localizedDescription)")
            throw HTTPError.transport(error.localizedDescription)
        }
    }

    // MARK: - POST 表单

    func postForm(url: URL, params: [String: String], headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(headers, to: &request)
        if request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = Self.formEncode(params).data(using: .utf8)
        return try await perform(request)
    }

    func postForm(url: String, params: [String: String], headers: [String: String] = [:]) async throws -> Data {
        guard let parsed = URL(string: url) else { throw HTTPError.invalidURL(url) }
        return try await postForm(url: parsed, params: params, headers: headers)
    }

    // MARK: - 内部

    /// 默认头（UA / Accept）先写入，调用方 headers 同名覆盖。
    private func applyHeaders(_ headers: [String: String], to request: inout URLRequest) {
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let method = request.httpMethod ?? "GET"
        let start = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            guard let http = response as? HTTPURLResponse else {
                AppLogger.shared.log("HTTP", "\(method) host=\(request.url?.host ?? "-") 非 HTTP 响应 \(elapsed)ms")
                return data
            }
            AppLogger.shared.log("HTTP", "\(method) host=\(request.url?.host ?? "-") -> \(http.statusCode) \(data.count)B \(elapsed)ms")
            guard (200...299).contains(http.statusCode) else {
                throw HTTPError.httpStatus(code: http.statusCode,
                                           body: String(data: data, encoding: .utf8))
            }
            return data
        } catch let error as HTTPError {
            throw error
        } catch {
            AppLogger.shared.log("HTTP", "\(method) host=\(request.url?.host ?? "-") 失败: \(error.localizedDescription)")
            throw HTTPError.transport(error.localizedDescription)
        }
    }

    private static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params
            .sorted { $0.key < $1.key }
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }
}

/// 共享有界临时会话流式下载器（供源分发索引/源包与外挂字幕共用）：
/// - 独立 ephemeral 会话，不读不写共享 Cookie 罐；
/// - 流式累计字节数，超 maxBytes 立即取消任务防大文件先 OOM；
/// - 每跳 30x 重定向由调用方 redirectHandler 决定放行/脱敏或拒绝。
enum BoundedHTTPDownloadError: Error {
    case redirectRejected
    case sizeLimitExceeded
}

enum BoundedHTTPDownloader {
    static func download(
        request: URLRequest,
        maxBytes: Int,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        redirectHandler: @escaping (_ response: HTTPURLResponse, _ newRequest: URLRequest) -> URLRequest?
    ) async throws -> (data: Data, statusCode: Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false

        let delegate = Delegate(maxBytes: maxBytes, redirectHandler: redirectHandler)
        let session = URLSession(configuration: configuration,
                                 delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if delegate.attach(continuation: continuation,
                                   task: task, session: session) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate {
        private let maxBytes: Int
        private let redirectHandler: (HTTPURLResponse, URLRequest) -> URLRequest?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(data: Data, statusCode: Int), Error>?
        private var task: URLSessionDataTask?
        private var cancelled = false
        private var buffer = Data()
        private var statusCode = 0
        private var rejectedRedirect = false
        private var exceededLimit = false

        init(maxBytes: Int,
             redirectHandler: @escaping (HTTPURLResponse, URLRequest) -> URLRequest?) {
            self.maxBytes = max(maxBytes, 1)
            self.redirectHandler = redirectHandler
        }

        func attach(continuation: CheckedContinuation<(data: Data, statusCode: Int), Error>,
                    task: URLSessionDataTask,
                    session: URLSession) -> Bool {
            lock.lock()
            self.task = task
            if cancelled {
                lock.unlock()
                session.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let activeTask = task
            lock.unlock()
            activeTask?.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let forwarded = redirectHandler(response, request) else {
                lock.lock()
                rejectedRedirect = true
                lock.unlock()
                completionHandler(nil)
                task.cancel()
                return
            }
            completionHandler(forwarded)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if response.expectedContentLength > Int64(maxBytes) {
                lock.lock()
                statusCode = code
                exceededLimit = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.lock()
            statusCode = code
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            var shouldCancel = false
            lock.lock()
            if buffer.count + data.count > maxBytes {
                exceededLimit = true
                shouldCancel = true
            } else {
                buffer.append(data)
            }
            lock.unlock()
            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            lock.lock()
            let cont = continuation
            continuation = nil
            let isRejected = rejectedRedirect
            let isExceeded = exceededLimit
            let data = buffer
            let code = statusCode
            lock.unlock()
            guard let cont else { return }
            if isRejected {
                cont.resume(throwing: BoundedHTTPDownloadError.redirectRejected)
            } else if isExceeded {
                cont.resume(throwing: BoundedHTTPDownloadError.sizeLimitExceeded)
            } else if let error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: (data: data, statusCode: code))
            }
        }
    }
}
