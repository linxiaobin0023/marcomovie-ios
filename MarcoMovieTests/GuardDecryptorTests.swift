import XCTest
@testable import MarcoMovie

/// 王二小 DexNative 守卫壳 S-box 解密（2026-12-19 PoC 落地）。
final class GuardDecryptorTests: XCTestCase {

    /// 加密公式 cipher = rol1(plain) XOR 0x5F，4 明文字节例外两两交换。
    private func encrypt(_ plain: UInt8) -> UInt8 {
        switch plain {
        case 0x2B: return 0x02
        case 0xAB: return 0x04
        case 0xAD: return 0x08
        case 0xAE: return 0x09
        default: return ((plain << 1) | (plain >> 7)) ^ 0x5F
        }
    }

    func testDecryptInvertsEncryptForAllBytes() {
        for value in 0...255 {
            let plain = UInt8(value)
            XCTAssertEqual(GuardDecryptor.decryptByte(encrypt(plain)), plain,
                           "字节 \(plain) 往返失败")
        }
    }

    func testDecryptZipMagic() {
        // 真 jar 以 PK\x03\x04 开头，加密后应能解回。
        let plain: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        let cipher = Data(plain.map(encrypt))
        XCTAssertEqual([UInt8](GuardDecryptor.decrypt(cipher)), plain)
    }

    func testNonGuardJarReturnsNil() throws {
        let manifest = CspJarManifest(
            dexEntries: ["classes.dex"], nativeLibraries: [], hasAssets: false)
        XCTAssertNil(try GuardDecryptor.unwrapGuardJar(
            jarData: Data([0x50, 0x4B, 0x03, 0x04]), manifest: manifest))
    }

    func testGuardWithoutDexNativeThrows() {
        let manifest = CspJarManifest(
            dexEntries: ["classes.dex"], nativeLibraries: [], hasAssets: true,
            guardEntries: ["assets/x.guard"])
        XCTAssertThrowsError(try GuardDecryptor.unwrapGuardJar(
            jarData: Data("no shell marker".utf8), manifest: manifest))
    }

    /// 构造含 classes.dex 条目的最小合法无压缩 ZIP（供 S-box 轮换兜底测试）。
    private func makeMinimalDexZip() -> Data {
        let name = Data("classes.dex".utf8)
        let body = Data("dex\n035\0synthetic-dex-payload".utf8)
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        var out = Data()
        // Local file header (30 + name + body)
        out.append(contentsOf: u32(0x0403_4b50))
        out.append(contentsOf: u16(20)) // version
        out.append(contentsOf: u16(0))  // flags
        out.append(contentsOf: u16(0))  // stored
        out.append(contentsOf: u16(0))  // time
        out.append(contentsOf: u16(0))  // date
        out.append(contentsOf: u32(0))  // crc (probeManifest不校CRC)
        out.append(contentsOf: u32(body.count))
        out.append(contentsOf: u32(body.count))
        out.append(contentsOf: u16(name.count))
        out.append(contentsOf: u16(0))  // extra
        out.append(name)
        out.append(body)
        let cdOffset = out.count
        // Central directory header (46 + name)
        out.append(contentsOf: u32(0x0201_4b50))
        out.append(contentsOf: u16(20))
        out.append(contentsOf: u16(20))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u32(0))
        out.append(contentsOf: u32(body.count))
        out.append(contentsOf: u32(body.count))
        out.append(contentsOf: u16(name.count))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u32(0))
        out.append(contentsOf: u32(0)) // local header offset
        out.append(name)
        let cdSize = out.count - cdOffset
        // EOCD (22 bytes)
        out.append(contentsOf: u32(0x0605_4b50))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(1))
        out.append(contentsOf: u16(1))
        out.append(contentsOf: u32(cdSize))
        out.append(contentsOf: u32(cdOffset))
        out.append(contentsOf: u16(0))
        return out
    }

    func testRecoverRotatedRotateXorSBox() {
        let plain = makeMinimalDexZip()
        // 轮换后的新 S-box：cipher = rol3(plain) ^ 0xA7
        let cipher = Data(plain.map { p in ((p << 3) | (p >> 5)) ^ 0xA7 })
        let recovered = GuardDecryptor.recoverRotatedPayload(cipher)
        XCTAssertEqual(recovered?.data, plain)
        XCTAssertEqual(recovered?.strategy, "ror3-xor-0xA7")
    }

    func testRecoverRotatedAddXorSBox() {
        let plain = makeMinimalDexZip()
        // 轮换后的偏移-异或 S-box：cipher = (plain ^ 0x3C) &+ 37
        let cipher = Data(plain.map { p in (p ^ 0x3C) &+ 37 })
        let recovered = GuardDecryptor.recoverRotatedPayload(cipher)
        XCTAssertEqual(recovered?.data, plain)
    }

    func testRecoverArbitrarySBoxFromEmbeddedSo() {
        let plain = makeMinimalDexZip()
        // 构造非仿射任意 256 字节置换表（Fisher-Yates 确定性洗牌）
        var encTable = Array(0..<256).map(UInt8.init)
        var seed: UInt32 = 0x1357_9BDF
        for i in stride(from: 255, through: 1, by: -1) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let j = Int(seed % UInt32(i + 1))
            encTable.swapAt(i, j)
        }
        let cipher = Data(plain.map { encTable[Int($0)] })
        // 将加密置换表嵌入模拟 .so 字节流中，验证逆表自动提取与还原
        var fakeSo = Data(repeating: 0x00, count: 64)
        fakeSo.append(contentsOf: encTable)
        fakeSo.append(Data(repeating: 0xFF, count: 64))
        let recovered = GuardDecryptor.recoverRotatedPayload(cipher, soPayloads: [fakeSo])
        XCTAssertEqual(recovered?.data, plain)
        XCTAssertTrue(recovered?.strategy.hasPrefix("so-sbox-inv@") == true)
    }

    func testRecoverGarbageReturnsNil() {
        let garbage = Data((0..<128).map { UInt8(($0 * 37 + 13) & 0xFF) })
        XCTAssertNil(GuardDecryptor.recoverRotatedPayload(garbage))
    }
}
