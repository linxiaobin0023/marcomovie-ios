import Foundation

/// -MMCspTest <jar 路径或 URL> [api] [ext]。导入、缓存、调用均复用生产引擎。
/// 自测只记录数量和播放类型，避免将订阅参数及播放地址写入报告。
enum CspTestRunner {
    private struct Report: Codable {
        var jar: String
        var api: String
        var startedAt = ISO8601DateFormatter().string(from: Date())
        var done = false
        var ok = false
        var stage = "jvm-start"
        var error: String?
        var ping: String?
        var md5: String?
        var dexEntries: [String]?
        var nativeLibraries: [String]?
        var cacheHit: Bool?
        var convertStats: String?
        var convertMs: Int?
        var homeMs: Int?
        var categoryCount: Int?
        var itemCount: Int?
        var itemSource: String?
        var firstTitles: [String]?
        var categoryItems: Int?
        var searchItems: Int?
        var lines: Int?
        var episodes: Int?
        var playParse: Int?
        var playDirect: Bool?
        var playFormat: String?
        var playHeaderCount: Int?
        var sniffFormat: String?
        var sniffError: String?
        var probeCode: String?
        var missingClasses: [String]?
        var elapsedMs: Int?
    }

    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-MMCspTest"), index + 1 < args.count else { return }
        let jar = args[index + 1]
        let api = index + 2 < args.count ? args[index + 2] : "csp_Douban"
        let ext = index + 3 < args.count ? args[index + 3] : nil
        Task.detached(priority: .userInitiated) {
            await run(jarSpec: jar, api: api, ext: ext)
        }
    }

    private static func run(jarSpec: String, api: String, ext: String?) async {
        let start = Date()
        let runtime = NativeJvmRuntime.shared
        let engine = CspEngine.shared
        let remote = jarSpec.hasPrefix("http://") || jarSpec.hasPrefix("https://")
        let localFile = URL(fileURLWithPath: jarSpec)
        let config = SourceConfig(name: api, kind: .cspJar, api: api, ext: ext,
                                  jar: remote ? jarSpec : localFile.absoluteString)
        var report = Report(jar: remote ? "remote" : localFile.lastPathComponent, api: api)
        write(report)
        do {
            report.ping = try await CspWorker.run(timeout: 20, stage: "点火") { try runtime.ping() }
            guard report.ping == "ok" else { throw EngineError.parse("JVM ping 异常") }
            report.stage = "jar-fetch"
            write(report)
            let data: Data
            if remote {
                guard let url = URL(string: jarSpec) else { throw EngineError.invalidConfig("jar URL 不合法") }
                let (bytes, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw EngineError.network("jar 下载失败")
                }
                data = bytes
            } else {
                data = try Data(contentsOf: localFile)
            }
            let md5 = DexConversionPipeline.md5Hex(of: data)
            let manifest = try DexConversionPipeline.probeManifest(jarData: data)
            report.md5 = md5
            report.dexEntries = manifest.dexEntries
            report.nativeLibraries = manifest.nativeLibraries
            report.cacheHit = try DexConversionPipeline.cached(md5: md5) != nil
            report.stage = "convert"
            write(report)
            let prepared = try await engine.prepareJar(config: config, data: data)
            let meta = try DexConversionPipeline.readMeta(convertedJar: prepared.convertedJar)
            report.convertStats = meta.convertStats
            report.convertMs = report.cacheHit == true ? 0 : meta.conversionSeconds.map { Int($0 * 1000) }
            report.stage = "home"
            write(report)
            let homeStart = Date()
            let home = try await engine.loadHome(config: config)
            report.itemSource = home.itemSource
            report.homeMs = Int(Date().timeIntervalSince(homeStart) * 1000)
            report.categoryCount = home.categories.count
            report.itemCount = home.items.count
            report.firstTitles = home.items.prefix(5).map { $0.title }
            guard let category = home.categories.first, let item = home.items.first else {
                throw EngineError.emptyResult("home 缺少分类或条目")
            }
            let synthetic = api == "csp_Synthetic"
            if synthetic {
                guard item.remarks?.contains("remote=ok") == true else {
                    throw EngineError.network("合成 spider 未收到本地 HTTP 响应")
                }
                report.stage = "category"
                write(report)
                let page = try await engine.category(config: config, categoryId: category.id, page: 2)
                report.categoryItems = page.count
                guard page.first?.id == "v1-2" else { throw EngineError.parse("分类参数或分页异常") }
                report.stage = "search"
                write(report)
                let matches = try await engine.search(config: config, keyword: "合成", page: 1)
                report.searchItems = matches.count
                guard matches.first?.title == "搜索:合成" else { throw EngineError.parse("搜索结果异常") }
            }
            report.stage = "detail"
            write(report)
            let detail = try await engine.detail(config: config, itemId: item.id)
            report.lines = detail.lines.count
            report.episodes = detail.lines.reduce(0) { $0 + $1.episodes.count }
            guard let episode = detail.lines.first?.episodes.first, !episode.urlHint.isEmpty else {
                throw EngineError.emptyResult("detail 没有可选剧集")
            }
            report.stage = "play"
            write(report)
            let json = try await engine.playerContent(config: config, episode: episode)
            let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            let parse = (root?["parse"] as? NSNumber)?.intValue ?? (root?["parse"] as? String).flatMap(Int.init)
            report.playParse = parse
            do {
                let result = try CspResultParser.parsePlay(json: json, episode: episode)
                guard parse == nil || parse == 0 else { throw EngineError.parse("未知的 CSP parse 值") }
                report.playHeaderCount = result.headers.count
                report.playFormat = result.format
                report.probeCode = result.headers["X-Probe-Code"]
                if synthetic && (report.probeCode != "200" || result.url != episode.urlHint) {
                    throw EngineError.parse("合成 spider 播放探测失败")
                }
                report.playDirect = true
            } catch let page as PlaySniffNeeded {
                guard !synthetic else { throw EngineError.parse("合成插件意外返回 parse=1") }
                report.playDirect = false
                report.playHeaderCount = page.headers.count
                // 插件返回待嗅探标记即完成契约验收，后续 WebView 结果独立记录。
                write(report)
                do {
                    let resolved = try await engine.resolvePage(page)
                    report.sniffFormat = resolved.format ?? "unknown"
                } catch {
                    report.sniffError = error.localizedDescription.replacingOccurrences(
                        of: #"https?://\S+"#, with: "[URL]", options: .regularExpression)
                }
            }
            report.ok = true
        } catch {
            report.error = error.localizedDescription.replacingOccurrences(
                of: #"https?://\S+"#, with: "[URL]", options: .regularExpression)
        }
        engine.release(sourceID: config.id)
        report.missingClasses = await runtime.missingClassReportWithTimeout()
        report.elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        report.done = true
        write(report)
    }

    private static func write(_ report: Report) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("csp-test.json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(report).write(to: url, options: .atomic)
            AppLogger.shared.log("CSPTEST", "api=\(report.api) stage=\(report.stage) "
                + "ping=\(report.ping ?? "-") done=\(report.done) ok=\(report.ok) \(report.error ?? "")")
        } catch {
            AppLogger.shared.log("CSPTEST", "写报告失败：\(error.localizedDescription)")
        }
    }
}
