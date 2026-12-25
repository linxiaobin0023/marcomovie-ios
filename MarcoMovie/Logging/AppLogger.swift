import Darwin
import Foundation
import SwiftUI
import UIKit

/// 统一日志：零主线程阻塞 + 环形内存缓冲 + 后台批量刷盘 + 5MB 自动轮转。
/// 类型名 AppLogger / ShareSheet / LogView 为 Debug 模块依赖，保持接口完全兼容。
final class AppLogger: ObservableObject {
    static let shared = AppLogger()

    /// 仅在 LogView 打开时按 250ms 节流推送增量，平时热路径零主线程派发。
    @Published private(set) var lines: [String] = []

    let fileURL: URL
    private let rotatedURL: URL
    private let writeQueue = DispatchQueue(label: "app.marcomovie.logger.write", qos: .utility)
    private let ringLock = NSLock()

    // O(1) 环形缓冲（容量 3000 行），避免 Array.removeFirst O(N) 搬移。
    private let capacity = 3000
    private var ring: [String] = []
    private var ringHead = 0
    private var ringCount = 0

    // 后台批量写盘缓冲（告别每行 fsync）；Release 版压到 2MB×2 控制真机空间占用。
    private var handle: FileHandle?
    private var currentFileSize: UInt64 = 0
    #if DEBUG
    private let maxFileBytes: UInt64 = 5 * 1024 * 1024 // Debug 5 MB 轮转
    #else
    private let maxFileBytes: UInt64 = 2 * 1024 * 1024 // Release 2 MB 轮转（总上限 4 MB）
    #endif
    private var pendingData = Data()
    private let flushBytesThreshold = 8 * 1024
    private var flushTimerScheduled = false

    // LogView 实时订阅计数（仅查看日志页时推送到 @Published lines）。
    private var liveViewerCount = 0
    private var uiRefreshScheduled = false

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = docs.appendingPathComponent("marcomovie.log")
        rotatedURL = docs.appendingPathComponent("marcomovie.log.1")
        ring.reserveCapacity(capacity)
        pendingData.reserveCapacity(flushBytesThreshold * 2)

        // 延迟文件打开到后台队列，不阻塞冷启动主线程。
        writeQueue.async { [weak self] in
            self?.openFileIfNeeded()
        }

        // 退后台 / 即将终止时立即刷盘，保证不丢日志。
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushAsync()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushSync()
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushSync()
        }
    }

    /// 纯 ASCII 缓冲极速格式化时间戳（完全线程安全、零 DateFormatter/堆分配开销）。
    private static func formatTimestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var t = tv.tv_sec
        var tmVal = tm()
        localtime_r(&t, &tmVal)
        let year = Int(tmVal.tm_year) + 1900
        let mon = Int(tmVal.tm_mon) + 1
        let day = Int(tmVal.tm_mday)
        let hour = Int(tmVal.tm_hour)
        let min = Int(tmVal.tm_min)
        let sec = Int(tmVal.tm_sec)
        let ms = Int(tv.tv_usec / 1000)

        @inline(__always) func d(_ v: Int) -> UInt8 { UInt8(48 + (v % 10)) }
        let bytes: [UInt8] = [
            d(year / 1000), d(year / 100), d(year / 10), d(year),
            45, // '-'
            d(mon / 10), d(mon),
            45, // '-'
            d(day / 10), d(day),
            32, // ' '
            d(hour / 10), d(hour),
            58, // ':'
            d(min / 10), d(min),
            58, // ':'
            d(sec / 10), d(sec),
            46, // '.'
            d(ms / 100), d(ms / 10), d(ms),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    func log(_ tag: String, _ message: String) {
        let ts = Self.formatTimestamp()
        // 写入前脱敏（A13）：完整 URL host 化、短参数名等凭据遮蔽，
        // 环形缓冲与落盘文件都不存原文；换行压平防伪造日志行，单行封顶。
        var safe = SensitiveDataRedactor.redactLogText(message)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if safe.count > 4000 { safe = String(safe.prefix(4000)) + "…[截断]" }
        let line = "[\(ts)] [\(tag)] \(safe)"

        var shouldScheduleUI = false
        ringLock.lock()
        if ring.count < capacity {
            ring.append(line)
            ringCount = ring.count
        } else {
            ring[ringHead] = line
            ringHead = (ringHead + 1) % capacity
            ringCount = capacity
        }
        if liveViewerCount > 0 && !uiRefreshScheduled {
            uiRefreshScheduled = true
            shouldScheduleUI = true
        }
        ringLock.unlock()

        writeQueue.async { [weak self] in
            guard let self else { return }
            if let data = (line + "\n").data(using: .utf8) {
                self.pendingData.append(data)
                if self.pendingData.count >= self.flushBytesThreshold {
                    self.flushOnWriteQueue()
                } else if !self.flushTimerScheduled {
                    self.flushTimerScheduled = true
                    self.writeQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        self?.flushTimerScheduled = false
                        self?.flushOnWriteQueue()
                    }
                }
            }
        }

        if shouldScheduleUI {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let snap = self.snapshotRingAndResetFlag()
                self.lines = snap
            }
        }
    }

    func beginLiveUpdates() {
        ringLock.lock()
        liveViewerCount += 1
        let snap = currentRingLocked()
        ringLock.unlock()
        if Thread.isMainThread {
            lines = snap
        } else {
            DispatchQueue.main.async { self.lines = snap }
        }
    }

    func endLiveUpdates() {
        ringLock.lock()
        liveViewerCount = max(0, liveViewerCount - 1)
        ringLock.unlock()
    }

    func flushAsync() {
        writeQueue.async { [weak self] in
            self?.flushOnWriteQueue()
        }
    }

    func flushSync() {
        writeQueue.sync {
            self.flushOnWriteQueue()
        }
    }

    func clear() {
        ringLock.lock()
        ring.removeAll(keepingCapacity: true)
        ringHead = 0
        ringCount = 0
        ringLock.unlock()

        writeQueue.async { [weak self] in
            guard let self else { return }
            self.pendingData.removeAll(keepingCapacity: true)
            self.openFileIfNeeded()
            try? self.handle?.truncate(atOffset: 0)
            try? self.handle?.seek(toOffset: 0)
            self.currentFileSize = 0
        }
        DispatchQueue.main.async { [weak self] in
            self?.lines.removeAll()
        }
        log("LOG", "日志已清空")
    }

    /// 全量日志文本一律脱敏返回：新写入已脱敏，旧版本遗留的原始
    /// 日志文件读出时再过一遍，不给任何调用方原文。
    func allText() -> String {
        flushSync()
        if let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty {
            return SensitiveDataRedactor.redactLogText(text)
        }
        ringLock.lock()
        let snap = currentRingLocked()
        ringLock.unlock()
        return SensitiveDataRedactor.redactLogText(snap.joined(separator: "\n"))
    }

    /// 导出/复制专用脱敏文本（与 allText 同口径，保留旧入口）。
    func redactedAllText() -> String {
        allText()
    }

    /// 写脱敏日志到临时文件供分享，绝不直接分享原始日志文件。
    func exportRedactedFile() throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BingTV-log-\(stamp).txt")
        try redactedAllText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - Internal

    private func currentRingLocked() -> [String] {
        guard ringCount > 0 else { return [] }
        if ring.count < capacity || ringHead == 0 {
            return ring
        }
        var result: [String] = []
        result.reserveCapacity(ringCount)
        result.append(contentsOf: ring[ringHead..<capacity])
        result.append(contentsOf: ring[0..<ringHead])
        return result
    }

    private func snapshotRingAndResetFlag() -> [String] {
        ringLock.lock()
        defer { ringLock.unlock() }
        uiRefreshScheduled = false
        return currentRingLocked()
    }

    private func openFileIfNeeded() {
        guard handle == nil else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? UInt64 {
            currentFileSize = size
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    private func flushOnWriteQueue() {
        guard !pendingData.isEmpty else { return }
        openFileIfNeeded()
        if currentFileSize + UInt64(pendingData.count) > maxFileBytes {
            rotateLogFile()
        }
        let batch = pendingData
        pendingData.removeAll(keepingCapacity: true)
        do {
            try handle?.write(contentsOf: batch)
            currentFileSize += UInt64(batch.count)
        } catch {
            // 文件句柄异常时重建一次
            try? handle?.close()
            handle = nil
            openFileIfNeeded()
            try? handle?.write(contentsOf: batch)
            currentFileSize += UInt64(batch.count)
        }
    }

    private func rotateLogFile() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: rotatedURL)
        try? fm.moveItem(at: fileURL, to: rotatedURL)
        fm.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
        currentFileSize = 0
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 日志查看页。不自带 NavigationView/NavigationStack，由调用方放入导航栈或 sheet。
struct LogView: View {
    @ObservedObject private var logger = AppLogger.shared
    @State private var exportURL: URL? = nil

    var body: some View {
        VStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(logger.lines.enumerated()), id: \.offset) { pair in
                            // 日志页展示也脱敏（截图分享不泄漏完整地址/参数）。
                            Text(SensitiveDataRedactor.redactLogText(pair.element))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(MMDesign.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(pair.offset)
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                }
                .onChange(of: logger.lines.count) { _ in
                    if let last = logger.lines.indices.last {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
            HStack(spacing: 12) {
                Button("复制全部（脱敏）") {
                    Task.detached(priority: .userInitiated) {
                        let text = AppLogger.shared.redactedAllText()
                        await MainActor.run {
                            UIPasteboard.general.string = text
                            AppLogger.shared.log("LOG", "脱敏日志已复制到剪贴板（\(text.count) 字符）")
                        }
                    }
                }
                Button("分享导出（脱敏）") {
                    // 只分享脱敏副本，原始日志文件不出本机。
                    exportURL = try? logger.exportRedactedFile()
                }
                Spacer()
                Button("清空", role: .destructive) { logger.clear() }
            }
            .font(.system(size: 15, weight: .medium))
            .frame(minHeight: 44)
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.bottom, 12)
        }
        .navigationTitle("日志")
        .mmNavigationBar()
        .mmHideTabBar()
        .mmPageBackground()
        .onAppear { logger.beginLiveUpdates() }
        .onDisappear { logger.endLiveUpdates() }
        .sheet(item: $exportURL) { url in
            ShareSheet(items: [url])
        }
    }
}
