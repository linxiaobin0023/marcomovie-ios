import CryptoKit
import Foundation

/// CI / 本地 CSP JVM 自测模式（正式保留，调试入口）。
///
/// 启动参数带 `-MMCspTest <jar 路径或 URL> [api] [ext]` 时
/// （CI 用 simctl launch 传参，api 默认 csp_Douban），App 启动后自动：
/// JVM 点火 + ping → jar 落盘（URL 下载 / 本地路径拷贝，模拟器可读宿主路径）
/// → 清单探查 → dex 转换 → createSpider → homeContent → 结果解析，
/// 增量写 Documents/csp-test.json，并以 CSPTEST 前缀打日志。
/// 无此参数时完全不动作，正常使用行为不变。
enum CspTestRunner {

    private struct Report: Codable {
        var jar: String
        var api: String
        var startedAt: String
        var done: Bool
        var ok: Bool
        var stage: String
        var error: String?
        var ping: String?
        var dexEntries: [String]?
        var nativeLibraries: [String]?
        var convertStats: String?
        var convertMs: Int?
        var homeMs: Int?
        var categoryCount: Int?
        var itemCount: Int?
        /// homeVideoContent 回填条目数（homeContent 自带 list 时为 nil）。
        var homeVideoItemCount: Int?
        var firstTitles: [String]?
        var homeJSONLength: Int?
        var missingClasses: [String]?
        var elapsedMs: Int?
        var detailLines: Int?
        var detailEpisodes: Int?
        var playURL: String?
        var probeMessage: String?
    }

    static func startIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-MMCspTest"),
              index + 1 < args.count else { return }
        let jar = args[index + 1]
        let api = index + 2 < args.count ? args[index + 2] : "csp_Douban"
        let ext = index + 3 < args.count ? args[index + 3] : nil
        AppLogger.shared.log("CSPTEST", "自测模式启动 jar=\(jar) api=\(api)")
        Task.detached(priority: .userInitiated) {
            await run(jarSpec: jar, api: api, ext: ext)
        }
    }

    private static var reportURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("csp-test.json")
    }

    private static func run(jarSpec: String, api: String, ext: String?) async {
        let t0 = Date()
        try? FileManager.default.removeItem(at: reportURL)
        var report = Report(
            jar: jarSpec, api: api,
            startedAt: ISO8601DateFormatter().string(from: Date()),
            done: false, ok: false, stage: "start")
        write(report)

        let runtime = NativeJvmRuntime()
        do {
            // 1) JVM 点火 + ping
            report.stage = "jvm-start"
            write(report)
            try runtime.ensureStarted()
            report.ping = try runtime.ping()
            AppLogger.shared.log("CSPTEST", "JVM 点火 ok ping=\(report.ping ?? "-")")

            // 2) jar 落盘
            report.stage = "jar-fetch"
            write(report)
            let dir = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask).first!
                .appendingPathComponent("csp-test", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let jarFile = dir.appendingPathComponent("spider.jar")
            let convertedJar = dir.appendingPathComponent("converted.jar")
            // 转换缓存：converted.jar + 源 jar SHA256 标记，命中跳过
            // dex 转换（Zero 解释实测 161s）；转换管线变更时 bump
            // convertCacheVersion 使旧缓存失效。
            let convertCacheVersion = "v2-pkcs7-rewrite"
            let cacheMarker = dir.appendingPathComponent(
                "converted.jar.sha256")
            try? FileManager.default.removeItem(at: jarFile)
            if jarSpec.hasPrefix("http://") || jarSpec.hasPrefix("https://") {
                guard let url = URL(string: jarSpec) else {
                    throw EngineError.invalidConfig("jar URL 不合法：\(jarSpec)")
                }
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw EngineError.network("jar 下载 HTTP \(http.statusCode)")
                }
                try data.write(to: jarFile, options: .atomic)
            } else {
                try FileManager.default.copyItem(
                    at: URL(fileURLWithPath: jarSpec), to: jarFile)
            }
            let jarData = try Data(contentsOf: jarFile)
            let manifest = try DexConversionPipeline.probeManifest(jarData: jarData)
            report.dexEntries = manifest.dexEntries
            report.nativeLibraries = manifest.nativeLibraries
            AppLogger.shared.log(
                "CSPTEST",
                "jar 就绪 bytes=\(jarData.count) dex=\(manifest.dexEntries) "
                    + "native=\(manifest.nativeLibraries)")

            // 3) dex 转换（Zero 解释，耗时量级十几秒到数分钟；
            //    缓存命中则跳过，convertMs=0）
            report.stage = "convert"
            write(report)
            let jarDigest = SHA256.hash(data: jarData)
                .map { String(format: "%02x", $0) }.joined()
            let cacheKey = "\(convertCacheVersion):\(jarDigest)"
            let cachedKey = try? String(
                contentsOf: cacheMarker, encoding: .utf8)
            if cachedKey == cacheKey,
               FileManager.default.fileExists(atPath: convertedJar.path) {
                report.convertMs = 0
                report.convertStats = "cache-hit \(cacheKey)"
                AppLogger.shared.log(
                    "CSPTEST", "转换缓存命中，跳过 dex 转换 \(cacheKey)")
            } else {
                let convertStart = Date()
                report.convertStats = try runtime.convertDexReturningStats(
                    jarFile: jarFile, dexEntries: manifest.dexEntries,
                    outputJar: convertedJar)
                report.convertMs = Int(
                    Date().timeIntervalSince(convertStart) * 1000)
                try? cacheKey.write(
                    to: cacheMarker, atomically: true, encoding: .utf8)
                AppLogger.shared.log(
                    "CSPTEST",
                    "转换完成 \(report.convertMs ?? -1)ms stats=\(report.convertStats ?? "-")")
            }

            // 4) 实例化 + home
            report.stage = "create"
            write(report)
            let className = CspEngine.spiderClassName(api: api)
            let handle = try runtime.createSpider(
                convertedJar: convertedJar, className: className, ext: ext)
            AppLogger.shared.log("CSPTEST", "createSpider ok handle=\(handle) class=\(className)")

            report.stage = "home"
            write(report)
            let homeStart = Date()
            let homeJSON = try runtime.invokeSpider(
                handle: handle, method: "homeContent", argsJSON: "[true]")
            report.homeMs = Int(Date().timeIntervalSince(homeStart) * 1000)
            report.homeJSONLength = homeJSON.count
            var home = try CspResultParser.parseHome(json: homeJSON)
            if home.items.isEmpty {
                // 镜像 CspEngine.home 的 homeVideoContent 回填（CatVod 语义）
                if let videoJSON = try? runtime.invokeSpider(
                    handle: handle, method: "homeVideoContent", argsJSON: "[]"),
                   !videoJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let videoItems = try? CspResultParser.parseList(json: videoJSON) {
                    report.homeVideoItemCount = videoItems.count
                    home = (home.categories, videoItems)
                }
            }
            report.categoryCount = home.categories.count
            report.itemCount = home.items.count
            report.firstTitles = home.items.prefix(5).map { $0.title }
            // detail/play 探针：home 首条（无则首分类首条）→ 详情 → 首集播放解析。
            do {
                var probeItem = home.items.first
                if probeItem == nil, let cat = home.categories.first {
                    let catJSON = try runtime.invokeSpider(
                        handle: handle, method: "categoryContent",
                        argsJSON: try argsJSON([cat.id, "1", false, [String: String]()]))
                    probeItem = try CspResultParser.parseList(json: catJSON).first
                }
                if let probeItem {
                    report.stage = "detail"
                    write(report)
                    let detailJSON = try runtime.invokeSpider(
                        handle: handle, method: "detailContent",
                        argsJSON: try argsJSON([[probeItem.id]]))
                    let detail = try CspResultParser.parseDetail(
                        json: detailJSON, fallbackId: probeItem.id)
                    report.detailLines = detail.lines.count
                    report.detailEpisodes = detail.lines.reduce(0) { $0 + $1.episodes.count }
                    if let episode = detail.lines.first?.episodes.first {
                        report.stage = "play"
                        write(report)
                        let playJSON = try runtime.invokeSpider(
                            handle: handle, method: "playerContent",
                            argsJSON: try argsJSON([episode.flag ?? "",
                                                    episode.urlHint, [String]()]))
                        let play = try CspResultParser.parsePlay(
                            json: playJSON, episode: episode)
                        report.playURL = String(play.url.prefix(120))
                    } else {
                        report.probeMessage = "detail 无剧集"
                    }
                } else {
                    report.probeMessage = "home/category 无条目，跳过 detail 探针"
                }
            } catch {
                report.probeMessage = "detail/play 探针失败: \(error.localizedDescription)"
            }
            runtime.destroySpider(handle: handle)
            AppLogger.shared.log(
                "CSPTEST",
                "home 完成 \(report.homeMs ?? -1)ms categories=\(home.categories.count) "
                    + "items=\(home.items.count) first=\(report.firstTitles ?? [])")
            if home.items.isEmpty && home.categories.isEmpty {
                report.error = "home 返回空（json 长度 \(homeJSON.count)）: "
                    + String(homeJSON.prefix(500))
            } else {
                report.ok = true
            }
        } catch {
            report.error = error.localizedDescription
            AppLogger.shared.log(
                "CSPTEST", "失败 stage=\(report.stage) 错误=\(error.localizedDescription)")
        }

        report.missingClasses = runtime.missingClassReport()
        if let missing = report.missingClasses, !missing.isEmpty {
            AppLogger.shared.log("CSPTEST", "missingClassReport: \(missing.joined(separator: "; "))")
        }
        report.elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
        report.done = true
        write(report)
        AppLogger.shared.log(
            "CSPTEST",
            "完成 ok=\(report.ok) stage=\(report.stage) elapsed=\(report.elapsedMs ?? -1)ms")
    }

    private static func argsJSON(_ args: [Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: args),
               as: UTF8.self)
    }

    private static func write(_ report: Report) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(report) else { return }
        try? data.write(to: reportURL, options: .atomic)
    }
}
