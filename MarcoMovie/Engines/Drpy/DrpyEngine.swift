import Foundation

// MARK: - drpy 规则源引擎（JavaScriptCore 宿主，无需 Node 运行时）
//
// drpy 源形态是 `var rule = {...}` 规则对象，靠宿主解释执行。
// 本引擎复用 JSEngine 全部运行时（宿主桥 req/pdfh/pdfa/pd、超时、
// 按源隔离、local 存储），仅注入自定义 scriptLoader：
//   合成脚本 = DrpyHostJS（宿主，把 rule 包装成 spider 并挂 module.exports）
//            + 规则 JS 原文
//            + 尾巴（把 IIFE 内的 var rule 暴露到 globalThis.rule）
// 因此不改 JSEngine.swift 本体。
//
// 规则地址判定（TVBox 生态两种形态都支持）：
//   1. api 是 drpy 宿主脚本（文件名含 drpy，如 drpy2.min.js）、ext 是规则 .js
//      -> 规则取 ext（安卓 drpy 源的通行形态）；
//   2. api 本身是规则 .js -> 规则取 api；
//   3. ext 是 JSON 且含 url 字段 -> 规则取该 url。
// 判定以实际下载内容为准：先按上序取候选下载，若内容不含 rule 对象
// 且另一候选存在，再试另一候选。

final class DrpyEngine: SourceEngine {
    let kind: SourceKind = .nodeDrpy

    private let inner: JSEngine

    /// scriptLoader 可注入以便单测；默认走真实下载 + 规则判定。
    init(scriptLoader: JSScriptLoader? = nil,
         requestHandler: JSRequestHandler? = nil) {
        self.inner = JSEngine(
            scriptLoader: scriptLoader ?? { config in
                try await Self.loadRuleScript(config: config)
            },
            requestHandler: requestHandler,
            cacheRuntimeByConfig: scriptLoader == nil
        )
    }

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        try await inner.home(config: config)
    }

    var supportsRemoteFilter: Bool { inner.supportsRemoteFilter }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        try await inner.category(config: config, categoryId: categoryId, page: page)
    }

    func category(config: SourceConfig, categoryId: String, page: Int,
                  extend: [String: String]) async throws -> [MediaItem] {
        try await inner.category(config: config, categoryId: categoryId,
                                 page: page, extend: extend)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        try await inner.search(config: config, keyword: keyword, page: page)
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try await inner.detail(config: config, itemId: itemId)
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try await inner.play(config: config, episode: episode)
    }

    // MARK: 规则脚本加载与合成

    /// 候选规则地址（按优先级）：ext 规则 > api 规则。
    static func ruleCandidates(config: SourceConfig) -> [String] {
        let api = config.api.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (config.ext ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [String] = []

        // ext 为 JSON 且含 url：规则地址在 url 字段。
        if ext.hasPrefix("{"),
           let data = ext.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let url = dict["url"] as? String, isScriptURL(url) {
            candidates.append(url)
        }
        let apiIsHost = api.lowercased().contains("drpy")
        if isScriptURL(ext), apiIsHost || !isScriptURL(api) {
            candidates.append(ext)
        }
        if isScriptURL(api), !apiIsHost {
            candidates.append(api)
        }
        if isScriptURL(ext), !candidates.contains(ext) {
            candidates.append(ext)
        }
        if isScriptURL(api), !candidates.contains(api) {
            candidates.append(api)
        }
        return candidates
    }

    private static func isScriptURL(_ value: String) -> Bool {
        guard value.hasPrefix("http://") || value.hasPrefix("https://") else { return false }
        let lower = value.lowercased()
        return SubscriptionParser.isJSScript(lower)
    }

    /// 内容是否像 drpy2 完整 spider 宿主（如 drpy2.min.js），而非纯 `var rule = {...}` 规则文件。
    static func looksLikeSpiderHost(_ code: String) -> Bool {
        code.contains("__jsEvalReturn")
            || code.contains("function playParse(")
            || code.contains("function detailParse(")
            || code.contains("export default")
    }

    /// 内容是否像 drpy 规则（var/let/const rule = { 或 rule = {），排除完整 spider 宿主本身。
    static func looksLikeRule(_ code: String) -> Bool {
        if looksLikeSpiderHost(code) { return false }
        return code.range(of: #"(?:var|let|const)?\s*rule\s*=\s*\{"#,
                          options: .regularExpression) != nil
    }

    /// 对上游 drpy2.min.js 做最小 JavaScriptCore 兼容补丁：
    /// 1) JSC 不允许顶层 eval("... return; ...")（QuickJS 放行），把 lazy_code 包成 IIFE；
    /// 2) 保证每次深拷贝 rule_fetch_params 后 fetch_params.headers 恒为对象，防芒果等官方站 NPE。
    static func patchDrpy2ForJSC(_ code: String) -> String {
        var patched = code
        patched = patched.replacingOccurrences(
            of: "eval(lazy_code);",
            with: #"eval("(function(){\n" + lazy_code + "\n})()");"#
        )
        patched = patched.replacingOccurrences(
            of: "fetch_params = JSON.parse(JSON.stringify(rule_fetch_params));",
            with: #"fetch_params = JSON.parse(JSON.stringify(rule_fetch_params || {})); if (!fetch_params || typeof fetch_params !== "object") { fetch_params = {}; } if (!fetch_params.headers || typeof fetch_params.headers !== "object") { fetch_params.headers = {}; }"#
        )
        return patched
    }

    /// 合成最终脚本：宿主 + 规则 + rule 暴露尾巴。
    static func composeScript(ruleCode: String) -> String {
        DrpyHostJS.source
            + "\n;\n" + ruleCode
            + "\n;globalThis.rule = (typeof rule !== 'undefined' && rule) ? rule : globalThis.rule;\n"
    }

    private static func loadRuleScript(config: SourceConfig) async throws -> JSScriptSource {
        let candidates = ruleCandidates(config: config)
        guard !candidates.isEmpty else {
            throw EngineError.invalidConfig(
                "drpy 源「\(config.name)」找不到规则脚本地址（api=\(config.api)，ext=\(config.ext ?? "空")）")
        }
        var lastError: Error?
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            do {
                // 复用 JSEngine 的脚本缓存下载（TTL 6h、浏览器 UA）。
                var probe = config
                probe.api = candidate
                probe.ext = nil
                let source = try await JSScriptCache.shared.load(config: probe)
                if looksLikeSpiderHost(source.code) {
                    // 完整 drpy2 宿主脚本（如 drpy2.min.js，常见于 ext 为 gzip 规则时）：
                    // 直接交给 JSEngine 执行并打最小 JSC 补丁，不再前置 DrpyHostJS 避免污染 $js。
                    AppLogger.shared.log("DRPY", "宿主直跑 源=\(config.name) url=\(candidate)")
                    return JSScriptSource(code: patchDrpy2ForJSC(source.code), baseURL: url)
                }
                if looksLikeRule(source.code) || candidates.count == 1 {
                    AppLogger.shared.log("DRPY", "规则已加载 源=\(config.name) url=\(candidate)")
                    return JSScriptSource(code: composeScript(ruleCode: source.code),
                                          baseURL: url)
                }
                AppLogger.shared.log("DRPY", "候选不是规则形态，试下一个 源=\(config.name) url=\(candidate)")
            } catch {
                lastError = error
            }
        }
        throw lastError ?? EngineError.parse("drpy 源「\(config.name)」规则脚本均不是 rule 形态")
    }
}
