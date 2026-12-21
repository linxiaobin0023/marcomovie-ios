// MarcoMovie Debug · 后台保活与下载测试
// 由验证套件迁入：静音音频保活、前台/后台会话下载、ATS 明文 HTTP 测试。
// AppLogger 由 Logging 层提供（同名类型），本文件不重复定义。

import AVFoundation
import Foundation
import SwiftUI
import UIKit

// MARK: - 调试下载管理（前台会话 + 后台会话）

final class DebugDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = DebugDownloadManager()

    @Published var foregroundBytes: Int64 = 0
    @Published var foregroundTotal: Int64 = 0
    @Published var foregroundRunning = false
    @Published var backgroundBytes: Int64 = 0
    @Published var backgroundTotal: Int64 = 0
    @Published var backgroundRunning = false

    var backgroundCompletionHandler: (() -> Void)?

    private var foregroundTask: URLSessionDownloadTask?
    private var backgroundTask: URLSessionDownloadTask?

    private lazy var foregroundSession: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }()

    private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "app.marcomovie.ios.bgdownload")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() { super.init() }

    func startForeground(url: URL) {
        foregroundBytes = 0
        foregroundTotal = 0
        let task = foregroundSession.downloadTask(with: url)
        foregroundTask = task
        DispatchQueue.main.async { self.foregroundRunning = true }
        AppLogger.shared.log("DL-FG", "开始前台下载 \(url.absoluteString)")
        task.resume()
    }

    func stopForeground() {
        foregroundTask?.cancel()
        AppLogger.shared.log("DL-FG", "用户停止前台下载，已下载 \(foregroundBytes) 字节")
    }

    func startBackground(url: URL) {
        backgroundBytes = 0
        backgroundTotal = 0
        let task = backgroundSession.downloadTask(with: url)
        backgroundTask = task
        DispatchQueue.main.async { self.backgroundRunning = true }
        AppLogger.shared.log("DL-BG", "开始后台会话下载 \(url.absoluteString)")
        task.resume()
    }

    func stopBackground() {
        backgroundTask?.cancel()
        AppLogger.shared.log("DL-BG", "用户停止后台下载，已下载 \(backgroundBytes) 字节")
    }

    private func isBackground(_ session: URLSession) -> Bool {
        session.configuration.identifier != nil
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let bg = isBackground(session)
        DispatchQueue.main.async {
            if bg {
                self.backgroundBytes = totalBytesWritten
                self.backgroundTotal = totalBytesExpectedToWrite
            } else {
                self.foregroundBytes = totalBytesWritten
                self.foregroundTotal = totalBytesExpectedToWrite
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let bg = isBackground(session)
        let tag = bg ? "DL-BG" : "DL-FG"
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? -1
        AppLogger.shared.log(tag, "下载完成，文件 \(size) 字节，临时路径 \(location.lastPathComponent)")
        // 移到 Documents 保留证据（同名覆盖）
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dest = docs.appendingPathComponent(bg ? "bg-download.bin" : "fg-download.bin")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            AppLogger.shared.log(tag, "已保存到 Documents/\(dest.lastPathComponent)")
        } catch {
            AppLogger.shared.log(tag, "保存失败：\(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let bg = isBackground(session)
        let tag = bg ? "DL-BG" : "DL-FG"
        if let error = error {
            AppLogger.shared.log(tag, "任务结束（错误）：\(error.localizedDescription)")
        } else {
            AppLogger.shared.log(tag, "任务结束（无错误）")
        }
        DispatchQueue.main.async {
            if bg { self.backgroundRunning = false } else { self.foregroundRunning = false }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        AppLogger.shared.log("BGSESSION", "urlSessionDidFinishEvents 到达")
        DispatchQueue.main.async {
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}

// MARK: - 静音保活 + 心跳

final class KeepAliveManager: ObservableObject {
    static let shared = KeepAliveManager()

    @Published var keepAliveOn = false
    @Published var keepAliveElapsed: TimeInterval = 0
    @Published var backgroundCumulative: TimeInterval = 0
    @Published var interruptionCount = 0
    @Published var appStateText = "未知"

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var tickCount = 0
    private var keepAliveStart: Date?
    private var backgroundEnterDate: Date?
    private var observers: [NSObjectProtocol] = []

    private init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.backgroundEnterDate = Date()
            AppLogger.shared.log("LIFE", "进入后台 keepAlive=\(self.keepAliveOn) 电量=\(self.batteryText())")
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if let enter = self.backgroundEnterDate {
                let stayed = Date().timeIntervalSince(enter)
                self.backgroundCumulative += stayed
                AppLogger.shared.log("LIFE", "回到前台，本次后台停留 \(Int(stayed)) 秒，累计后台 \(Int(self.backgroundCumulative)) 秒")
                self.backgroundEnterDate = nil
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if raw == AVAudioSession.InterruptionType.began.rawValue {
                self.interruptionCount += 1
                AppLogger.shared.log("AUDIO", "音频中断开始（第 \(self.interruptionCount) 次）")
            } else if raw == AVAudioSession.InterruptionType.ended.rawValue {
                AppLogger.shared.log("AUDIO", "音频中断结束，尝试恢复保活")
                if self.keepAliveOn { self.startAudio() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            AppLogger.shared.log("AUDIO", "音频路由变化 reason=\(raw)")
        })
    }

    func batteryText() -> String {
        let level = UIDevice.current.batteryLevel
        let state: String
        switch UIDevice.current.batteryState {
        case .charging: state = "充电中"
        case .full: state = "已充满"
        case .unplugged: state = "未充电"
        default: state = "未知"
        }
        if level < 0 { return "电量未知（\(state)）" }
        return String(format: "%.0f%%（%@）", level * 100, state)
    }

    private func makeSilentWav(seconds: Int = 2, sampleRate: Int = 8000) -> Data {
        // 16-bit 单声道静音 WAV，代码生成，零资源依赖
        let samples = seconds * sampleRate
        let dataBytes = samples * 2
        var data = Data()
        func appendString(_ s: String) { data.append(s.data(using: .ascii)!) }
        func appendUInt32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func appendUInt16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        appendString("RIFF")
        appendUInt32(UInt32(36 + dataBytes))
        appendString("WAVE")
        appendString("fmt ")
        appendUInt32(16)
        appendUInt16(1)                       // PCM
        appendUInt16(1)                       // 单声道
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * 2))  // byte rate
        appendUInt16(2)                       // block align
        appendUInt16(16)                      // bits
        appendString("data")
        appendUInt32(UInt32(dataBytes))
        data.append(Data(count: dataBytes))   // 全零样本 = 静音
        return data
    }

    private func startAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if player == nil {
                player = try AVAudioPlayer(data: makeSilentWav())
                player?.numberOfLoops = -1
                player?.volume = 0.01
                player?.prepareToPlay()
            }
            let ok = player?.play() ?? false
            AppLogger.shared.log("AUDIO", "静音循环启动 play=\(ok) isPlaying=\(player?.isPlaying ?? false)")
        } catch {
            AppLogger.shared.log("AUDIO", "静音循环启动失败：\(error.localizedDescription)")
        }
    }

    func setKeepAlive(_ on: Bool) {
        keepAliveOn = on
        if on {
            keepAliveStart = Date()
            keepAliveElapsed = 0
            startAudio()
            startTimer()
            AppLogger.shared.log("KEEPALIVE", "保活开启 电量=\(batteryText())")
        } else {
            player?.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            AppLogger.shared.log("KEEPALIVE", "保活关闭，持续 \(Int(keepAliveElapsed)) 秒，累计后台 \(Int(backgroundCumulative)) 秒，中断 \(interruptionCount) 次，电量=\(batteryText())")
            keepAliveStart = nil
        }
    }

    private func startTimer() {
        timer?.invalidate()
        tickCount = 0
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let start = self.keepAliveStart {
                self.keepAliveElapsed = Date().timeIntervalSince(start)
            }
            switch UIApplication.shared.applicationState {
            case .active: self.appStateText = "前台"
            case .background: self.appStateText = "后台"
            case .inactive: self.appStateText = "非活跃"
            @unknown default: self.appStateText = "未知"
            }
            self.tickCount += 1
            if self.tickCount % 10 == 0 {
                let dl = DebugDownloadManager.shared
                AppLogger.shared.log("HEARTBEAT",
                    "state=\(self.appStateText) keepAlive=\(self.keepAliveOn) 已保活=\(Int(self.keepAliveElapsed))s 累计后台=\(Int(self.backgroundCumulative))s 前台下载=\(dl.foregroundBytes)/\(dl.foregroundTotal) 后台下载=\(dl.backgroundBytes)/\(dl.backgroundTotal) 电量=\(self.batteryText())")
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

// MARK: - 界面

struct KeepAliveView: View {
    @ObservedObject private var keepAlive = KeepAliveManager.shared
    @ObservedObject private var downloads = DebugDownloadManager.shared
    // 默认公开测速文件（Cloudflare 100MB），可改成任意大文件直链
    @State private var urlText = "https://speed.cloudflare.com/__down?bytes=104857600"
    @State private var httpURLText = "http://example.com/"

    private func mb(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1048576.0)
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    var body: some View {
        MMFormPage {
            MMInfoSection(title: "静音音频保活测试") {
                Toggle("保活开关", isOn: Binding(
                    get: { keepAlive.keepAliveOn },
                    set: { keepAlive.setKeepAlive($0) }
                ))
                HStack { Text("保活时长"); Spacer(); Text(duration(keepAlive.keepAliveElapsed)) }
                HStack { Text("累计后台时长"); Spacer(); Text(duration(keepAlive.backgroundCumulative)) }
                HStack { Text("当前状态"); Spacer(); Text(keepAlive.appStateText) }
                HStack { Text("音频中断次数"); Spacer(); Text("\(keepAlive.interruptionCount)") }
                HStack { Text("电量"); Spacer(); Text(keepAlive.batteryText()) }
            }
            MMInfoSection(title: "下载测试（URL 可改）") {
                TextField("大文件 URL", text: $urlText)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.caption, design: .monospaced))
                HStack {
                    Button(downloads.foregroundRunning ? "停止前台下载" : "开始前台下载") {
                        if downloads.foregroundRunning {
                            downloads.stopForeground()
                        } else if let url = URL(string: urlText) {
                            downloads.startForeground(url: url)
                        } else {
                            AppLogger.shared.log("DL-FG", "URL 无效：\(urlText)")
                        }
                    }
                    Spacer()
                    Text("\(mb(downloads.foregroundBytes)) / \(downloads.foregroundTotal > 0 ? mb(downloads.foregroundTotal) : "?")")
                        .font(.caption)
                }
                HStack {
                    Button(downloads.backgroundRunning ? "停止后台会话下载" : "开始后台会话下载") {
                        if downloads.backgroundRunning {
                            downloads.stopBackground()
                        } else if let url = URL(string: urlText) {
                            downloads.startBackground(url: url)
                        } else {
                            AppLogger.shared.log("DL-BG", "URL 无效：\(urlText)")
                        }
                    }
                    Spacer()
                    Text("\(mb(downloads.backgroundBytes)) / \(downloads.backgroundTotal > 0 ? mb(downloads.backgroundTotal) : "?")")
                        .font(.caption)
                }
            }
            MMInfoSection(title: "ATS 明文 HTTP 测试") {
                TextField("http URL", text: $httpURLText)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.caption, design: .monospaced))
                Button("请求该 http 地址") { testHTTP() }
            }
            MMInfoSection(title: "使用说明") {
                Text("开保活 → 开始前台下载 → 切到后台/锁屏，等待 10 分钟以上再回来，看心跳日志是否连续、下载字节是否增长。后台会话下载单独测一轮：开始后切后台，回来查完成回调日志。")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
            }
        }
        .navigationTitle("后台保活测试")
        .mmNavigationBar()
        .mmHideTabBar()
    }

    private func testHTTP() {
        guard let url = URL(string: httpURLText) else {
            AppLogger.shared.log("ATS", "URL 无效：\(httpURLText)")
            return
        }
        AppLogger.shared.log("ATS", "请求 \(url.absoluteString)")
        URLSession.shared.dataTask(with: url) { data, response, error in
            if let error = error {
                AppLogger.shared.log("ATS", "失败：\(error.localizedDescription)")
            } else if let http = response as? HTTPURLResponse {
                AppLogger.shared.log("ATS", "成功 status=\(http.statusCode) bytes=\(data?.count ?? 0)（明文 HTTP 可用）")
            } else {
                AppLogger.shared.log("ATS", "完成但无 HTTP 响应 bytes=\(data?.count ?? 0)")
            }
        }.resume()
    }
}
