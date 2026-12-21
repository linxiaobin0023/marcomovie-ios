import Foundation

/// 异步超时竞速：operation 超过时限未返回即抛 TimeoutError，
/// 调用方 UI 不再被无超时的源站请求无限挂住（首页上拉根因）。
///
/// 不用 TaskGroup：子任务不响应取消时 TaskGroup 退出仍要等它
/// 跑完，超时等于没超时。改 continuation 竞速：detached 任务
/// 跑 operation，计时任务先到就 resume 抛错，operation 在后台
/// 自然结束、结果丢弃不回写 UI。
enum AsyncTimeout {
    struct TimeoutError: LocalizedError {
        let seconds: Double
        var errorDescription: String? {
            "请求超时（\(Int(seconds))s），源站响应过慢，请重试。"
        }
    }

    static func run<T>(seconds: Double,
                       operation: @escaping () async throws -> T) async throws -> T {
        let stateLock = NSLock()
        var resumed = false
        var continuationRef: CheckedContinuation<T, Error>?

        func resumeOnce(_ result: Result<T, Error>) {
            stateLock.lock()
            let shouldResume = !resumed
            resumed = true
            let cont = continuationRef
            continuationRef = nil
            stateLock.unlock()
            if shouldResume { cont?.resume(with: result) }
        }

        let workTask = Task.detached(priority: .userInitiated) {
            try await operation()
        }
        let timerTask = Task.detached(priority: .utility) {
            try? await Task.sleep(
                nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // 先提交 TimeoutError 再取消 workTask，避免 workTask 抢先抛出 CancellationError 覆盖超时错误。
            resumeOnce(.failure(TimeoutError(seconds: seconds)))
            workTask.cancel()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                stateLock.lock()
                if resumed {
                    stateLock.unlock()
                    cont.resume(throwing: TimeoutError(seconds: seconds))
                    return
                }
                continuationRef = cont
                stateLock.unlock()

                Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await workTask.value
                        timerTask.cancel()
                        resumeOnce(.success(value))
                    } catch {
                        timerTask.cancel()
                        resumeOnce(.failure(error))
                    }
                }
            }
        } onCancel: {
            workTask.cancel()
            timerTask.cancel()
            resumeOnce(.failure(CancellationError()))
        }
    }
}
