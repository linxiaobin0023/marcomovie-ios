import SwiftUI

/// 插件转换/更新回滚模拟器验收驱动（仅启动参数直达，正常使用不动作）。
/// `-MMScreenshot convert-accept`：从现有 CMS 源中探测转换 2 个真实站点，
/// 走预览→安装并存→插件首页/搜索/详情/播放→原引擎同片对照。
/// `-MMScreenshot update-accept`：合成包 v1/v2 走 pending 预览→暂不更新→
/// 手动检查语义（本地种子）→确认升级→数据保留→回滚→自动检查不立刻再推。
/// 报告只写站点类型与计数，不写真实地址/host/凭证；生成包与合成包只留本机。
struct PluginConvertAcceptanceView: View {
    @EnvironmentObject private var store: AppStore
    @State private var step = "probing"
    @State private var status = "探测现有标准接口…"
    @State private var siteLabel = ""
    @State private var preview: HGPluginPreview?
    @State private var warnings: [String] = []
    @State private var originalSource: SourceConfig?
    @State private var pluginSource: SourceConfig?
    @State private var item: MediaItem?
    @State private var keyword = ""
    @State private var player: (title: String, result: PlayResult, lines: [PlayLine])?
    @State private var summaryLines: [String] = []

    var body: some View {
        Group {
            switch step {
            case "preview":
                NavigationStack { previewPage }
            case "installed":
                NavigationStack { installedPage }
            case "plugin-home":
                HomeView()
            case "plugin-search":
                SearchView(initialKeyword: keyword, initialScope: 0)
            case "plugin-detail", "original-detail":
                if let item, let src = step == "plugin-detail" ? pluginSource : originalSource {
                    NavigationStack { DetailView(item: item, source: src) }
                } else { statusPage }
            case "plugin-player", "original-player":
                if let player {
                    PlayerView(title: player.title, result: player.result,
                               lines: player.lines, initialLineIndex: 0,
                               initialEpisodeTitle: player.lines.first?.episodes.first?.title ?? "")
                } else { statusPage }
            default:
                statusPage
            }
        }
        .task { await run() }
    }

    private var statusPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("接口转换验收").font(.title2.bold())
            Text(status).foregroundColor(.secondary)
            ForEach(summaryLines, id: \.self) { Text($0).font(.footnote) }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .mmPageBackground()
    }

    private var previewPage: some View {
        MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
            MMFormSection(title: "插件预览",
                          footer: "预览只做静态校验，未执行生成代码。插件在沙箱中运行，网络仅限声明的精确域名。") {
                row("站点类型", siteLabel)
                row("名称", preview?.name ?? "—")
                row("版本", preview?.version ?? "—")
                row("能力", preview?.capabilities.joined(separator: "、") ?? "—")
                row("分类", "\(preview?.channels.count ?? 0) 个")
                row("接口域名", "\(preview?.origins.count ?? 0) 个")
                row("媒体域名", "\(preview?.mediaOrigins.count ?? 0) 个")
                row("更新地址", preview?.updateAddressState.displayText ?? "—")
            }
            if !warnings.isEmpty {
                MMFormSection(title: "提示") {
                    ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                        Text(warning).font(.footnote).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .mmFormRow().padding(.vertical, 6)
                    }
                }
            }
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .navigationTitle("转换接口")
        .mmNavigationBar()
    }

    private var installedPage: some View {
        MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
            MMFormSection(title: "安装完成",
                          footer: "插件源已与原源并存，当前源未自动切换。") {
                row("原源", originalSource?.name ?? "—")
                row("插件源", pluginSource?.name ?? "—")
                row("站点类型", siteLabel)
            }
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .navigationTitle("转换接口")
        .mmNavigationBar()
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value).foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .mmFormRow().padding(.vertical, 4)
    }

    private func hold(_ name: String, _ seconds: Double,
                      _ fields: [String: String] = [:]) async {
        step = name
        var obj = fields
        obj["step"] = name
        AcceptanceMode.report("convert-step", obj)
        await AcceptanceMode.sleep(seconds)
    }

    private func run() async {
        let previousCurrentId = store.currentSourceId
        var candidates = store.sources.filter { $0.kind == .httpCms && $0.enabled }
        // 现有配置订阅（启动参数传入，内存解析不落库）：补足真实 CMS 候选。
        let args = ProcessInfo.processInfo.arguments
        var seenAPIs = Set(candidates.map(\.api))
        for (i, arg) in args.enumerated() where arg == "-MMConvertConfig" && i + 1 < args.count {
            guard let url = URL(string: args[i + 1]) else { continue }
            do {
                let data = try await HTTPClient.shared.getData(url: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    AcceptanceMode.report("convert-config-fail", ["stage": "utf8"])
                    continue
                }
                let parsed = try SubscriptionParser.parse(
                    text: text, baseURL: url, subscriptionId: UUID())
                AcceptanceMode.report("convert-config-ok",
                                      ["sites": "\(parsed.sites.count)",
                                       "cms": "\(parsed.sites.filter { $0.kind == .httpCms }.count)"])
                for site in parsed.sites where site.kind == .httpCms
                    && site.enginePending != true && !seenAPIs.contains(site.api) {
                    seenAPIs.insert(site.api)
                    candidates.append(site)
                }
            } catch {
                AcceptanceMode.report("convert-config-fail",
                                      ["stage": "fetch-or-parse",
                                       "error": String(describing: type(of: error))])
            }
        }
        AcceptanceMode.report("convert-start", ["candidates": "\(candidates.count)"])
        var successes: [(source: SourceConfig, conversion: MacCMSPluginConversion,
                         label: String, multiLine: Bool)] = []
        var failures = 0
        var attempts = 0
        for source in candidates {
            let probeOnly = AcceptanceMode.arg("-MMConvertProbeOnly") != nil
            let hasRootShape = successes.contains { $0.label.hasPrefix("根地址") }
            if attempts >= 30
                || (!probeOnly && successes.count >= 6 && hasRootShape) { break }
            attempts += 1
            do {
                let conversion = try await MacCMSPluginConverter.convert(
                    name: source.name, api: source.api, headers: source.headers,
                    timeoutSeconds: 8)
                let standard = source.api.contains("api.php")
                let multi = conversion.warnings.contains { $0.contains("多条线路") }
                let base = standard ? (multi ? "标准接口·多线路" : "标准接口")
                                    : "根地址/分类列表形态"
                let label = base + "·分类ac=" + conversion.categoryAction
                successes.append((source, conversion, label, multi))
                AcceptanceMode.report("convert-probe-ok",
                                      ["type": label,
                                       "channels": "\(conversion.preview.channels.count)",
                                       "mediaOrigins": "\(conversion.preview.mediaOrigins.count)"])
            } catch {
                failures += 1
                AcceptanceMode.report("convert-probe-fail",
                                      ["reason": error.localizedDescription])
            }
        }
        // 顺序：标准多线路优先，其次分类动作不同的形态，再其余成功候选；
        // 逐个跑全链路，播放验证不过就换下一站，直到 2 站成功。
        var ordered = successes
        ordered.sort { a, b in
            if a.multiLine != b.multiLine { return a.multiLine }
            return false
        }
        if let diffIdx = ordered.firstIndex(where: {
               $0.label.hasPrefix("根地址")
                   || $0.conversion.categoryAction != ordered.first?.conversion.categoryAction
           }), diffIdx > 1 {
            let diff = ordered.remove(at: diffIdx)
            ordered.insert(diff, at: 1)
        }
        AcceptanceMode.report("convert-picked",
                              ["candidates": "\(ordered.count)",
                               "failures": "\(failures)",
                               "types": ordered.prefix(3).map(\.label).joined(separator: "/")])
        if AcceptanceMode.arg("-MMConvertProbeOnly") != nil {
            status = "探测完成：成功 \(successes.count)，失败 \(failures)"
            summaryLines = successes.map(\.label)
            await hold("done", 4, ["succeeded": "\(successes.count)"])
            AcceptanceMode.report("convert-done", ["probeOnly": "1",
                                                  "succeeded": "\(successes.count)",
                                                  "failures": "\(failures)"])
            return
        }
        var succeeded = 0
        for entry in ordered {
            if succeeded >= 2 { break }
            let ok = await runSite(index: succeeded + 1, source: entry.source,
                                   conversion: entry.conversion, label: entry.label)
            if ok { succeeded += 1 }
        }
        if let previousCurrentId { store.setCurrentSource(id: previousCurrentId) }
        status = "转换验收完成：\(succeeded) 站全链路成功"
        summaryLines.append(status)
        await hold("done", 6, ["succeeded": "\(succeeded)"])
        AcceptanceMode.report("convert-done", ["succeeded": "\(succeeded)"])
    }

    /// 选可播集：优先 m3u8 且清单可拉取（#EXTM3U），避免截图只拍到播放失败。
    private func pickPlayable(engine: SourceEngine, config: SourceConfig,
                              detail: MediaDetail) async
        -> (episode: PlayEpisode, result: PlayResult)? {
        var episodes: [PlayEpisode] = []
        for line in detail.lines {
            episodes.append(contentsOf: line.episodes.prefix(3))
        }
        episodes.sort {
            $0.urlHint.lowercased().contains(".m3u8")
                && !$1.urlHint.lowercased().contains(".m3u8")
        }
        for episode in episodes.prefix(12) {
            guard let result = try? await engine.play(config: config, episode: episode),
                  result.url.lowercased().contains(".m3u8"),
                  let url = URL(string: result.url),
                  let data = try? await HTTPClient.shared.getData(
                      url: url, headers: result.headers ?? [:]),
                  String(decoding: data.prefix(64), as: UTF8.self).contains("#EXTM3U")
            else { continue }
            return (episode, result)
        }
        return nil
    }

    private func runSite(index: Int, source: SourceConfig,
                         conversion: MacCMSPluginConversion, label: String) async -> Bool {
        siteLabel = label
        var source = source
        if !store.sources.contains(where: { $0.id == source.id }) {
            if let existing = store.sources.first(where: {
                $0.kind == .httpCms && $0.api == source.api
            }) {
                source = existing
            } else {
                store.addSource(source)
            }
        }
        preview = conversion.preview
        warnings = conversion.warnings
        originalSource = source
        await hold("preview", 6, ["site": "\(index)", "type": label,
                                  "channels": "\(conversion.preview.channels.count)"])
        // 安装并存（与转换页同一路径：同插件 ID 覆盖保留 sourceId 与回滚点）。
        do {
            let config = try HGPluginStore.install(conversion.packageData)
            if let existing = store.sources.first(where: {
                $0.kind == .hgPlugin && $0.api == config.api
            }) {
                var updated = existing
                updated.name = config.name
                updated.enabled = true
                store.updateSource(updated)
                pluginSource = updated
            } else {
                store.addSource(config)
                pluginSource = config
            }
        } catch {
            summaryLines.append("站点\(index) 安装失败")
            AcceptanceMode.report("convert-install-fail", ["site": "\(index)"])
            return false
        }
        guard let plugin = pluginSource else { return false }
        await hold("installed", 5, ["site": "\(index)"])
        store.setCurrentSource(id: plugin.id)
        let engine = EngineRegistry.shared.engine(for: plugin)
        do {
            let home = try await engine.home(config: plugin)
            guard let first = home.items.first else {
                summaryLines.append("站点\(index) 插件首页无条目")
                return false
            }
            item = first
            keyword = String(first.title.prefix(4))
            var categoryCount = -1
            if let cat = home.categories.first {
                categoryCount = (try? await engine.category(
                    config: plugin, categoryId: cat.id, page: 1).count) ?? -1
            }
            let searchCount = (try? await engine.search(
                config: plugin, keyword: keyword, page: 1).count) ?? -1
            await hold("plugin-home", 9,
                       ["site": "\(index)", "homeItems": "\(home.items.count)",
                        "categories": "\(home.categories.count)",
                        "categoryItems": "\(categoryCount)",
                        "searchItems": "\(searchCount)"])
            await hold("plugin-search", 9, ["site": "\(index)"])
            let detail = try await engine.detail(config: plugin, itemId: first.id)
            let pluginEpisodes = detail.lines.reduce(0) { $0 + $1.episodes.count }
            await hold("plugin-detail", 11,
                       ["site": "\(index)", "lines": "\(detail.lines.count)",
                        "episodes": "\(pluginEpisodes)"])
            guard let picked = await pickPlayable(
                engine: engine, config: plugin, detail: detail) else {
                summaryLines.append("站点\(index) 插件无可验证 m3u8，换下一站")
                AcceptanceMode.report("convert-play-unverified", ["site": "\(index)"])
                return false
            }
            player = ("\(first.title) \(picked.episode.title)", picked.result, detail.lines)
            await hold("plugin-player", 11, ["site": "\(index)"])
            // 原引擎同片对照。
            let originalEngine = EngineRegistry.shared.engine(for: source)
            let originalDetail = try await originalEngine.detail(
                config: source, itemId: first.id)
            let originalEpisodes = originalDetail.lines.reduce(0) { $0 + $1.episodes.count }
            await hold("original-detail", 9,
                       ["site": "\(index)",
                        "lines": "\(originalDetail.lines.count)",
                        "episodes": "\(originalEpisodes)"])
            guard let originalPicked = await pickPlayable(
                engine: originalEngine, config: source, detail: originalDetail) else {
                summaryLines.append("站点\(index) 原引擎无可验证 m3u8，换下一站")
                return false
            }
            player = ("\(first.title) \(originalPicked.episode.title)",
                      originalPicked.result, originalDetail.lines)
            await hold("original-player", 11, ["site": "\(index)"])
            summaryLines.append(
                "站点\(index) \(label)：插件 \(detail.lines.count) 线/\(pluginEpisodes) 集，原引擎 \(originalDetail.lines.count) 线/\(originalEpisodes) 集")
            AcceptanceMode.report("convert-site-done",
                                  ["site": "\(index)", "type": label,
                                   "pluginLines": "\(detail.lines.count)",
                                   "pluginEpisodes": "\(pluginEpisodes)",
                                   "originalLines": "\(originalDetail.lines.count)",
                                   "originalEpisodes": "\(originalEpisodes)",
                                   "searchItems": "\(searchCount)"])
            return true
        } catch {
            summaryLines.append("站点\(index) 全链路失败：\(error.localizedDescription)")
            AcceptanceMode.report("convert-site-fail",
                                  ["site": "\(index)",
                                   "error": error.localizedDescription])
            step = "probing"
            await AcceptanceMode.sleep(5)
            return false
        }
    }
}

/// 合成包更新/回滚流程验收：真实插件中心 UI + 本地种子 pending。
/// 检查下载逻辑由单测覆盖（HTTPS-only/坏包/同版/降级），此处验 UI 流程与槽位语义。
struct PluginUpdateAcceptanceView: View {
    @EnvironmentObject private var store: AppStore
    @State private var step = "seeding"
    @State private var status = "准备合成插件…"
    @State private var source: SourceConfig?
    @State private var pendingDiff: HGPluginUpdateDiff?
    @State private var summaryLines: [String] = []
    private let pluginId = "com.example.acceptance"

    var body: some View {
        Group {
            if step == "update-preview", let pendingDiff {
                HGPluginUpdatePreviewView(diff: pendingDiff, isInstalling: false,
                                          onDecline: {}, onInstall: {})
            } else if step == "hub" || step == "hub-pending" || step == "hub-declined"
                || step == "hub-upgraded" || step == "hub-rolledback"
                || step == "hub-noupdate", let source {
                NavigationStack { HGPluginHubView(source: source).id(step) }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("插件更新验收").font(.title2.bold())
                    Text(status).foregroundColor(.secondary)
                    ForEach(summaryLines, id: \.self) { Text($0).font(.footnote) }
                    Spacer()
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .mmPageBackground()
            }
        }
        .task { await run() }
    }

    private func package(version: String, name: String,
                         capabilities: [String: Bool],
                         origins: [String], mediaOrigins: [String],
                         channels: [[String: String]],
                         updateURL: String?) -> Data {
        var manifest: [String: Any] = [
            "id": pluginId, "name": name, "version": version, "author": "test",
            "network": ["origins": origins, "mediaOrigins": mediaOrigins,
                        "releaseOrigins": ["https://updates.example.com"]],
            "capabilities": capabilities,
            "catalog": ["channels": channels],
        ]
        if let updateURL { manifest["update"] = ["url": updateURL] }
        return try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "manifest": manifest,
            "code": "module.exports={home:function(){return {items:[]};}};",
        ])
    }

    private var v1: Data {
        package(version: "1.0.0", name: "合成插件",
                capabilities: ["home": true, "search": true],
                origins: ["https://api.example.com"],
                mediaOrigins: ["https://img.example.com"],
                channels: [["id": "main", "label": "主频道"]],
                updateURL: "https://updates.example.com/plugin.json")
    }
    private var v2: Data {
        package(version: "2.0.0", name: "合成插件",
                capabilities: ["home": true, "detail": true],
                origins: ["https://api.example.com", "https://api2.example.com"],
                mediaOrigins: ["https://cdn.example.com"],
                channels: [["id": "main", "label": "主频道"],
                           ["id": "new", "label": "新频道"]],
                updateURL: "https://updates.example.com/plugin.json")
    }

    private func hold(_ name: String, _ seconds: Double,
                      _ fields: [String: String] = [:]) async {
        step = name
        var obj = fields
        obj["step"] = name
        obj["current"] = HGPluginStore.installedVersion(id: pluginId) ?? "-"
        obj["previous"] = HGPluginStore.previousVersion(id: pluginId) ?? "-"
        AcceptanceMode.report("update-step", obj)
        await AcceptanceMode.sleep(seconds)
    }

    private func run() async {
        do {
            let installed = try HGPluginStore.install(v1)
            if let existing = store.sources.first(where: {
                $0.kind == .hgPlugin && $0.api == pluginId
            }) {
                source = existing
            } else {
                store.addSource(installed)
                source = installed
            }
            guard let config = source else { return }
            // 数据保留标记：storage + 收藏（sourceId 绑定）。
            let marker = Data(#"{"acceptance":"keep-me"}"#.utf8)
            try marker.write(to: HGPluginStore.storageURL(id: pluginId),
                             options: [.atomic])
            let favItem = MediaItem(id: "accept-1", title: "验收收藏")
            if !store.isFavorite(item: favItem, sourceId: config.id) {
                _ = store.toggleFavorite(item: favItem, source: config)
            }
            await hold("hub", 7)
            // 本地种子 pending（模拟自动检查已下载并静态校验）。
            let diff = try HGPluginStore.savePendingCandidate(v2, expectedId: pluginId)
            pendingDiff = diff
            summaryLines.append("pending diff 新增能力 \(diff.addedCapabilities) 移除 \(diff.removedCapabilities)")
            await hold("hub-pending", 7,
                       ["candidate": diff.candidateVersion,
                        "addedCaps": diff.addedCapabilities.joined(separator: ","),
                        "removedCaps": diff.removedCapabilities.joined(separator: ","),
                        "addedOrigins": diff.addedOrigins.joined(separator: ",")])
            await hold("update-preview", 8, ["candidate": diff.candidateVersion])
            // 暂不更新 → ignored；再种子模拟手动检查重新显示。
            HGPluginUpdateManager.shared.declinePending(id: pluginId)
            let ignored = HGPluginUpdateManager.shared.state(id: pluginId).ignoredVersion ?? "-"
            await hold("hub-declined", 7, ["ignored": ignored])
            _ = try HGPluginStore.savePendingCandidate(v2, expectedId: pluginId)
            await hold("hub-pending", 6, ["manualRecheck": "seeded"])
            // 确认升级。
            let upgraded = try HGPluginUpdateManager.shared.installPending(config: config)
            source = upgraded
            let storageKept = (try? Data(contentsOf: HGPluginStore.storageURL(id: pluginId))) == marker
            let favoriteKept = store.isFavorite(item: favItem, sourceId: config.id)
            summaryLines.append("升级后 storage 保留=\(storageKept) 收藏保留=\(favoriteKept)")
            await hold("hub-upgraded", 8,
                       ["storageKept": "\(storageKept)",
                        "favoriteKept": "\(favoriteKept)"])
            // 回滚。
            let rolled = try HGPluginUpdateManager.shared.rollback(config: upgraded)
            source = rolled
            let ignoredAfter = HGPluginUpdateManager.shared.state(id: pluginId).ignoredVersion ?? "-"
            await hold("hub-rolledback", 8, ["ignored": ignoredAfter])
            // 无更新地址形态：覆盖装无 update 的同 ID 包（保留回滚点），中心应显示无自动更新。
            let noUpdate = package(version: "1.0.1", name: "合成插件",
                                   capabilities: ["home": true],
                                   origins: ["https://api.example.com"],
                                   mediaOrigins: [],
                                   channels: [["id": "main", "label": "主频道"]],
                                   updateURL: nil)
            _ = try HGPluginStore.install(noUpdate)
            await hold("hub-noupdate", 8)
            status = "更新回滚验收完成"
            step = "done"
            AcceptanceMode.report("update-done",
                                  ["storageKept": "\(storageKept)",
                                   "favoriteKept": "\(favoriteKept)",
                                   "ignoredAfterRollback": ignoredAfter])
            await AcceptanceMode.sleep(6)
        } catch {
            status = "更新验收失败：\(error.localizedDescription)"
            AcceptanceMode.report("update-fail",
                                  ["error": error.localizedDescription])
            await AcceptanceMode.sleep(6)
        }
    }
}
