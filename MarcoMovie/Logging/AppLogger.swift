import Foundation
import SwiftUI
import UIKit

/// 统一日志：写文件 + 界面显示 + 可导出。
/// 复用自验证套件 MarcoValidation/Logger.swift，日志文件改为 marcomovie.log。
/// 类型名 AppLogger / ShareSheet / LogView 为 Debug 模块依赖，勿改名。
final class AppLogger: ObservableObject {
    static let shared = AppLogger()

    @Published private(set) var lines: [String] = []

    let fileURL: URL
    private let writeQueue = DispatchQueue(label: "app.marcomovie.logger.write")
    private var handle: FileHandle?

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = docs.appendingPathComponent("marcomovie.log")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    func log(_ tag: String, _ message: String) {
        let ts = AppLogger.formatter.string(from: Date())
        let line = "[\(ts)] [\(tag)] \(message)"
        writeQueue.async { [weak self] in
            guard let self = self else { return }
            if let data = (line + "\n").data(using: .utf8) {
                try? self.handle?.write(contentsOf: data)
                try? self.handle?.synchronize()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.lines.append(line)
            if self.lines.count > 3000 {
                self.lines.removeFirst(self.lines.count - 3000)
            }
        }
    }

    func clear() {
        writeQueue.async { [weak self] in
            guard let self = self else { return }
            try? self.handle?.truncate(atOffset: 0)
            try? self.handle?.seek(toOffset: 0)
        }
        DispatchQueue.main.async { [weak self] in
            self?.lines.removeAll()
        }
        log("LOG", "日志已清空")
    }

    func allText() -> String {
        if let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty {
            return text
        }
        return lines.joined(separator: "\n")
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
    @State private var showShare = false

    var body: some View {
        VStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(logger.lines.enumerated()), id: \.offset) { pair in
                            Text(pair.element)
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
                Button("复制全部") {
                    UIPasteboard.general.string = logger.allText()
                    logger.log("LOG", "日志已复制到剪贴板（\(logger.allText().count) 字符）")
                }
                Button("分享导出") { showShare = true }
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
        .mmPageBackground()
        .sheet(isPresented: $showShare) {
            ShareSheet(items: [logger.fileURL])
        }
    }
}
