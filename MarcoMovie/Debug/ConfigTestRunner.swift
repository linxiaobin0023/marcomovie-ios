import Foundation

/// CI 配置兼容自测模式。
///
/// 启动参数带 `-MMConfigTest <订阅URL>` 时（CI 用 simctl launch 传参），
/// App 启动后自动：导入订阅 → 对可运行站点（JS / JSON CMS）逐个试跑 home
/// （单站超时 20 秒，最多 30 个，drpy/Python/JS 优先于 CMS 试跑；
/// CSP 等 pending 引擎标记跳过）→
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
    }

    private static let maxTestedSites = 30
    private static let perSiteTimeoutSeconds: UInt64 = 20

    /// App 启动时调用：解析启动参数，命中自测模式则后台开跑。
    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-MMConfigTest"),
              index + 1 < args.count else { return }
        let url = args[index + 1]
        AppLogger.shared.log("CONFIGTEST", "自测模式启动 url=\(url)")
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
        var report = Report(url: urlString,
                            startedAt: ISO8601DateFormatter().string(from: Date()),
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
            AppLogger.shared.log("CONFIGTEST", "导入失败 url=\(urlString) 错误=\(error.localizedDescription)")
            return
        }

        report.totalSites = parsed.sites.count
        AppLogger.shared.log("CONFIGTEST",
            "导入成功 sites=\(parsed.sites.count) lives=\(parsed.livesCount) parses=\(parsed.parsesCount)")

        // 试跑顺序：新引擎（drpy/Python/JS）优先，CMS 已大量验证排后，
        // 避免 30 个名额被 CMS 占满、新引擎永远测不到。sorted 为稳定排序，
        // 同 kind 内保持订阅原序。
        func testPriority(_ kind: SourceKind) -> Int {
            switch kind {
            case .nodeDrpy: return 0
            case .python: return 1
            case .quickJS: return 2
            case .httpCms: return 3
            case .cspJar, .webView: return 4
            }
        }
        let orderedSites = parsed.sites.sorted {
            testPriority($0.kind) < testPriority($1.kind)
        }
        var testedCount = 0
        for site in orderedSites {
            // Python 仅在真引擎编入时试跑；CI 降级（无 XCFramework）时
            // 占位引擎必抛 notImplemented，计 failed 会误导，标 skipped。
            #if MM_PYTHON_ENGINE
            let pythonRunnable = true
            #else
            let pythonRunnable = false
            #endif
            let runnable = site.enginePending != true
                && (site.kind == .quickJS || site.kind == .httpCms
                    || site.kind == .nodeDrpy
                    || (site.kind == .python && pythonRunnable))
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
            let result = await testSite(site)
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
        do {
            let home = try await withTimeout(seconds: perSiteTimeoutSeconds) {
                try await engine.home(config: site)
            }
            return SiteResult(key: site.siteKey ?? site.name, name: site.name,
                              engine: site.kind.rawValue, status: "ok", api: site.api, message: nil,
                              elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                              itemCount: home.items.count,
                              categoryCount: home.categories.count)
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
