import SwiftUI

/// 截图验证模式（CI/本地模拟器用）：启动参数 `-MMScreenshot detail|player`
/// 时，用当前源真实数据直达详情页/播放页，便于无 GUI 点击自动化截图。
/// 无此参数时完全不动作，正常使用行为不变。
enum ScreenshotMode {
    static var requested: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-MMScreenshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

struct ScreenshotModeView: View {
    let mode: String
    @EnvironmentObject private var store: AppStore
    @State private var item: MediaItem?
    @State private var source: SourceConfig?
    @State private var player: (title: String, result: PlayResult, lines: [PlayLine])?
    @State private var error: String?

    var body: some View {
        Group {
            if mode.hasPrefix("player-ui") {
                // 无源 mock：黑底 + 控制层，专验播放器 UI 对齐/方向。
                PlayerView(title: "示例影片 第1集",
                           result: PlayResult(url: "https://example.invalid/mock.mp4", format: "mp4"),
                           lines: [PlayLine(id: "l1", name: "线路一",
                                            episodes: [PlayEpisode(id: "e1", title: "第1集", urlHint: "x"),
                                                       PlayEpisode(id: "e2", title: "第2集", urlHint: "y")])],
                           initialLineIndex: 0, initialEpisodeTitle: "第1集")
                    .onAppear {
                        if mode == "player-ui-landscape" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                OrientationManager.toggleFullscreen()
                            }
                        }
                    }
            } else if mode == "player", let player {
                PlayerView(title: player.title, result: player.result,
                           lines: player.lines, initialLineIndex: 0,
                           initialEpisodeTitle: player.lines.first?.episodes.first?.title ?? "")
            } else if let item, let source {
                NavigationStack { DetailView(item: item, source: source) }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(error ?? "加载真实数据…").font(.footnote)
                }
            }
        }
        .task { if !mode.hasPrefix("player-ui") { await load() } }
    }

    private func load() async {
        guard let src = store.currentSource else { error = "无当前源"; return }
        source = src
        do {
            let engine = EngineRegistry.shared.engine(for: src)
            let home = try await engine.home(config: src)
            guard let first = home.items.first else { error = "home 无条目"; return }
            item = first
            if mode == "player" {
                let detail = try await engine.detail(config: src, itemId: first.id)
                guard let line = detail.lines.first, let ep = line.episodes.first else {
                    error = "detail 无剧集"; return
                }
                let result = try await engine.play(config: src, episode: ep)
                player = ("\(first.title) \(ep.title)", result, detail.lines)
            }
        } catch {
            self.error = "加载失败：\(error.localizedDescription)"
        }
    }
}
