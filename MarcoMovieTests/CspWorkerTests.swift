import XCTest
@testable import MarcoMovie

/// Codex aef0369 合并：CspWorker 串行队列超时语义。
final class CspWorkerTests: XCTestCase {
    func testWorkerSkipsExpiredCalls() async throws {
        let permit = DispatchSemaphore(value: 0)
        CspWorker.enqueue { _ = permit.wait(timeout: .now() + 2) }
        do {
            try await CspWorker.run(timeout: 0.05, stage: "排队") { XCTFail("超时后不应再执行 JNI") }
            XCTFail("应放弃等待")
        } catch let timeout as CspWorker.Timeout {
            XCTAssertFalse(timeout.started)
        }
        permit.signal()
        try await CspWorker.run(timeout: 2, stage: "恢复") {}
    }

    /// AiNew/花卷崩溃根治：JNI 必须跑在 64MB 大栈线程上，
    /// GCD 小栈下 Zero 深递归溢出 SIGABRT。深递归 20000 层
    /// 在普通线程必爆，在执行器上应安然返回。
    func testBigStackExecutorDeepRecursion() throws {
        func recurse(_ depth: Int) -> Int {
            if depth == 0 { return 0 }
            // 每层占一帧真实栈空间，防尾递归优化假过。
            var buffer = [UInt8](repeating: UInt8(depth & 0xff), count: 256)
            let below = recurse(depth - 1)
            return below + Int(buffer[0]) * 0 + 1
        }
        let result = try CspWorker.executeSync { recurse(20000) }
        XCTAssertEqual(result, 20000)
        XCTAssertEqual(CspBigStackExecutor.stackSize, 64 << 20)
    }

    /// operation 内嵌 rawCallHost 的同步重入不能自死锁。
    func testExecuteSyncReentrancy() throws {
        let result = try CspWorker.executeSync {
            try CspWorker.executeSync { 42 }
        }
        XCTAssertEqual(result, 42)
    }
}
