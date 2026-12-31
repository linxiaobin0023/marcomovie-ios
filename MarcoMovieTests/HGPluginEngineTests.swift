import XCTest
@testable import MarcoMovie

/// 源插件兼容运行时单测：全部合成包，不含任何真实源代码/地址。
final class HGPluginEngineTests: XCTestCase {

    private func syntheticPackage(code: String) -> Data {
        let obj: [String: Any] = [
            "schemaVersion": 1,
            "manifest": [
                "id": "com.example.synthetic",
                "name": "合成测试源",
                "version": "0.1.0",
                "author": "test",
                "network": [
                    "origins": ["https://api.example.com"],
                    "mediaOrigins": ["https://img.example.com"],
                ],
                "capabilities": ["home": true, "search": true],
                "catalog": ["channels": [["id": "ai-duanju", "label": "AI短剧"]]],
                "media": ["imageDecrypt": [
                    "algorithm": "aes-128-cbc",
                    "key": "0123456789abcdef",
                    "iv": "abcdef0123456789",
                    "keyEncoding": "utf8",
                ]],
            ],
            "code": code,
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func testPreviewStaticParse() throws {
        let preview = try HGPluginPackage.preview(syntheticPackage(code: "module.exports={};"))
        XCTAssertEqual(preview.manifestId, "com.example.synthetic")
        XCTAssertEqual(preview.name, "合成测试源")
        XCTAssertEqual(preview.origins, ["https://api.example.com"])
        XCTAssertEqual(preview.channels.first?.label, "AI短剧")
        XCTAssertTrue(preview.hasImageDecrypt)
        XCTAssertTrue(preview.capabilities.contains("home"))
    }

    func testPreviewRejectsBadSchema() {
        let bad = Data(#"{"schemaVersion":2,"manifest":{},"code":"x"}"#.utf8)
        XCTAssertThrowsError(try HGPluginPackage.preview(bad))
    }

    func testGunzipRoundTrip() throws {
        // gzip 固定样本（"hello hg" 的 gzip，python gzip 生成）。
        let b64 = "H4sIAAAAAAACA8tIzcnJV8hIBwCp5qy5CAAAAA=="
        let data = Data(base64Encoded: b64)!
        let out = try HGPluginPackage.gunzipIfNeeded(data)
        XCTAssertEqual(String(data: out, encoding: .utf8), "hello hg")
    }

    func testOriginWhitelist() throws {
        let (manifest, _, _) = try HGPluginPackage.parse(syntheticPackage(code: "module.exports={};"))
        let fetcher = HGHostFetch(manifest: manifest)
        XCTAssertTrue(fetcher.isAllowed(URL(string: "https://api.example.com/x")!))
        XCTAssertTrue(fetcher.isAllowed(URL(string: "https://img.example.com/a.jpg")!))
        XCTAssertFalse(fetcher.isAllowed(URL(string: "https://evil.example.com/x")!))
        XCTAssertFalse(fetcher.isAllowed(URL(string: "http://api.example.com/x")!))
        XCTAssertFalse(fetcher.isAllowed(URL(string: "https://127.0.0.1/x")!))
    }

    func testCryptoRoundTrip() throws {
        let crypto = HGHostCrypto()
        let created = try crypto.callJSON(op: "ecdhP256Create", argsJSON: "{}")
        let createdObj = try JSONSerialization.jsonObject(
            with: Data(created.utf8)) as! [String: Any]
        XCTAssertEqual(
            HGHostCrypto.b64urlDecode(createdObj["publicKeyB64Url"] as! String)?.count, 65)
        // 自派生（对端=自己公钥）只验形状：两把 32 字节密钥。
        let deriveArgs: [String: Any] = [
            "handle": createdObj["handle"] as! String,
            "serverPub": createdObj["publicKeyB64Url"] as! String,
            "salt": HGHostCrypto.b64urlEncode(Data(repeating: 7, count: 16)),
            "infos": ["info-req", "info-res"],
        ]
        let derivedJSON = try crypto.callJSON(
            op: "ecdhP256Derive",
            argsJSON: String(data: JSONSerialization.data(withJSONObject: deriveArgs),
                             encoding: .utf8)!)
        let derived = try JSONSerialization.jsonObject(
            with: Data(derivedJSON.utf8)) as! [String]
        XCTAssertEqual(derived.count, 2)
        XCTAssertEqual(Data(base64Encoded: derived[0])?.count, 32)
        XCTAssertNotEqual(derived[0], derived[1])

        let key = Data(repeating: 3, count: 32).base64EncodedString()
        let nonce = Data(repeating: 0, count: 12).base64EncodedString()
        let encArgs: [String: Any] = ["keyB64": key, "nonceB64": nonce,
                                      "plaintextUtf8": "hello", "aadUtf8": "aad"]
        let encJSON = try crypto.callJSON(
            op: "aes256GcmEncrypt",
            argsJSON: String(data: JSONSerialization.data(withJSONObject: encArgs),
                             encoding: .utf8)!)
        let encObj = try JSONSerialization.jsonObject(
            with: Data(encJSON.utf8)) as! [String: Any]
        let decArgs: [String: Any] = [
            "keyB64": key, "nonceB64": nonce,
            "ciphertextB64Url": encObj["ciphertextB64Url"] as! String,
            "aadUtf8": "aad",
        ]
        let decJSON = try crypto.callJSON(
            op: "aes256GcmDecrypt",
            argsJSON: String(data: JSONSerialization.data(withJSONObject: decArgs),
                             encoding: .utf8)!)
        let decObj = try JSONSerialization.jsonObject(
            with: Data(decJSON.utf8)) as! [String: Any]
        XCTAssertEqual(decObj["plaintextUtf8"] as? String, "hello")

        let b64 = try crypto.callJSON(op: "base64Encode", argsJSON: #"{"text":"abc"}"#)
        XCTAssertTrue(b64.contains("YWJj"))
        let back = try crypto.callJSON(op: "base64Decode", argsJSON: #"{"b64":"YWJj"}"#)
        XCTAssertTrue(back.contains("abc"))
    }

    func testAES128CBCDecrypt() throws {
        // openssl enc -aes-128-cbc -K <hex 0123456789abcdef> -iv <hex abcdef0123456789>
        // 明文 "hello-cover-1234"（16 字节，PKCS7 补整块）。
        let cipher = Data(base64Encoded: "gtnQ9+LnXBu5W7aoM07gvmRCse3Aw3rYBsYixTFxK1I=")!
        let plain = HGPluginStore.aes128CBCDecrypt(
            cipher, key: Data("0123456789abcdef".utf8),
            iv: Data("abcdef0123456789".utf8))
        XCTAssertEqual(plain.flatMap { String(data: $0, encoding: .utf8) },
                       "hello-cover-1234")
    }

    func testMapping() {
        let itemsJSON = """
        {"items":[{"id":12,"title":"剧A","cover":"https://img.example.com/a.jpg",
        "tags":["都市"],"score":9.5,"total_episodes":21,"is_finished":true,
        "description":"简介"}],"pagination":{"page":1,"pages":3,"size":24,"total":50}}
        """
        let policy = HGPluginMediaPolicy(declaredOrigins: [
            "https://api.example.com", "https://img.example.com",
            "https://cdn.example.com",
        ])
        let items = HGPluginEngine.mapItems(itemsJSON, pluginId: "com.example.synthetic",
                                            policy: policy)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, "12")
        XCTAssertEqual(items.first?.posterURL,
                       "https://img.example.com/a.jpg#hgdecrypt=com.example.synthetic")
        XCTAssertTrue(items.first?.remarks?.contains("全21集") == true)
        // 评分进 rating 字段（剧名旁显示），不再拼进 remarks。
        XCTAssertEqual(items.first?.rating, 9.5)
        XCTAssertFalse(items.first?.remarks?.contains("9.5") == true)

        let detailJSON = """
        {"id":12,"title":"剧A","cover":"","episodes":[
        {"ep_num":1,"title":"第1集"},{"ep_num":2,"title":"第2集"}]}
        """
        let detail = HGPluginEngine.mapDetail(detailJSON, pluginId: "p", lineName: "线",
                                              policy: policy)
        XCTAssertEqual(detail?.lines.first?.episodes.count, 2)
        XCTAssertEqual(detail?.lines.first?.episodes.first?.urlHint, "12:1")

        let playbackJSON = """
        {"video_url":"https://cdn.example.com/a.m3u8",
         "headers":{"Referer":"https://api.example.com/"}}
        """
        let play = HGPluginEngine.mapPlayback(playbackJSON, policy: policy)
        XCTAssertEqual(play?.format, "m3u8")
        XCTAssertEqual(play?.headers["Referer"], "https://api.example.com/")
    }

    func testRuntimeStorageAndCrypto() throws {
        let code = """
        var plugin = {
          init: function() { return {ok: true}; },
          home: function(input) {
            var n = Number(host.storage.get('count') || '0') + 1;
            host.storage.set('count', String(n));
            var enc = host.crypto.base64Encode('x');
            return {items: [{id: n, title: 't' + enc.b64, cover: ''}],
                    pagination: {page: 1, pages: 1, size: 24, total: 1}};
          }
        };
        module.exports = plugin;
        """
        let config = try HGPluginStore.install(syntheticPackage(code: code))
        XCTAssertEqual(config.kind, .hgPlugin)
        let runtime = try HGPluginRuntime(id: config.api)
        let first = try runtime.call(method: "home", input: ["page": 1])
        let firstId = ((try JSONSerialization.jsonObject(
            with: Data(first.utf8)) as! [String: Any])["items"] as! [[String: Any]])
            .first!["id"] as! Int
        // 新运行时实例读同一 storage 文件：计数延续（重启会话语义）。
        let runtime2 = try HGPluginRuntime(id: config.api)
        let second = try runtime2.call(method: "home", input: ["page": 1])
        let secondId = ((try JSONSerialization.jsonObject(
            with: Data(second.utf8)) as! [String: Any])["items"] as! [[String: Any]])
            .first!["id"] as! Int
        XCTAssertEqual(secondId, firstId + 1)
    }

    func testAccountSpecAndValidation() {
        let manifest: [String: Any] = ["account": [
            "login": ["enabled": true, "fields": [
                ["name": "username", "type": "text", "label": "账号",
                 "required": true, "minLength": 4, "maxLength": 20],
                ["name": "password", "type": "password", "label": "密码",
                 "required": true, "minLength": 6, "maxLength": 20],
            ]],
            "register": ["enabled": true, "notice": "须知", "fields": [
                ["name": "username", "type": "text", "label": "账号", "required": true],
                ["name": "password", "type": "password", "label": "密码", "required": true],
                ["name": "confirm_password", "type": "password", "label": "确认密码",
                 "required": true, "confirmOf": "password"],
                ["name": "email", "type": "email", "label": "电子邮箱", "required": false],
            ]],
            "features": ["favorites": true, "history": true],
        ]]
        let spec = HGAccountSpec.parse(manifest: manifest)
        XCTAssertEqual(spec?.loginFields.count, 2)
        XCTAssertEqual(spec?.registerFields.count, 4)
        XCTAssertEqual(spec?.features["favorites"], true)
        XCTAssertNotNil(HGAccountSpec.validate(
            fields: spec!.loginFields, values: ["username": "ab", "password": "123456"]))
        XCTAssertNotNil(HGAccountSpec.validate(
            fields: spec!.loginFields, values: ["username": "abcd"]))
        XCTAssertNil(HGAccountSpec.validate(
            fields: spec!.loginFields,
            values: ["username": "abcd", "password": "123456"]))
        XCTAssertNotNil(HGAccountSpec.validate(
            fields: spec!.registerFields,
            values: ["username": "abcd", "password": "123456",
                     "confirm_password": "654321"]))
        XCTAssertNotNil(HGAccountSpec.validate(
            fields: spec!.registerFields,
            values: ["username": "abcd", "password": "123456",
                     "confirm_password": "123456", "email": "bad"]))
        XCTAssertNil(HGAccountSpec.validate(
            fields: spec!.registerFields,
            values: ["username": "abcd", "password": "123456",
                     "confirm_password": "123456", "email": ""]))
    }

    func testExtrasMapping() {
        let policy = HGPluginMediaPolicy(declaredOrigins: ["https://img.example.com"])
        let topics = HGPluginService.mapTopics(
            #"{"items":[{"slug":"hot","title":"热门","cover":"https://img.example.com/t.jpg","intro":"i","video_count":9}]}"#,
            pluginId: "p", policy: policy)
        XCTAssertEqual(topics.first?.slug, "hot")
        XCTAssertEqual(topics.first?.videoCount, 9)
        XCTAssertTrue(topics.first?.cover?.hasSuffix("#hgdecrypt=p") == true)

        let comments = HGPluginService.mapComments(
            #"{"items":[{"id":1,"nickname":"甲","text":"好看","time":"刚刚","likes":3},{"id":2,"text":""}]}"#)
        XCTAssertEqual(comments.count, 1)
        XCTAssertEqual(comments.first?.nickname, "甲")

        let authors = HGPluginService.mapAuthors(
            #"{"items":[{"id":7,"nickname":"作者A","works":12,"followers":34}]}"#)
        XCTAssertEqual(authors.first?.displayName, "作者A")
        XCTAssertEqual(authors.first?.worksCount, 12)

        let favs = HGPluginService.mapAccountItems(
            #"{"items":[{"video_id":42,"title":"剧","cover":"","episode_count":10},{"id":43,"title":"史","last_ep":3}]}"#,
            pluginId: "p", policy: policy)
        XCTAssertEqual(favs.map(\.id), ["42", "43"])
        XCTAssertEqual(favs.last?.remarks, "看到第3集")
    }

    func testSyntheticLoginTokenPersistence() async throws {
        let code = """
        module.exports = {
          init: function() { return {ok: true}; },
          login: function(input) {
            if (!input.fields.username) throw new Error('no user');
            return {token: 'tok-123',
                    user: {id: 5, username: input.fields.username, nickname: '昵称'}};
          },
          logout: function() { return {ok: true}; }
        };
        """
        let config = try HGPluginStore.install(syntheticPackage(code: code))
        let user = try await HGPluginService.shared.login(
            config: config, fields: ["username": "abcd", "password": "123456"])
        XCTAssertEqual(user.id, 5)
        XCTAssertEqual(HGPluginService.shared.cachedUser(config: config)?.nickname, "昵称")
        // 新运行时读同一 storage：host.auth.token 已注入。
        let runtime = try HGPluginRuntime(id: config.api)
        XCTAssertEqual(runtime.pluginStorage.get(HGPluginStorage.hostTokenKey), "tok-123")
        await HGPluginService.shared.logout(config: config)
        XCTAssertNil(HGPluginService.shared.cachedUser(config: config))
    }

    func testMediaPolicyAllowsDeclaredOrigins() {
        let policy = HGPluginMediaPolicy(declaredOrigins: [
            "https://api.example.com", "https://img.example.com",
            "https://cdn.example.com:8443",
        ])
        // 同源/声明媒体域、协议相对、默认端口、尾点 host 均可用。
        XCTAssertNotNil(policy.validatedURLString("https://api.example.com/a.jpg"))
        XCTAssertNotNil(policy.validatedURLString("https://img.example.com/a.jpg"))
        XCTAssertEqual(policy.validatedURLString("//img.example.com/a.jpg"),
                       "https://img.example.com/a.jpg")
        XCTAssertNotNil(policy.validatedURLString("https://img.example.com:443/a.jpg"))
        XCTAssertNotNil(policy.validatedURLString("https://img.example.com./a.jpg"))
        XCTAssertNotNil(policy.validatedURLString("https://cdn.example.com:8443/v.m3u8"))
        // 非声明端口、scheme 降级、未声明域拒绝。
        XCTAssertNil(policy.validatedURLString("https://cdn.example.com/v.m3u8"))
        XCTAssertNil(policy.validatedURLString("http://img.example.com/a.jpg"))
        XCTAssertNil(policy.validatedURLString("https://evil.example.com/a.jpg"))
        XCTAssertNil(policy.validatedURLString("https://img.example.com.evil.com/a.jpg"))
        XCTAssertNil(policy.validatedURLString("https://user:pass@img.example.com/a.jpg"))
        XCTAssertNil(policy.validatedURLString("javascript:alert(1)"))
        XCTAssertNil(policy.validatedURLString("file:///etc/passwd"))
        XCTAssertNil(policy.validatedURLString("data:image/png;base64,AAAA"))
    }

    func testMediaPolicyRejectsPrivateAndLocalEvenIfDeclared() {
        let policy = HGPluginMediaPolicy(declaredOrigins: [
            "https://img.example.com",
            "http://127.0.0.1:9978", "http://192.168.1.1",
            "http://localhost:8080", "https://[::1]",
        ])
        let blocked = [
            "http://127.0.0.1:9978/proxy", "http://127.1/x",
            "http://2130706433/x", "http://0x7f000001/x",
            "http://0177.0.0.1/x", "http://0.0.0.0/x",
            "http://10.0.0.5/x", "http://172.16.0.9/x",
            "http://192.168.1.1/admin", "http://169.254.169.254/latest",
            "http://100.100.0.1/x", "http://[::1]/x",
            "http://[fe80::1]/x", "http://[fd00::1]/x",
            "http://[::ffff:127.0.0.1]/x", "http://localhost:8080/x",
            "http://printer.local/x", "http://nas/x",
            "https://img.example.com@127.0.0.1/x",
        ]
        for url in blocked {
            XCTAssertNil(policy.validatedURLString(url), url)
        }
        XCTAssertNotNil(policy.validatedURLString("https://img.example.com/ok.jpg"))
        // host.fetch 同策略：声明了私网 origin 也打不出去。
        let manifest: [String: Any] = ["network": [
            "origins": ["http://127.0.0.1:9978", "https://api.example.com"],
        ]]
        let fetcher = HGHostFetch(manifest: manifest)
        XCTAssertFalse(fetcher.isAllowed(URL(string: "http://127.0.0.1:9978/x")!))
        XCTAssertTrue(fetcher.isAllowed(URL(string: "https://api.example.com/x")!))
    }

    func testMediaPolicyCDNRotationChannel() {
        // 上游 CDN 换注册域：声明 pic.old.com / yd-hls.old.cn，
        // 实际返回 pic.new.cn / yd-hls.new.cn 应放行（封面/播放）。
        let manifest: [String: Any] = ["network": [
            "origins": ["https://api.example.com"],
            "mediaOrigins": ["https://api.example.com",
                             "https://pic.old.com",
                             "https://yd-hls.old.cn"],
        ]]
        let policy = HGPluginMediaPolicy(manifest: manifest)
        XCTAssertNotNil(policy.validatedURLString("https://pic.new.cn/a.jpg"))
        XCTAssertNotNil(policy.validatedURLString("https://yd-hls.new.cn/v.m3u8"))
        // 任意未声明域、裸注册域、http 降级、非默认端口、私网仍拒。
        XCTAssertNil(policy.validatedURLString("https://evil.example.com/a.jpg"))
        XCTAssertNil(policy.validatedURLString("https://picnew.cn/a.jpg"))
        XCTAssertNil(policy.validatedURLString("http://pic.new.cn/a.jpg"))
        XCTAssertNil(policy.validatedURLString("https://pic.new.cn:8443/a.jpg"))
        XCTAssertNil(policy.validatedURLString("http://127.0.0.1/a.jpg"))
        // origins 里的 API 首标签不进轮换通道。
        XCTAssertNil(policy.validatedURLString("https://api.new.cn/a.jpg"))
        // host.fetch 不走轮换通道：未声明域仍拒。
        let fetcher = HGHostFetch(manifest: manifest)
        XCTAssertFalse(fetcher.isAllowed(URL(string: "https://pic.new.cn/a.jpg")!))
        XCTAssertTrue(fetcher.isAllowed(URL(string: "https://pic.old.com/a.jpg")!))
    }

    func testCoverAndPlaybackWhitelistMapping() {
        let policy = HGPluginMediaPolicy(declaredOrigins: [
            "https://img.example.com", "https://cdn.example.com",
        ])
        // 封面绕白名单：条目保留、海报降级占位；合法封面照常标记。
        let items = HGPluginEngine.mapItems(
            #"{"items":[{"id":1,"title":"甲","cover":"http://192.168.1.1/a.jpg"},{"id":2,"title":"乙","cover":"https://img.example.com/b.jpg"}]}"#,
            pluginId: "p", policy: policy)
        XCTAssertEqual(items.count, 2)
        XCTAssertNil(items.first?.posterURL)
        XCTAssertEqual(items.last?.posterURL,
                       "https://img.example.com/b.jpg#hgdecrypt=p")
        // 专题/云收藏封面同口径。
        let topics = HGPluginService.mapTopics(
            #"{"items":[{"slug":"s","title":"专题","cover":"https://evil.example.com/t.jpg"}]}"#,
            pluginId: "p", policy: policy)
        XCTAssertNil(topics.first?.cover)
        // 播放首选指向内网时换合法候选；全不合规返回 nil 不交播放器。
        let fallback = HGPluginEngine.mapPlayback(
            #"{"video_url":"http://127.0.0.1:9978/v.m3u8","streams":{"hevc":"https://cdn.example.com/v.mp4"}}"#,
            policy: policy)
        XCTAssertEqual(fallback?.url, "https://cdn.example.com/v.mp4")
        XCTAssertEqual(fallback?.format, "mp4")
        XCTAssertNil(HGPluginEngine.mapPlayback(
            #"{"video_url":"https://evil.example.com/v.m3u8"}"#, policy: policy))
        XCTAssertNil(HGPluginEngine.mapPlayback(
            #"{"video_url":"http://192.168.0.2/v.m3u8","streams":{"preview":"http://localhost/v.mp4"}}"#,
            policy: policy))
    }

    func testRuntimeFetchOriginBlocked() throws {
        let code = """
        module.exports = { home: function() {
          return host.fetch({url: 'https://evil.example.com/x', method: 'GET'});
        }};
        """
        _ = try HGPluginStore.install(syntheticPackage(code: code))
        let runtime = try HGPluginRuntime(id: "com.example.synthetic")
        XCTAssertThrowsError(try runtime.call(method: "home", input: [:])) { error in
            XCTAssertTrue(error.localizedDescription.contains("白名单"))
        }
    }

    // MARK: 插件导入失败文案（403/402 正文 message + 脱敏）

    func testPluginImportErrorShowsServerMessage() {
        let body = Data(#"{"code":402,"message":"ticket 已过期，请重新获取"}"#.utf8)
        XCTAssertEqual(PluginImportFetchPolicy.errorText(statusCode: 402, body: body),
                       "HTTP 402：ticket 已过期，请重新获取")
        let nested = Data(#"{"error":{"message":"forbidden"}}"#.utf8)
        XCTAssertEqual(PluginImportFetchPolicy.errorText(statusCode: 403, body: nested),
                       "HTTP 403：forbidden")
    }

    func testPluginImportErrorRedactsURLAndTicket() {
        let body = Data(#"{"message":"bad ticket=v2.fakefakefakefakefakefakefakefake see https://hub.example.com/s/x.json?ticket=v2.fake"}"#.utf8)
        let text = PluginImportFetchPolicy.errorText(statusCode: 403, body: body)
        XCTAssertFalse(text.contains("hub.example.com"))
        XCTAssertFalse(text.contains("fakefake"))
        XCTAssertTrue(text.hasPrefix("HTTP 403："))
    }

    func testPluginImportErrorFallsBackToStatusOnly() {
        XCTAssertEqual(PluginImportFetchPolicy.errorText(
            statusCode: 500, body: Data("<html>oops</html>".utf8)), "HTTP 500")
        XCTAssertEqual(PluginImportFetchPolicy.errorText(
            statusCode: 404, body: Data()), "HTTP 404")
        XCTAssertEqual(PluginImportFetchPolicy.errorText(
            statusCode: 403, body: Data(#"{"code":1}"#.utf8)), "HTTP 403")
    }

    // MARK: 导入自动识别 + 积分文案

    func testImportPayloadDetector() {
        let plugin = Data(#"{"schemaVersion":1,"manifest":{"id":"com.example.x","name":"x"},"code":"x"}"#.utf8)
        XCTAssertEqual(ImportPayloadDetector.detect(plugin), .pluginPackage)
        let sub = Data(#"{"sites":[{"key":"a","name":"a","type":1,"api":"https://example.com"}]}"#.utf8)
        XCTAssertEqual(ImportPayloadDetector.detect(sub), .subscription)
        XCTAssertEqual(ImportPayloadDetector.detect(Data(#"[{"key":"a"}]"#.utf8)), .subscription)
        XCTAssertEqual(ImportPayloadDetector.detect(Data([0x1f, 0x8b, 0x08])), .pluginPackage)
        XCTAssertEqual(ImportPayloadDetector.detect(Data(#"{"foo":1}"#.utf8)), .unknown)
        XCTAssertEqual(ImportPayloadDetector.detect(Data("not json".utf8)), .unknown)
    }

    func testPointsRequiredHumanText() {
        let body = Data(#"{"error":"获取所选视频源需要先消耗 10 积分进行解锁（当前余额 730 积分）","code":"POINTS_REQUIRED","cost":10,"balance":730,"missingSlugs":["com.example.x"]}"#.utf8)
        let text = PluginImportFetchPolicy.errorText(statusCode: 402, body: body)
        XCTAssertEqual(text, "HTTP 402：需消耗 10 积分解锁，余额 730 积分。请先在源站解锁后再导入")
        XCTAssertFalse(text.contains("missingSlugs"))
        XCTAssertFalse(text.contains("{"))
    }

    func testSubscriptionParseErrorHasNoRawJSON() {
        XCTAssertThrowsError(try SubscriptionParser.parse(
            text: #"{"schemaVersion":1,"manifest":{"id":"com.example.x"}}"#,
            baseURL: nil, subscriptionId: UUID())) { error in
            let msg = error.localizedDescription
            XCTAssertTrue(msg.contains("不是订阅配置"))
            XCTAssertFalse(msg.contains("schemaVersion"))
        }
    }
}
