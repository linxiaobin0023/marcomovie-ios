import Foundation

/// CI 配置兼容自测模式。
///
/// 启动参数带 `-MMConfigTest <订阅URL>` 时（CI 用 simctl launch 传参），
/// App 启动后自动导入订阅，按原顺序试跑最多 30 个 drpy/Python/JS/CMS 站点，
/// CSP 独立取前 30 个，批量准备 jar 后才计 home 耗时。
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
    }

    private struct Report: Codable {
        var startedAt: String
        var done: Bool
        var importError: String?
        var totalSites: Int
        var tested: Int
        var ok: Int
        var failed: Int
        var skipped: Int
        var results: [SiteResult]
        var cspPrepareMs: Int?
        var missingClasses: [String]?
    }

    private static let maxTestedSites = 30
    private static let perSiteTimeoutSeconds: UInt64 = 20

    /// App 启动时调用：解析启动参数，命中自测模式则后台开跑。
    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-MMConfigTest"),
              index + 1 < args.count else { return }
        let url = args[index + 1]
        AppLogger.shared.log("CONFIGTEST", "自测模式启动")
        Task.detached(priority: .userInitiated) {
            await run(urlString: url)
        }
    }

    private static var reportURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("config-test.json")
    }

    private static func run(urlString: String) async {
        // 先删旧报告，CI 以新文件出现 + done=true 判定本轮完成。
        try? FileManager.default.removeItem(at: reportURL)
        var report = Report(startedAt: ISO8601DateFormatter().string(from: Date()),
                            done: false, importError: nil,
                            totalSites: 0, tested: 0, ok: 0, failed: 0, skipped: 0,
                            results: [])
        write(report)

        let parsed: ParsedSubscription
        do {
            parsed = try await SubscriptionImporter.fetch(urlString: urlString,
                                                          subscriptionId: UUID())
        } catch {
            report.importError = error.localizedDescription
            report.done = true
            write(report)
            AppLogger.shared.log("CONFIGTEST", "导入失败 错误=\(error.localizedDescription)")
            return
        }

        report.totalSites = parsed.sites.count
        AppLogger.shared.log("CONFIGTEST",
            "导入成功 sites=\(parsed.sites.count) lives=\(parsed.livesCount) parses=\(parsed.parsesCount)")

        // 试跑顺序：新引擎（drpy/Python/JS）优先，CMS 已大量验证排后，
        // 避免 30 个名额被 CMS 占满、新引擎永远测不到，同 kind 内保持订阅原序。
        func testPriority(_ kind: SourceKind) -> Int {
            switch kind {
            case .nodeDrpy: return 0
            case .python: return 1
            case .quickJS: return 2
            case .httpCms: return 3
            case .cspJar, .webView: return 4
            }
        }
        // Swift 的 sort 不保证同优先级稳定。显式保留订阅原序，
        // 这样 CSP 的前 30 个样本与用户配置顺序一致。
        let orderedSites = parsed.sites.enumerated().sorted { left, right in
            let leftPriority = testPriority(left.element.kind)
            let rightPriority = testPriority(right.element.kind)
            return leftPriority == rightPriority
                ? left.offset < right.offset
                : leftPriority < rightPriority
        }.map(\.element)
        var cspTested = 0
        for site in orderedSites {
            let tested = site.kind == .cspJar ? cspTested : report.tested - cspTested
            if let reason = skipReason(site, tested: tested) {
                report.skipped += 1
                report.results.append(SiteResult(
                    key: site.siteKey ?? site.name, name: site.name,
                    engine: site.kind.rawValue, status: "skipped",
                    api: site.api, message: reason))
                continue
            }
            if site.kind == .cspJar && cspTested == 0 {
                let candidates = orderedSites.filter { $0.kind == .cspJar && $0.isEngineReady }
                let start = Date()
                write(report)
                await CspEngine.shared.prepareJars(for: Array(candidates.prefix(maxTestedSites)))
                report.cspPrepareMs = Int(Date().timeIntervalSince(start) * 1000)
            }
            let result = await testSite(site)
            if site.kind == .cspJar { cspTested += 1 }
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

        if cspTested > 0 {
            report.missingClasses = await NativeJvmRuntime.shared.missingClassReportWithTimeout()
        }
        report.done = true
        write(report)
        AppLogger.shared.log("CONFIGTEST",
            "完成 total=\(report.totalSites) tested=\(report.tested) ok=\(report.ok) "
            + "failed=\(report.failed) skipped=\(report.skipped)")
    }

    private static func skipReason(_ site: SourceConfig, tested: Int) -> String? {
        guard site.isEngineReady else {
            return "引擎待接入 type=\(site.siteType.map(String.init) ?? "-")"
        }
        #if !MM_PYTHON_ENGINE
        if site.kind == .python { return "构建未包含 Python" }
        #endif
        #if !MM_CSP_JVM
        if site.kind == .cspJar { return "构建未包含 CSP JVM" }
        #endif
        if site.kind == .webView { return "WebView 由独立嗅探测试覆盖" }
        if tested >= maxTestedSites { return "超过试跑上限 \(maxTestedSites)" }
        return nil
    }

    private static func testSite(_ site: SourceConfig) async -> SiteResult {
        let start = Date()
        let engine = EngineRegistry.shared.engine(for: site)
        do {
            let home: (categories: [MediaCategory], items: [MediaItem])
            var itemSource: String?
            if let csp = engine as? CspEngine {
                // CSP 自身处理 JNI 等待超时和源降级，外层 task group 不能中断 JNI。
                let page = try await csp.loadHome(config: site)
                home = (page.categories, page.items)
                itemSource = page.itemSource
                guard !home.items.isEmpty || !home.categories.isEmpty else {
                    throw EngineError.emptyResult("CSP home 缺少分类和条目")
                }
            } else {
                home = try await withTimeout(seconds: perSiteTimeoutSeconds) {
                    try await engine.home(config: site)
                }
            }
            return SiteResult(key: site.siteKey ?? site.name, name: site.name,
                              engine: site.kind.rawValue, status: "ok", api: site.api, message: nil,
                              elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                              itemCount: home.items.count,
                              categoryCount: home.categories.count, itemSource: itemSource)
        } catch {
            return SiteResult(key: site.siteKey ?? site.name, name: site.name,
                              engine: site.kind.rawValue, status: "error", api: site.api,
                              message: error.localizedDescription,
                              elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                              itemCount: nil, categoryCount: nil)
        }
    }

    /// 保留其他引擎的协作式超时，task group 会等待已取消的子任务退出。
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
