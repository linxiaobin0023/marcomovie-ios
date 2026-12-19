import XCTest
@testable import MarcoMovie

final class AIServiceTests: XCTestCase {

    func testEndpointNormalization() {
        XCTAssertEqual(
            AIService.endpointURL(baseURL: "https://api.openai.com/v1")?.absoluteString,
            "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(
            AIService.endpointURL(baseURL: "https://api.deepseek.com/v1/")?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions")
        XCTAssertEqual(
            AIService.endpointURL(baseURL: "https://x.example/v1/chat/completions")?.absoluteString,
            "https://x.example/v1/chat/completions")
        XCTAssertNil(AIService.endpointURL(baseURL: ""))
        XCTAssertNil(AIService.endpointURL(baseURL: "not a url"))
        XCTAssertNil(AIService.endpointURL(baseURL: "ftp://x.example/v1"))
    }

    func testNoKeyZeroRequest() async {
        // 无 Key / 无模型必须在发请求前抛错（零请求语义）。
        for config in [
            AIConfig(baseURL: "https://api.openai.com/v1", apiKey: "", model: "gpt-4o-mini"),
            AIConfig(baseURL: "https://api.openai.com/v1", apiKey: "sk-x", model: ""),
            AIConfig(baseURL: "", apiKey: "sk-x", model: "m"),
        ] {
            XCTAssertFalse(config.isReady)
            do {
                _ = try await AIService.chat(
                    messages: [AIMessage(role: "user", content: "hi")],
                    config: config)
                XCTFail("未配置不应发请求")
            } catch let error as AIError {
                guard case .notConfigured = error else {
                    return XCTFail("应为 notConfigured，实际 \(error)")
                }
            } catch {
                XCTFail("意外错误 \(error)")
            }
        }
    }

    func testParseReply() {
        let json = #"{"choices":[{"message":{"role":"assistant","content":" 在的 "}}]}"#
        XCTAssertEqual(AIService.parseReply(Data(json.utf8)), "在的")
        XCTAssertNil(AIService.parseReply(Data(#"{"choices":[]}"#.utf8)))
        XCTAssertNil(AIService.parseReply(Data("oops".utf8)))
    }

    func testParseKeywords() {
        XCTAssertEqual(AIService.parseKeywords(#"["盗梦空间","星际穿越"]"#),
                       ["盗梦空间", "星际穿越"])
        XCTAssertEqual(AIService.parseKeywords("```json\n[\"漫长的季节\", \"隐秘的角落\"]\n```"),
                       ["漫长的季节", "隐秘的角落"])
        XCTAssertEqual(AIService.parseKeywords("1. 繁花\n2. 漫长的季节"),
                       ["繁花", "漫长的季节"])
        XCTAssertEqual(AIService.parseKeywords(#"["繁花","繁花"]"#), ["繁花"])
    }

    func testParseRecommendations() {
        let text = """
        好的，给你挑了：
        [{"title":"漫长的季节","reason":"东北悬疑，后劲大"},
         {"title":"繁花","reason":"王家卫下饭"},
         {"title":"漫长的季节","reason":"重复"}]
        """
        let list = AIService.parseRecommendations(text)
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list.first?.title, "漫长的季节")
        XCTAssertEqual(list.first?.reason, "东北悬疑，后劲大")
        XCTAssertTrue(AIService.parseRecommendations("没有数组").isEmpty)
    }

    func testSettingsRoundTripEncryptsAIKey() throws {
        var settings = AppSettings()
        settings.aiBaseURL = "https://api.deepseek.com/v1"
        settings.aiAPIKey = "sk-secret-123"
        settings.aiModel = "deepseek-chat"
        let data = try JSONEncoder().encode(settings)
        let text = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("sk-secret-123"), "Key 不应明文落盘")
        XCTAssertTrue(text.contains("enc:v1:"))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded.aiAPIKey, "sk-secret-123")
        XCTAssertEqual(decoded.aiModel, "deepseek-chat")
        XCTAssertEqual(decoded.aiBaseURL, "https://api.deepseek.com/v1")
    }

    func testOldSettingsDecodeDefaultsAI() throws {
        let old = #"{"keepAliveEnabled":true}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.aiBaseURL, "https://api.openai.com/v1")
        XCTAssertEqual(decoded.aiAPIKey, "")
        XCTAssertEqual(decoded.aiModel, "")
    }
}
