import Foundation
import os

/// JNI 是同步调用，不能用 task group 竞速（退出 group 仍会等被取消的 JNI）。
/// 超时只唤醒等待者，已经进入 Zero 的代码在原队列上自行结束。
enum CspWorker {
    private static let queue = DispatchQueue(label: "app.marcomovie.csp.worker")

    struct Timeout: LocalizedError {
        let stage: String
        let seconds: TimeInterval
        let started: Bool

        var errorDescription: String? {
            let reason = started ? "执行超时" : "等待 JVM 超时"
            return "CSP \(stage) \(reason)（\(Int(seconds)) 秒）"
        }
    }

    static func enqueue(_ operation: @escaping () -> Void) {
        queue.async(execute: operation)
    }

    static func run<T>(timeout: TimeInterval, stage: String,
                       operation: @escaping () throws -> T) async throws -> T {
        let pending = Pending<T>()
        let deadline = DispatchTime.now() + timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.install(continuation)
                if Task.isCancelled {
                    pending.cancel()
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: deadline) { [weak pending] in
                    pending?.expire(stage: stage, seconds: timeout)
                }
                queue.async {
                    guard DispatchTime.now() < deadline else {
                        pending.expire(stage: stage, seconds: timeout)
                        return
                    }
                    guard pending.begin() else { return }
                    let result = Result { try operation() }
                    pending.finish { _ in result }
                }
            }
        } onCancel: {
            pending.cancel()
        }
    }

    /// 取消、超时和正常完成只有一个能取走 continuation。
    private final class Pending<T>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<T, Error>?
            var started = false
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func install(_ continuation: CheckedContinuation<T, Error>) {
            state.withLock { $0.continuation = continuation }
        }

        func begin() -> Bool {
            state.withLock {
                guard $0.continuation != nil else { return false }
                $0.started = true
                return true
            }
        }

        func cancel() {
            finish { _ in .failure(CancellationError()) }
        }

        func expire(stage: String, seconds: TimeInterval) {
            finish { started in .failure(Timeout(stage: stage, seconds: seconds, started: started)) }
        }

        func finish(_ result: (Bool) -> Result<T, Error>) {
            let (waiter, started) = state.withLock { state in
                defer { state.continuation = nil }
                return (state.continuation, state.started)
            }
            waiter?.resume(with: result(started))
        }
    }
}
