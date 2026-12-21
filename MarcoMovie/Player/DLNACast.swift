import Foundation

/// DLNA 投屏发送（AVTransport）。
///
/// 发现复用 DLNAManager 的 /24 单播 SSDP（无组播 entitlement 的 iOS 解法）；
/// 本文件补发送侧：抓设备描述 XML 解析 AVTransport controlURL →
/// SOAP SetAVTransportURI + Play/Pause/Stop/Seek/GetPositionInfo。
/// 注意：渲染器直接拉取播放直链，源站若要求 Referer/Cookie 头可能拉不到，
/// 此时 UI 明确提示改用 AirPlay。
struct DLNARenderer: Identifiable, Equatable {
    let id: String           // LOCATION
    let name: String
    let location: String
    let controlURL: String   // AVTransport 控制地址（绝对 URL）
}

enum DLNACastError: Error, LocalizedError {
    case noAVTransport(String)
    case soapFault(String)
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .noAVTransport(let name): return "「\(name)」没有 AVTransport 服务，无法投屏"
        case .soapFault(let detail): return "投屏设备拒绝：\(detail)"
        case .http(let code): return "投屏请求 HTTP \(code)"
        }
    }
}

@MainActor
final class DLNACaster: ObservableObject {
    @Published var renderers: [DLNARenderer] = []
    @Published var scanning = false
    @Published var activeRenderer: DLNARenderer?
    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var statusText = ""

    private let discovery = DLNAManager()
    private var pollTask: Task<Void, Never>?

    /// 扫描并解析出可投屏设备（MediaRenderer + AVTransport）。
    func scan() {
        guard !scanning else { return }
        scanning = true
        statusText = "正在发现投屏设备…"
        discovery.scan()
        Task {
            // DLNAManager.scan 为回调式：轮询其 scanning 标志（约 10 秒）。
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !discovery.scanning { break }
            }
            var found: [DLNARenderer] = []
            for device in discovery.devices {
                if let renderer = await Self.resolveRenderer(device) {
                    found.append(renderer)
                }
            }
            renderers = found
            scanning = false
            statusText = found.isEmpty
                ? "没发现可投屏设备（确认电视/盒子与手机同一 Wi-Fi）"
                : "发现 \(found.count) 台设备"
        }
    }

    /// 投屏当前直链并从 position 处播放；返回是否成功。
    @discardableResult
    func cast(to renderer: DLNARenderer, url: String, title: String, startAt: Double) async -> Bool {
        activeRenderer = renderer
        statusText = "正在投到「\(renderer.name)」…"
        do {
            try await Self.soap(renderer: renderer, action: "SetAVTransportURI", body: """
                <InstanceID>0</InstanceID><CurrentURI>\(Self.xmlEscape(url))</CurrentURI>\
                <CurrentURIMetaData>\(Self.xmlEscape(Self.didlMetadata(url: url, title: title)))</CurrentURIMetaData>
                """)
            try await Self.soap(renderer: renderer, action: "Play",
                                body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
            if startAt > 5 {
                try? await seek(to: startAt)
            }
            isPlaying = true
            statusText = "已投到「\(renderer.name)」"
            startPolling()
            AppLogger.shared.log("DLNA", "投屏成功 \(renderer.name) url=\(url)")
            return true
        } catch {
            activeRenderer = nil
            isPlaying = false
            statusText = error.localizedDescription
            AppLogger.shared.log("DLNA", "投屏失败 \(renderer.name)：\(error.localizedDescription)")
            return false
        }
    }

    func togglePlay() async {
        guard let renderer = activeRenderer else { return }
        do {
            try await Self.soap(renderer: renderer,
                                action: isPlaying ? "Pause" : "Play",
                                body: isPlaying
                                    ? "<InstanceID>0</InstanceID>"
                                    : "<InstanceID>0</InstanceID><Speed>1</Speed>")
            isPlaying.toggle()
        } catch {
            statusText = error.localizedDescription
        }
    }

    func seek(to seconds: Double) async throws {
        guard let renderer = activeRenderer else { return }
        try await Self.soap(renderer: renderer, action: "Seek", body: """
            <InstanceID>0</InstanceID><Unit>REL_TIME</Unit>\
            <Target>\(Self.formatHMS(seconds))</Target>
            """)
        position = seconds
    }

    func stop() async {
        pollTask?.cancel()
        if let renderer = activeRenderer {
            try? await Self.soap(renderer: renderer, action: "Stop",
                                 body: "<InstanceID>0</InstanceID>")
        }
        activeRenderer = nil
        isPlaying = false
        position = 0
        duration = 0
        statusText = "已停止投屏"
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let renderer = self.activeRenderer else { return }
                if let info = try? await Self.soap(
                    renderer: renderer, action: "GetPositionInfo",
                    body: "<InstanceID>0</InstanceID>") {
                    if let rel = Self.xmlValue(info, tag: "RelTime") {
                        self.position = Self.parseHMS(rel)
                    }
                    if let track = Self.xmlValue(info, tag: "TrackDuration") {
                        self.duration = Self.parseHMS(track)
                    }
                }
            }
        }
    }

    // MARK: - 设备描述解析

    /// 抓描述 XML，找 AVTransport 服务的 controlURL（相对地址按 URLBase/LOCATION 解析）。
    nonisolated static func resolveRenderer(_ device: DLNADevice) async -> DLNARenderer? {
        guard let url = URL(string: device.location),
              let data = try? await HTTPClient.shared.getData(url: url),
              let xml = String(data: data, encoding: .utf8),
              let control = avTransportControlURL(descriptionXML: xml, location: device.location)
        else { return nil }
        let name = device.friendlyName.isEmpty
            ? (xmlValue(xml, tag: "friendlyName") ?? device.location)
            : device.friendlyName
        return DLNARenderer(id: device.location, name: name,
                            location: device.location, controlURL: control)
    }

    /// 纯函数（单测覆盖）：从描述 XML 提取 AVTransport controlURL 绝对地址。
    nonisolated static func avTransportControlURL(descriptionXML xml: String, location: String) -> String? {
        // 逐个 <service> 块找 serviceType 含 AVTransport 的 controlURL
        let serviceBlocks = xml.components(separatedBy: "<service>")
        for block in serviceBlocks.dropFirst() {
            guard block.contains("AVTransport"),
                  let control = xmlValue(block, tag: "controlURL"), !control.isEmpty
            else { continue }
            if control.hasPrefix("http://") || control.hasPrefix("https://") {
                return control
            }
            let base = xmlValue(xml, tag: "URLBase") ?? location
            if let baseURL = URL(string: base),
               let resolved = URL(string: control, relativeTo: baseURL) {
                return resolved.absoluteString
            }
            return control
        }
        return nil
    }

    // MARK: - SOAP

    @discardableResult
    nonisolated static func soap(renderer: DLNARenderer, action: String, body: String) async throws -> String {
        let envelope = soapEnvelope(action: action, body: body)
        guard let url = URL(string: renderer.controlURL) else {
            throw DLNACastError.noAVTransport(renderer.name)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"",
            forHTTPHeaderField: "SOAPACTION")
        request.httpBody = Data(envelope.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            if let fault = xmlValue(text, tag: "errorDescription") {
                throw DLNACastError.soapFault(fault)
            }
            throw DLNACastError.http(http.statusCode)
        }
        return text
    }

    nonisolated static func soapEnvelope(action: String, body: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">\
        \(body)</u:\(action)></s:Body></s:Envelope>
        """
    }

    nonisolated static func didlMetadata(url: String, title: String) -> String {
        let mime = mimeType(for: url)
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" \
        xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">\
        <item id="0" parentID="-1" restricted="1">\
        <dc:title>\(xmlEscape(title))</dc:title>\
        <upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="http-get:*:\(mime):*">\(xmlEscape(url))</res>\
        </item></DIDL-Lite>
        """
    }

    nonisolated static func mimeType(for url: String) -> String {
        let lower = url.lowercased()
        if lower.contains(".m3u8") { return "application/vnd.apple.mpegurl" }
        if lower.contains(".mkv") { return "video/x-matroska" }
        if lower.contains(".ts") { return "video/mp2t" }
        if lower.contains(".flv") { return "video/x-flv" }
        return "video/mp4"
    }

    nonisolated static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    nonisolated static func xmlValue(_ xml: String, tag: String) -> String? {
        guard let open = xml.range(of: "<\(tag)>"),
              let close = xml.range(of: "</\(tag)>", range: open.upperBound..<xml.endIndex)
        else { return nil }
        let value = String(xml[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    nonisolated static func formatHMS(_ seconds: Double) -> String {
        let total = max(Int(seconds), 0)
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    nonisolated static func parseHMS(_ text: String) -> Double {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return 0 }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
}
