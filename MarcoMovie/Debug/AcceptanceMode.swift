import Foundation
import UIKit

/// 模拟器复验收驱动（与 ScreenshotMode 同模式）：启动参数
/// `-MMAcceptance <scenario>` 时，各页按脚本走真实用户路径
/// （点播→全屏→切引擎→返回续播→连点切集 / 搜索→切源→上拉），
/// 状态快照逐行追加写 Documents/acceptance.jsonl 并打 ACCEPT 日志，
/// 外部脚本轮询该文件在关键节点截图。无此参数时完全不动作。
enum AcceptanceMode {
    static var scenario: String? { arg("-MMAcceptance") }

    static func arg(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func report(_ event: String, _ fields: [String: String] = [:]) {
        var obj = fields
        obj["event"] = event
        obj["ts"] = String(format: "%.3f", Date().timeIntervalSince1970)
        let line = (try? JSONSerialization.data(withJSONObject: obj))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"event\":\"\(event)\"}"
        AppLogger.shared.log("ACCEPT", line)
        guard let docs = FileManager.default.urls(for: .documentDirectory,
                                                  in: .userDomainMask).first else { return }
        let url = docs.appendingPathComponent("acceptance.jsonl")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    static var orientationName: String {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        switch scene?.interfaceOrientation {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        default: return "unknown"
        }
    }

    /// 主线程轮询等待条件成立（验收脚本用），超时返回 false。
    @MainActor
    static func waitUntil(timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    @MainActor
    static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
