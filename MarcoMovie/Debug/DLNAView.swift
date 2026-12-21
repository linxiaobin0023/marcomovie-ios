// MarcoMovie Debug · DLNA 单播发现测试
// 由验证套件迁入：组播尝试 + /24 单播 SSDP 扫描 + Bonjour 浏览。
// AppLogger 由 Logging 层提供（同名类型），本文件不重复定义。

import Foundation
import SwiftUI

struct DLNADevice: Identifiable {
    let id: String          // LOCATION URL
    let location: String
    let st: String
    let server: String
    var friendlyName: String = ""
    var deviceType: String = ""
    var modelName: String = ""
}

final class DLNAManager: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var devices: [DLNADevice] = []
    @Published var scanning = false
    @Published var localIP: String = "未获取"

    private var browsers: [NetServiceBrowser] = []
    private var bonjourStopWork: DispatchWorkItem?

    // MARK: 本机 IP

    func refreshLocalIP() {
        localIP = Self.localIPv4() ?? "未获取（不在 Wi-Fi？）"
        AppLogger.shared.log("DLNA", "本机局域网 IP：\(localIP)")
    }

    static func localIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == sa_family_t(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var addr = interface.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: buf)
                if name == "en0" { return ip }
                if fallback == nil && !ip.hasPrefix("169.254") { fallback = ip }
            }
            ptr = interface.ifa_next
        }
        return fallback
    }

    // MARK: SSDP

    private func msearchMessage(st: String) -> String {
        "M-SEARCH * HTTP/1.1\r\n" +
        "HOST: 239.255.255.250:1900\r\n" +
        "MAN: \"ssdp:discover\"\r\n" +
        "MX: 2\r\n" +
        "ST: \(st)\r\n" +
        "\r\n"
    }

    private func makeSocket() -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: 0) // INADDR_ANY
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            let e = errno
            AppLogger.shared.log("DLNA", "UDP bind 失败 errno=\(e) \(String(cString: strerror(e)))")
            close(fd)
            return -1
        }
        return fd
    }

    @discardableResult
    private func sendUDP(fd: Int32, ip: String, port: UInt16, message: String) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr(ip))
        let bytes = Array(message.utf8)
        let sent = bytes.withUnsafeBufferPointer { buf in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent >= 0
    }

    private func collectResponses(fd: Int32, seconds: TimeInterval,
                                  into found: inout [String: DLNADevice]) {
        let deadline = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            var src = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = buffer.withUnsafeMutableBufferPointer { buf in
                withUnsafeMutablePointer(to: &src) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, buf.baseAddress, buf.count, 0, $0, &srcLen)
                    }
                }
            }
            if received <= 0 { continue }
            let text = String(decoding: buffer[0..<received], as: UTF8.self)
            var headers: [String: String] = [:]
            for line in text.components(separatedBy: "\r\n") {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = value
                }
            }
            guard let location = headers["LOCATION"], !location.isEmpty else { continue }
            var srcBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &src.sin_addr, &srcBuf, socklen_t(INET_ADDRSTRLEN))
            let fromIP = String(cString: srcBuf)
            if found[location] == nil {
                found[location] = DLNADevice(id: location, location: location,
                                              st: headers["ST"] ?? "",
                                              server: headers["SERVER"] ?? "")
                AppLogger.shared.log("DLNA", "响应 from=\(fromIP) ST=\(headers["ST"] ?? "?") LOCATION=\(location) SERVER=\(headers["SERVER"] ?? "?")")
            }
        }
    }

    private func fetchDescription(_ device: DLNADevice) -> DLNADevice {
        var result = device
        guard let url = URL(string: device.location) else { return result }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let semaphore = DispatchSemaphore(value: 0)
        var xmlText: String?
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let data = data {
                xmlText = String(data: data, encoding: .utf8)
            } else if let error = error {
                AppLogger.shared.log("DLNA", "描述抓取失败 \(device.location)：\(error.localizedDescription)")
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 6)
        if let xml = xmlText {
            result.friendlyName = Self.xmlValue(xml, tag: "friendlyName")
            result.deviceType = Self.xmlValue(xml, tag: "deviceType")
            result.modelName = Self.xmlValue(xml, tag: "modelName")
            AppLogger.shared.log("DLNA", "设备：\(result.friendlyName) type=\(result.deviceType) model=\(result.modelName)")
        }
        return result
    }

    private static func xmlValue(_ xml: String, tag: String) -> String {
        guard let open = xml.range(of: "<\(tag)>"),
              let close = xml.range(of: "</\(tag)>", range: open.upperBound..<xml.endIndex) else {
            return ""
        }
        return String(xml[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 全流程：组播尝试（无 multicast entitlement 时预期被拦）→ /24 单播两轮 → 抓描述。Bonjour 另行并行。
    func scan() {
        guard !scanning else { return }
        scanning = true
        devices = []
        refreshLocalIP()
        startBonjour()
        let myIP = localIP
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let started = Date()
            let fd = self.makeSocket()
            guard fd >= 0 else {
                DispatchQueue.main.async { self.scanning = false }
                return
            }
            defer { close(fd) }

            // 1) 组播尝试：无 multicast entitlement 时预期 sendto 失败，记录 errno 即可
            let multicastOK = self.sendUDP(fd: fd, ip: "239.255.255.250", port: 1900,
                                           message: self.msearchMessage(st: "ssdp:all"))
            if multicastOK {
                AppLogger.shared.log("DLNA", "组播 M-SEARCH 发送成功（出乎预期，说明 host 可能带 multicast entitlement）")
            } else {
                let e = errno
                AppLogger.shared.log("DLNA", "组播发送被拦（预期内）errno=\(e) \(String(cString: strerror(e)))")
            }

            // 2) /24 单播扫描，两轮 ST
            var found: [String: DLNADevice] = [:]
            let parts = myIP.split(separator: ".")
            if parts.count == 4 {
                let prefix = parts[0...2].joined(separator: ".")
                for st in ["ssdp:all", "urn:schemas-upnp-org:device:MediaRenderer:1"] {
                    AppLogger.shared.log("DLNA", "单播扫描开始 ST=\(st) 网段=\(prefix).0/24")
                    let message = self.msearchMessage(st: st)
                    var sentCount = 0
                    var failCount = 0
                    for host in 1...254 {
                        let ip = "\(prefix).\(host)"
                        if ip == myIP { continue }
                        if self.sendUDP(fd: fd, ip: ip, port: 1900, message: message) {
                            sentCount += 1
                        } else {
                            failCount += 1
                        }
                    }
                    AppLogger.shared.log("DLNA", "本轮已发送 \(sentCount) 个，失败 \(failCount) 个，收集响应 4 秒…")
                    self.collectResponses(fd: fd, seconds: 4, into: &found)
                }
            } else {
                AppLogger.shared.log("DLNA", "无法解析本机 IP（\(myIP)），跳过单播扫描；请确认已连 Wi-Fi 并允许本地网络权限")
            }

            // 3) 抓设备描述
            var enriched: [DLNADevice] = []
            for device in found.values.sorted(by: { $0.location < $1.location }) {
                enriched.append(self.fetchDescription(device))
            }
            let elapsed = Date().timeIntervalSince(started)
            AppLogger.shared.log("DLNA", "扫描结束：发现 \(enriched.count) 台设备，总耗时 \(String(format: "%.1f", elapsed)) 秒")
            DispatchQueue.main.async {
                self.devices = enriched
                self.scanning = false
            }
        }
    }

    /// 手动 IP 单播查询
    func querySingleIP(_ ip: String) {
        let target = ip.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fd = self.makeSocket()
            guard fd >= 0 else { return }
            defer { close(fd) }
            AppLogger.shared.log("DLNA", "手动单播查询 \(target):1900")
            _ = self.sendUDP(fd: fd, ip: target, port: 1900,
                             message: self.msearchMessage(st: "ssdp:all"))
            var found: [String: DLNADevice] = [:]
            self.collectResponses(fd: fd, seconds: 3, into: &found)
            if found.isEmpty {
                AppLogger.shared.log("DLNA", "手动查询 \(target) 无响应")
            } else {
                let enriched = found.values.map { self.fetchDescription($0) }
                DispatchQueue.main.async {
                    for device in enriched where !self.devices.contains(where: { $0.id == device.id }) {
                        self.devices.append(device)
                    }
                }
            }
        }
    }

    // MARK: Bonjour

    private func startBonjour() {
        stopBonjour()
        for type in ["_airplay._tcp.", "_googlecast._tcp.", "_dlna._tcp."] {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(browser)
            AppLogger.shared.log("BONJOUR", "开始浏览 \(type)")
        }
        let work = DispatchWorkItem { [weak self] in
            self?.stopBonjour()
            AppLogger.shared.log("BONJOUR", "浏览结束（6 秒）")
        }
        bonjourStopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func stopBonjour() {
        bonjourStopWork?.cancel()
        bonjourStopWork = nil
        for browser in browsers { browser.stop() }
        browsers = []
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        AppLogger.shared.log("BONJOUR", "发现 \(service.type) name=\(service.name) host=\(service.hostName ?? "?") port=\(service.port)")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        AppLogger.shared.log("BONJOUR", "浏览失败：\(errorDict)")
    }
}

struct DLNAView: View {
    @StateObject private var manager = DLNAManager()
    @State private var manualIP = ""

    var body: some View {
        MMFormPage {
            MMInfoSection(title: "DLNA 单播发现测试") {
                HStack { Text("本机 IP"); Spacer(); Text(manager.localIP) }
                Button(manager.scanning ? "扫描中…" : "开始扫描（组播尝试 + /24 单播 + Bonjour）") {
                    manager.scan()
                }
                .disabled(manager.scanning)
                Text("首次扫描会弹本地网络权限，必须允许。组播发送失败是预期结果，看单播能否发现设备。")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
            }
            MMInfoSection(title: "手动 IP 查询") {
                HStack {
                    TextField("如 192.168.1.50", text: $manualIP)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.numbersAndPunctuation)
                    Button("查询") { manager.querySingleIP(manualIP) }
                }
            }
            MMInfoSection(title: "发现的设备（\(manager.devices.count)）") {
                if manager.devices.isEmpty {
                    Text("暂无").foregroundColor(MMDesign.textSecondary)
                }
                ForEach(manager.devices) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.friendlyName.isEmpty ? device.location : device.friendlyName)
                            .font(.headline)
                        Text(device.deviceType).font(.caption)
                        Text(device.location).font(.caption2).foregroundColor(MMDesign.textSecondary)
                    }
                }
            }
        }
        .navigationTitle("DLNA 发现测试")
        .mmNavigationBar()
        .mmHideTabBar()
        .onAppear { manager.refreshLocalIP() }
    }
}
