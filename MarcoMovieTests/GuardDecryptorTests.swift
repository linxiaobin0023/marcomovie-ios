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
}
