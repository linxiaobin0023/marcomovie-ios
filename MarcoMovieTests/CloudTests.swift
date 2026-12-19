import XCTest
@testable import MarcoMovie

final class CloudTests: XCTestCase {

    // MARK: 凭据加密落盘

    func testCloudAccountSecretsEncryptedRoundTrip() throws {
        let account = CloudAccount(kind: .quark, name: "夸克",
                                   secrets: ["cookie": "__pus=secret-value; __kp=abc"])
        let data = try JSONEncoder().encode(account)
        let text = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("secret-value"), "密文不应包含明文凭据")
        XCTAssertTrue(text.contains("enc:v1:"))
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)
        XCTAssertEqual(decoded.secrets["cookie"], "__pus=secret-value; __kp=abc")
        XCTAssertEqual(decoded.kind, .quark)
    }

    func testCloudAccountEmptySecrets() throws {
        let account = CloudAccount(kind: .alist, name: "AList",
                                   serverURL: "http://localhost:5244")
        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)
        XCTAssertTrue(decoded.secrets.isEmpty)
    }

    // MARK: Emby/Jellyfin 解析

    func testParseEmbyItems() {
        let json: [String: Any] = ["Items": [
            ["Id": "1", "Name": "电影库", "Type": "CollectionFolder", "IsFolder": true],
            ["Id": "2", "Name": "沙丘", "Type": "Movie", "IsFolder": false,
             "MediaSources": [["Size": 123456789]]],
            ["Name": "缺 Id 应跳过"],
        ]]
        let items = MediaServerClient.parseEmbyItems(json: json, base: "http://nas:8096", token: "tok")
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertFalse(items[1].isFolder)
        XCTAssertTrue(items[1].isVideo)
        XCTAssertEqual(items[1].size, 123456789)
        XCTAssertTrue(items[1].thumbnailURL?.contains("api_key=tok") == true)
    }

    // MARK: AList 解析

    func testParseAListItems() {
        let json: [String: Any] = ["code": 200, "data": ["content": [
            ["name": "剧集", "is_dir": true, "size": 0],
            ["name": "ep01.mkv", "is_dir": false, "size": 2048, "thumb": "http://x/t.jpg"],
        ]]]
        let items = MediaServerClient.parseAListItems(json: json, parentPath: "/media")
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "/media/剧集")
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].playKey, "/media/ep01.mkv")
        XCTAssertTrue(items[1].isVideo)
    }

    func testNormalizeBase() {
        XCTAssertEqual(MediaServerClient.normalizeBase("192.168.1.10:8096/"),
                       "http://192.168.1.10:8096")
        XCTAssertEqual(MediaServerClient.normalizeBase("https://emby.example.com///"),
                       "https://emby.example.com")
    }

    // MARK: 网盘列表解析

    func testParseAliyunList() {
        let json: [String: Any] = ["items": [
            ["file_id": "f1", "name": "文件夹", "type": "folder"],
            ["file_id": "f2", "name": "movie.mp4", "type": "file", "size": 999,
             "thumbnail": "https://x/t.jpg"],
        ]]
        let items = AliyunPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].size, 999)
    }

    func testParseBaiduList() {
        let json: [String: Any] = ["errno": 0, "list": [
            ["server_filename": "视频", "path": "/视频", "isdir": 1, "fs_id": 111],
            ["server_filename": "a.mkv", "path": "/a.mkv", "isdir": 0, "fs_id": 222,
             "size": 4096, "thumbs": ["url2": "https://x/2.jpg"]],
        ]]
        let items = BaiduPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].playKey, "222")
        XCTAssertEqual(items[1].thumbnailURL, "https://x/2.jpg")
    }

    func testParseQuarkList() {
        let json: [String: Any] = ["code": 0, "data": ["list": [
            ["fid": "a", "file_name": "目录", "dir": true],
            ["fid": "b", "file_name": "b.mp4", "dir": false, "size": 123],
        ]]]
        let items = QuarkPan.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[1].size, 123)
    }

    func testParse115List() {
        let json: [String: Any] = ["state": true, "data": [
            ["cid": "100", "n": "电影"],
            ["fid": "200", "n": "c.mkv", "pc": "pick123", "s": 8192],
        ]]
        let items = Pan115.parseList(json: json)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isFolder)
        XCTAssertEqual(items[0].id, "100")
        XCTAssertEqual(items[1].playKey, "pick123")
    }

    // MARK: 百度签名 / Cookie 合并

    func testBaiduDownloadSignDeterministic() {
        let sign = BaiduPan.downloadSign(sign1: "abc123", sign3: "keykey")
        XCTAssertFalse(sign.isEmpty)
        XCTAssertEqual(sign, BaiduPan.downloadSign(sign1: "abc123", sign3: "keykey"))
        XCTAssertNotEqual(sign, BaiduPan.downloadSign(sign1: "abc124", sign3: "keykey"))
        XCTAssertNotNil(Data(base64Encoded: sign))
    }

    func testMergeCookies() {
        let merged = CloudHTTP.mergeCookies(old: "BDUSS=old; BAIDUID=1",
                                            new: "BDUSS=new; STOKEN=2")
        XCTAssertTrue(merged.contains("BDUSS=new"))
        XCTAssertTrue(merged.contains("BAIDUID=1"))
        XCTAssertTrue(merged.contains("STOKEN=2"))
        XCTAssertFalse(merged.contains("BDUSS=old"))
    }

    func testQRCodeGeneration() {
        XCTAssertNotNil(CloudQRLoginView.makeQRCode("https://115.com/scan/dg-test"))
    }
}
