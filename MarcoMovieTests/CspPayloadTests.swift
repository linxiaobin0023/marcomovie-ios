import XCTest
@testable import MarcoMovie

/// SpiderHost 契约 payload 形状测试（纯函数，不起 JVM）：
/// convertDex/createSpider/invokeSpider 的 arg2 JSON 键名与 args 数组形态
/// 必须与 host/src/com/marcomovie/host/SpiderHost.java 一致。
final class CspPayloadTests: XCTestCase {

    private func jsonObject(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testConvertDexPayload() throws {
        let payload = try jsonObject(NativeJvmRuntime.convertDexPayload(
            output: "/tmp/converted.jar", dexEntries: ["classes.dex", "classes2.dex"]))
        XCTAssertEqual(payload["output"] as? String, "/tmp/converted.jar")
        XCTAssertEqual(payload["dexEntries"] as? [String],
                       ["classes.dex", "classes2.dex"])
    }

    func testCreateSpiderPayload() throws {
        let payload = try jsonObject(NativeJvmRuntime.createSpiderPayload(
            className: "com.github.catvod.spider.Douban", ext: nil))
        XCTAssertEqual(payload["className"] as? String,
                       "com.github.catvod.spider.Douban")
        XCTAssertEqual(payload["ext"] as? String, "")
    }

    func testInvokeSpiderPayloadArgsIsArray() throws {
        // argsJSON 是参数数组字符串，嵌入后必须是数组而非字符串。
        let payload = try jsonObject(NativeJvmRuntime.invokeSpiderPayload(
            method: "categoryContent",
            argsJSON: #"["movie","1",false,{"area":"大陆"}]"#))
        XCTAssertEqual(payload["method"] as? String, "categoryContent")
        let args = try XCTUnwrap(payload["args"] as? [Any])
        XCTAssertEqual(args.count, 4)
        XCTAssertEqual(args[0] as? String, "movie")
        XCTAssertEqual(args[2] as? Bool, false)
        XCTAssertEqual((args[3] as? [String: Any])?["area"] as? String, "大陆")
    }

    func testInvokeSpiderPayloadInvalidArgsFallsBackToEmpty() throws {
        let payload = try jsonObject(NativeJvmRuntime.invokeSpiderPayload(
            method: "homeContent", argsJSON: "not-json"))
        XCTAssertEqual((payload["args"] as? [Any])?.count, 0)
    }

    func testParseMissingClassReport() {
        let lines = NativeJvmRuntime.parseMissingClassReport(
            #"[{"kind":"class","name":"android.view.View","count":3},{"kind":"method","name":"x.y()V","count":1}]"#)
        XCTAssertEqual(lines, ["class android.view.View x3", "method x.y()V x1"])
        XCTAssertEqual(NativeJvmRuntime.parseMissingClassReport("[]"), [])
    }

    func testSpiderClassName() {
        XCTAssertEqual(CspEngine.spiderClassName(api: "csp_Douban"),
                       "com.github.catvod.spider.Douban")
        XCTAssertEqual(CspEngine.spiderClassName(api: "com.example.Foo"),
                       "com.example.Foo")
    }

    func testAiNewFamilySpiderClassNames() {
        // AiNew/AiPan/AiQw 类族已通过 CompatibleDexReader 构造器重写根治 PAC 崩溃，
        // 不再做预检拦截，统一映射为标准 Spider 类名。
        XCTAssertEqual(CspEngine.spiderClassName(api: "csp_AiNewHuaJuanGuard"),
                       "com.github.catvod.spider.AiNewHuaJuanGuard")
        XCTAssertEqual(CspEngine.spiderClassName(api: "csp_AiPan1MeGuard"),
                       "com.github.catvod.spider.AiPan1MeGuard")
        XCTAssertEqual(CspEngine.spiderClassName(api: "csp_AiQwMkvGuard"),
                       "com.github.catvod.spider.AiQwMkvGuard")
        XCTAssertTrue(DexConversionPipeline.converterVersion.contains("v10"))
    }
}
