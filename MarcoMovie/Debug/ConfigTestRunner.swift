import Foundation

/// CI 配置兼容自测模式。
///
/// 启动参数带 `-MMConfigTest <订阅URL>` 时（CI 用 simctl launch 传参），
/// App 启动后自动：导入订阅 → 对可运行站点逐个试跑 home
/// （单站超时 20 秒、CSP 首站含 jar 转换放宽到 360 秒，最多 30 个，
/// 按引擎轮转试跑保证每种引擎都有名额；pending 引擎标记跳过）→
/// 结果增量写 Documents/config-test.json，并以 CONFIGTEST 前缀打日志。
/// 无此参数时完全不动作，正常使用行为不变。
enum ConfigTestRunner {

    private struct SiteResult: Codable {
        var key: String
        var name: String
        var engine: String
        var status: String          // ok / error / skipped
        var api: String?
        var message: String?
        var elapsedMs: Int?
        var itemCount: Int?
        var categoryCount: Int?
        var itemSource: String?
        var detailLines: Int?
        var detailEpisodes: Int?
        var playURL: String?
        var probeMessage: String?
    }

    private struct Report: Codable {
        var url: String
        var startedAt: String
        var done: Bool
        var importError: String?
        var totalSites: Int
        var tested: Int
        var ok: Int
        var failed: Int
        var skipped: Int
        var results: [SiteResult]
        var currentSite: String? = nil
    }

    private static let maxTestedSites = 30
    private static let perSiteTimeoutSeconds: UInt64 = 20
    /// CSP 首站含 jar 下载 + dex 转换（Zero 解释实测约 161 秒），
    /// 同 jar 后续站命中转换缓存；超时按引擎放宽。
    private static let cspTimeoutSeconds: UInt64 = 360
    private static let cspProbeTimeoutSeconds: UInt64 = 60

    /// App 启动时调用：解析启动参数，命中自测模式则后台开跑。
    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-MMConfigTest"),
              index + 1 < args.count else { return }
        let url = args[index + 1]
        // -MMConfigTestSite <子串>：只试跑名称/api 含子串的站（单站复现崩溃用）
        var siteFilter: String?
        if let fi = args.firstIndex(of: "-MMConfigTestSite"), fi + 1 < args.count {
            siteFilter = args[fi + 1]
        }
        AppLogger.shared.log("CONFIGTEST", "自测模式启动 host=\(URL(string: url)?.host ?? "local") site=\(siteFilter ?? "-")")
        Task.detached(priority: .userInitiated) {
            await run(urlString: url, siteFilter: siteFilter)
        }
    }

    private static var reportURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("config-test.json")
    }

    private static func run(urlString: String, siteFilter: String? = nil) async {
        // 断点续跑：上轮进程崩溃（JVM SIGABRT）报告未 done 且 url 相同，
        // 保留已测结果续测剩余站（崩溃站已被 CspCrashGuard 黑名单隔离）。
        var report: Report
        var resumedKeys = Set<String>()
        if let data = try? Data(contentsOf: reportURL),
           let old = try? JSONDecoder().decode(Report.self, from: data),
           old.url == urlString, !old.done, !old.results.isEmpty {
            report = old
            resumedKeys = Set(old.results.map(\.key))
            AppLogger.shared.log("CONFIGTEST",
                "断点续跑 已测=\(old.tested) ok=\(old.ok) failed=\(old.failed) current=\(old.currentSite ?? "-")")
        } else {
            try? FileManager.default.removeItem(at: reportURL)
            report = Report(url: urlString,
                            startedAt: ISO8601DateFormatter().string(from: Date()),
                            done: false, importError: nil,
                            totalSites: 0, tested: 0, ok: 0, failed: 0, skipped: 0,
                            results: [])
        }
        write(report)

        let subId = UUID()
        let parsed: ParsedSubscription
        do {
            parsed = try await SubscriptionImporter.fetch(urlString: urlString,
                                                          subscriptionId: subId)
        } catch {
            report.importError = error.localizedDescription
            report.done = true
            write(report)
            AppLogger.shared.log("CONFIGTEST", "导入失败 host=\(URL(string: urlString)?.host ?? "local") 错误=\(error.localizedDescription)")
            return
        }
        PlayParseResolver.setEphemeralParses(parsed.parses, for: subId)
        defer { PlayParseResolver.clearEphemeralParses(for: subId) }

        report.totalSites = parsed.sites.count
        AppLogger.shared.log("CONFIGTEST",
            "导入成功 sites=\(parsed.sites.count) lives=\(parsed.livesCount) parses=\(parsed.parsesCount)")

        // 试跑顺序：按引擎轮转（CSP → drpy → Python → JS → CMS → WebView），
        // 30 个名额均摊到各引擎，避免单一引擎占满（如牛虎 CSP 155 站、
        // CMS 大批），同 kind 内保持订阅原序。
        let kindOrder: [SourceKind] = [.cspJar, .nodeDrpy, .python,
                                       .quickJS, .httpCms, .webView]
        var buckets: [SourceKind: [SourceConfig]] = [:]
        for site in parsed.sites { buckets[site.kind, default: []].append(site) }
        var orderedSites: [SourceConfig] = []
        var round = 0
        while orderedSites.count < parsed.sites.count {
            var progressed = false
            for kind in kindOrder {
                if let bucket = buckets[kind], round < bucket.count {
                    orderedSites.append(bucket[round])
                    progressed = true
                }
            }
            if !progressed { break }
            round += 1
        }
        var testedCount = report.tested
        for site in orderedSites {
            if let siteFilter,
               !site.name.contains(siteFilter), !site.api.contains(siteFilter) {
                continue
            }
            if resumedKeys.contains(site.siteKey ?? site.name) { continue }
            // Python 仅在真引擎编入时试跑；CI 降级（无 XCFramework）时
            // 占位引擎必抛 notImplemented，计 failed 会误导，标 skipped。
            #if MM_PYTHON_ENGINE
            let pythonRunnable = true
            #else
            let pythonRunnable = false
            #endif
            // CSP 仅在真 JVM 编入时试跑；降级构建标 skipped 不计 failed。
            #if MM_CSP_JVM
            let cspRunnable = true
            #else
            let cspRunnable = false
            #endif
            let runnable = site.enginePending != true
                && (site.kind == .quickJS || site.kind == .httpCms
                    || site.kind == .nodeDrpy
                    || (site.kind == .python && pythonRunnable)
                    || (site.kind == .cspJar && cspRunnable))
            guard runnable else {
                report.skipped += 1
                report.results.append(SiteResult(
                    key: site.siteKey ?? site.name, name: site.name,
                    engine: site.kind.rawValue, status: "skipped",
                    api: site.api,
                    message: "引擎待接入 type=\(site.siteType.map(String.init) ?? "-")",
                    elapsedMs: nil, itemCount: nil, categoryCount: nil))
                continue
            }
            guard testedCount < maxTestedSites else {
                report.skipped += 1
                report.results.append(SiteResult(
                    key: site.siteKey ?? site.name, name: site.name,
                    engine: site.kind.rawValue, status: "skipped",
                    api: site.api,
                    message: "超过试跑上限 \(maxTestedSites)", elapsedMs: nil,
                    itemCount: nil, categoryCount: nil))
                continue
            }
            testedCount += 1
            // 崩溃归因：试跑前落盘当前站，进程崩了报告也能指认
            report.currentSite = "\(site.name) [\(site.api)]"
            write(report)
            let result = await testSite(site)
            report.currentSite = nil
            report.tested += 1
            if result.status == "ok" { report.ok += 1 } else { report.failed += 1 }
            report.results.append(result)
            AppLogger.shared.log("CONFIGTEST",
                "[\(result.status)] \(result.name) engine=\(result.engine) "
                + "items=\(result.itemCount.map(String.init) ?? "-") "
                + "elapsed=\(result.elapsedMs.map(String.init) ?? "-")ms"
                + (result.message.map { " 错误=\($0)" } ?? ""))
            write(report)   // 增量落盘：CI 可看进度，崩溃也有部分结果
        }

        report.done = true
        write(report)
        AppLogger.shared.log("CONFIGTEST",
            "完成 total=\(report.totalSites) tested=\(report.tested) ok=\(report.ok) "
            + "failed=\(report.failed) skipped=\(report.skipped)")
    }

    private static func testSite(_ site: SourceConfig) async -> SiteResult {
        let start = Date()
        let engine = EngineRegistry.shared.engine(for: site)
        let homeTimeout = site.kind == .cspJar ? cspTimeoutSeconds
                                               : perSiteTimeoutSeconds
        let probeTimeout = site.kind == .cspJar ? cspProbeTimeoutSeconds
                                                : perSiteTimeoutSeconds
        do {
            var itemSource: String?
            let home: (categories: [MediaCategory], items: [MediaItem])
            if let csp = engine as? CspEngine {
                let page = try await withTimeout(seconds: homeTimeout) {
                    try await csp.loadHome(config: site)
                }
                home = (page.categories, page.items)
                itemSource = page.itemSource
            } else {
                home = try await withTimeout(seconds: homeTimeout) {
                    try await engine.home(config: site)
                }
            }
            var result = SiteResult(key: site.siteKey ?? site.name, name: site.name,
                              engine: site.kind.rawValue, status: "ok", api: site.api, message: nil,
                              elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                              itemCount: home.items.count,
                              categoryCount: home.categories.count, itemSource: itemSource)
            // detail/play 探针：取 home 首条（无条目则取首个分类首条）验详情与播放解析。
            do {
                var probeItem = home.items.first
                if probeItem == nil, let cat = home.categories.first {
                    let items = try await withTimeout(seconds: probeTimeout) {
                        try await engine.category(config: site, categoryId: cat.id, page: 1)
                    }
                    probeItem = items.first
                }
                if let probeItem {
                    let detail = try await withTimeout(seconds: probeTimeout) {
                        try await engine.detail(config: site, itemId: probeItem.id)
                    }
                    result.detailLines = detail.lines.count
                    result.detailEpisodes = detail.lines.reduce(0) { $0 + $1.episodes.count }
                    if let episode = detail.lines.first?.episodes.first {
                        let play = try await withTimeout(seconds: probeTimeout) {
                            try await engine.play(config: site, episode: episode)
                        }
                        result.playURL = String(play.url.prefix(120))
                    } else {
                        result.probeMessage = "detail 无剧集"
                    }
                } else {
                    result.probeMessage = "home/category 无条目，跳过 detail 探针"
                }
            } catch {
                result.probeMessage = "detail/play 探针失败: \(error.localizedDescription)"
            }
            return result
        } catch {
            return SiteResult(key: site.siteKey ?? site.name, name: site.name,
                              engine: site.kind.rawValue, status: "error", api: site.api,
                              message: error.localizedDescription,
                              elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                              itemCount: nil, categoryCount: nil)
        }
    }

    /// 超时竞速：超时抛错，底层调用在后台自行结束（JS 引擎无中断 API，同其注释口径）。
    private static func withTimeout<T>(seconds: UInt64,
                                       operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                throw EngineError.network("单站试跑超时（\(seconds) 秒）")
            }
            guard let result = try await group.next() else {
                throw EngineError.network("单站试跑无结果")
            }
            group.cancelAll()
            return result
        }
    }

    private static func write(_ report: Report) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(report) else { return }
        try? data.write(to: reportURL, options: .atomic)
    }
}
