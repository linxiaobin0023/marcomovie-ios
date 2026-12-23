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
    /// 直达扫码页不在 sheet 里，成功后靠此状态切回首页退出二维码页。
    @State private var qrLoginExited = false

    var body: some View {
        Group {
            if qrLoginExited {
                HomeView()
            } else if mode == "settings" {
                NavigationStack { SettingsView() }
            } else if mode == "profile" {
                ProfileView()
            } else if mode == "source" {
                NavigationStack { SourceListView() }
            } else if mode == "quark-probe" {
                QuarkProbeView()
            } else if mode == "cloud" {
                NavigationStack { CloudHomeView() }
            } else if mode == "cloud-add" {
                CloudAddAccountView()
            } else if mode == "cloud-add-uc" {
                CloudAddAccountView(initialKind: .uc)
            } else if mode == "cloud-qr-uc" {
                CloudQRLoginView(kind: .uc, onSuccess: { secrets in
                    await store.saveCloudSecretsAndSync(kind: .uc, secrets: secrets)
                }, onExit: { qrLoginExited = true })
            } else if mode == "cloud-qr-quark" {
                CloudQRLoginView(kind: .quark, onSuccess: { secrets in
                    await store.saveCloudSecretsAndSync(kind: .quark, secrets: secrets)
                }, onExit: { qrLoginExited = true })
            } else if mode == "cloud-qr-baidu" {
                CloudQRLoginView(kind: .baidu, onSuccess: { secrets in
                    await store.saveCloudSecretsAndSync(kind: .baidu, secrets: secrets)
                }, onExit: { qrLoginExited = true })
            } else if mode == "cloud-qr-aliyun" {
                CloudQRLoginView(kind: .aliyun, onSuccess: { secrets in
                    await store.saveCloudSecretsAndSync(kind: .aliyun, secrets: secrets)
                }, onExit: { qrLoginExited = true })
            } else if mode == "cloud-qr-pan115" {
                CloudQRLoginView(kind: .pan115, onSuccess: { secrets in
                    await store.saveCloudSecretsAndSync(kind: .pan115, secrets: secrets)
                }, onExit: { qrLoginExited = true })
            } else if mode == "cloud-qr-expired" {
                CloudQRLoginView(kind: .quark, onSuccess: { _ in },
                                 onExit: { qrLoginExited = true },
                                 initialExpiredForScreenshot: true)
            } else if mode == "ai" {
                AIRecommendView()
            } else if mode == "downloads" {
                // 下载已迁入「我的」为二级 push 页，直达截图需自带导航栈。
                NavigationStack { DownloadsView() }
            } else if mode == "short-drama" {
                ShortDramaView()
            } else if mode == "favorites" {
                FavoritesView()
            } else if mode == "history" {
                FavoritesView(initialSegment: 1)
            } else if mode == "search" {
                SearchView()
            } else if mode == "home" {
                HomeView()
            } else if mode == "onboarding" {
                OnboardingView {}
            } else if mode == "debug" {
                NavigationStack { DebugHomeView() }
            } else if mode == "import" {
                SubscriptionImportView()
            } else if mode == "convert-accept" {
                PluginConvertAcceptanceView()
            } else if mode == "update-accept" {
                PluginUpdateAcceptanceView()
            } else if mode == "hg-import" {
                PluginImportView()
            } else if mode.hasPrefix("hg-"), let src = store.currentSource,
                      src.kind == .hgPlugin {
                NavigationStack {
                    switch mode {
                    case "hg-account": HGAccountFormView(source: src)
                    case "hg-topics": HGTopicsView(source: src)
                    case "hg-authors": HGAuthorsView(source: src)
                    case "hg-comments": HGCommentsView(
                        source: src,
                        videoId: AcceptanceMode.arg("-MMHGVideoId").flatMap(Int.init) ?? 0,
                        title: "作品")
                    default: HGPluginHubView(source: src)
                    }
                }
            } else if mode == "source-switcher" {
                SourceSwitcherSheet()
            } else if mode == "douban" {
                // 豆瓣徽章验真：已知高分片 + 未开分片（后者应不显示徽章）。
                VStack(alignment: .leading, spacing: 20) {
                    DoubanRatingBadge(title: "肖申克的救赎", year: "1994")
                    MediaCard(item: MediaItem(id: "mock1", title: "肖申克的救赎",
                                              remarks: "HD", year: "1994", area: "美国"))
                        .frame(width: 150)
                    DoubanRatingBadge(title: "云初令", year: "2026")
                    Spacer()
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .mmPageBackground()
            } else
            if mode.hasPrefix("player-ui") || mode == "player-drawer" {
                // 无源 mock：黑底 + 控制层，专验播放器 UI 对齐/方向。
                PlayerView(title: "示例影片 第1集",
                           result: PlayResult(url: "https://example.invalid/mock.mp4", format: "mp4"),
                           lines: ["官方·4K-官方V", "官方·1080p", "备用线路"].enumerated().map { li, name in
                               PlayLine(id: "l\(li)", name: name,
                                        episodes: (1...24).map {
                                            PlayEpisode(id: "l\(li)e\($0)", title: "第\($0)集", urlHint: "x")
                                        })
                           },
                           initialLineIndex: 0, initialEpisodeTitle: "第1集")
                    .onAppear {
                        if mode == "player-ui-portrait" {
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
                    if error == nil { ProgressView() }
                    Text(error ?? "加载真实数据…")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                .mmPageBackground()
            }
        }
        .task { if mode == "detail" || mode == "player" { await load() } }
    }

    private func load() async {
        // -MMDetailHistory <片名子串>：从观看历史直达详情（源站
        // 搜索空返回时复现指定对象；走与历史列表相同的 item+源）。
        if let keyword = AcceptanceMode.arg("-MMDetailHistory") {
            guard let record = store.history.first(where: {
                $0.item.title.contains(keyword)
            }), let src = store.sources.first(where: { $0.id == record.sourceId })
            else { error = "历史无此片"; return }
            source = src
            item = record.item
            AcceptanceMode.report("detailFromHistory",
                                  ["item": record.item.title, "source": src.name])
            return
        }
        guard let src = store.currentSource else { error = "无当前源"; return }
        source = src
        do {
            let engine = EngineRegistry.shared.engine(for: src)
            let home = try await engine.home(config: src)
            // 验收选片：-MMDetailCategory <分类名子串> 取该分类首条
            // （如短剧验竖版）；-MMDetailIndex <n> 取首页第 n 条。
            var picked: MediaItem? = nil
            if let keyword = AcceptanceMode.arg("-MMDetailSearch") {
                // 按片名搜索直达详情（复现指定对象用）。源站搜索
                // 偶发空返回（home 分类同时为空），重试几次再判无结果。
                for attempt in 1...4 {
                    let results = try await engine.search(config: src, keyword: keyword, page: 1)
                    picked = results.first(where: { $0.title.contains(keyword) }) ?? results.first
                    if picked != nil { break }
                    AcceptanceMode.report("detailSearchRetry",
                                          ["attempt": "\(attempt)", "keyword": keyword])
                    if attempt < 4 {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                    }
                }
                if picked == nil { error = "搜索无结果"; return }
            } else if let catName = AcceptanceMode.arg("-MMDetailCategory"),
               let cat = home.categories.first(where: { $0.name.contains(catName) }) {
                let catItems = try await engine.category(config: src, categoryId: cat.id, page: 1)
                let idx = AcceptanceMode.arg("-MMDetailIndex").flatMap(Int.init) ?? 0
                picked = catItems.indices.contains(idx) ? catItems[idx] : catItems.first
                if picked == nil { error = "分类 \(cat.name) 无条目"; return }
            } else if let idxText = AcceptanceMode.arg("-MMDetailIndex"),
                      let idx = Int(idxText), home.items.indices.contains(idx) {
                picked = home.items[idx]
            }
            guard let first = picked ?? home.items.first else { error = "home 无条目"; return }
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

/// 只读探针：用已存夸克账号列根目录，验证账号态是否失效。
/// 只报条数/错误，不输出文件名与凭据。
struct QuarkProbeView: View {
    @EnvironmentObject private var store: AppStore
    @State private var text = "探测中…"

    var body: some View {
        VStack(spacing: 12) {
            Text("夸克账号探针").font(.headline)
            Text(text).font(.footnote).multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mmPageBackground()
        .task { await probe() }
    }

    private func probe() async {
        guard let account = store.cloudAccounts.first(where: { $0.kind == .quark }) else {
            text = "无夸克账号"
            AppLogger.shared.log("ACCEPT", "quark-probe no-account")
            return
        }
        do {
            let items = try await QuarkPan.browse(account: account, parentId: nil)
            text = "账号正常：根目录 \(items.count) 项"
            AppLogger.shared.log("ACCEPT", "quark-probe ok count=\(items.count)")
        } catch {
            text = "账号异常：\(error.localizedDescription)"
            AppLogger.shared.log("ACCEPT", "quark-probe fail \(error.localizedDescription)")
        }
    }
}
