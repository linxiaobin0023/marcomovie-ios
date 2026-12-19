import Foundation
import os

/// 大栈串行执行器：全部 JNI 调用必须跑在这里，不能用 GCD 队列。
///
/// 根因（AiNew/花卷 PAC SIGABRT，2026-12-19）：GCD 工作线程栈仅
/// 约 512KB，-Xss 只约束 JVM 自建线程、对已附着的 GCD 线程无效。
/// Zero 是 C++ 解释器，每层 Java 调用都对应一层原生递归帧
/// （CppInterpreter/BytecodeInterpreter，单帧数 KB），混淆类
/// merge.y3.m.c 这类深递归解析只需一百多层就把 512KB 栈打穿；
/// 栈溢出信号进 os_bsd_zero 处理路径撞 ShouldNotCallThis，
/// 表现为 PAC/SIGABRT 且无法在进程内捕获。单站新鲜 JVM 不崩、
/// 连续多站才崩，是因为深递归只在特定数据形态下触发，与热计数
/// 编译无关（-Xint/-UseCompiler/CompileThreshold 拉满都拦不住，
/// 正因为根本没走编译路径）。ART 主线程栈 8MB，插件按安卓
/// 栈深写代码，iOS 侧给 64MB 专用线程对齐并留足余量。
final class CspBigStackExecutor: @unchecked Sendable {
    /// 64MB：Zero 单帧按 4KB 估可容纳约 16000 层 Java 调用，
    /// 远超 ART 8MB 栈下插件的实际递归深度。虚拟内存按需提交，
    /// 常驻成本只有实际触达的页。
    static let stackSize = 64 << 20

    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var thread: Thread?

    init(name: String) {
        let thread = Thread { [weak self] in self?.runLoop() }
        thread.name = name
        thread.stackSize = Self.stackSize
        thread.qualityOfService = .userInitiated
        self.thread = thread
        thread.start()
    }

    var isCurrentThread: Bool { Thread.current === thread }

    private func runLoop() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            job()
        }
    }

    func async(_ job: @escaping () -> Void) {
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    /// 同步执行并回传结果；已在本执行器线程上时内联执行防自死锁
    /// （CspWorker operation 内嵌 NativeJvmRuntime.rawCallHost）。
    func sync<T>(_ job: @escaping () throws -> T) throws -> T {
        if isCurrentThread { return try job() }
        var result: Result<T, Error>!
        let done = DispatchSemaphore(value: 0)
        async {
            result = Result { try job() }
            done.signal()
        }
        done.wait()
        return try result.get()
    }
}

/// JNI 是同步调用，不能用 task group 竞速（退出 group 仍会等被取消的 JNI）。
/// 超时只唤醒等待者，已经进入 Zero 的代码在原执行器上自行结束。
///
/// 队列毒化轮换：invoke 已开始执行却超时（插件死循环/无超时网络），
/// 原串行执行器被永久堵死，后续所有站只能等超时。此时把当前执行器
/// 标记毒化并换新执行器承接后续调用；毒化执行器上的 JNI 仍在 JVM 内
/// 自行结束（SpiderHost 注册表并发安全，不同源实例互不共享状态，
/// 同源句柄已由 CspEngine 超时回收销毁重建）。毒化次数有上限，
/// 超过后不再轮换（防插件批量卡死时线程无限膨胀）。
enum CspWorker {
    private struct QueueState {
        var executor = CspBigStackExecutor(name: "app.marcomovie.csp.worker")
        var generation = 0
        var poisonedCount = 0
    }
    private static let state = OSAllocatedUnfairLock(initialState: QueueState())
    private static let maxPoisonedQueues = 4

    struct Timeout: LocalizedError {
        let stage: String
        let seconds: TimeInterval
        let started: Bool

        var errorDescription: String? {
            let reason = started ? "执行超时" : "等待 JVM 超时"
            return "CSP \(stage) \(reason)（\(Int(seconds)) 秒）"
        }
    }

    static func currentExecutor() -> CspBigStackExecutor {
        state.withLock { $0.executor }
    }

    /// 全部 JNI 同步调用入口（NativeJvmRuntime.rawCallHost）：
    /// 落到当前代大栈执行器串行执行；毒化轮换后新调用自动跟随
    /// 新执行器，不再被堵死在旧线程的 queue.sync 上。
    static func executeSync<T>(_ job: @escaping () throws -> T) throws -> T {
        try currentExecutor().sync(job)
    }

    /// 执行中超时毒化该执行器并轮换新执行器（同一执行器只毒化一次）。
    private static func poison(_ executor: CspBigStackExecutor, stage: String) {
        state.withLock { state in
            guard state.executor === executor,
                  state.poisonedCount < maxPoisonedQueues else { return }
            state.poisonedCount += 1
            state.generation += 1
            state.executor = CspBigStackExecutor(
                name: "app.marcomovie.csp.worker.\(state.generation)")
            AppLogger.shared.log(
                "CSP", "invoke 执行超时毒化串行队列（\(stage)），"
                    + "已轮换新队列 generation=\(state.generation) "
                    + "poisoned=\(state.poisonedCount)")
        }
    }

    static func enqueue(_ operation: @escaping () -> Void) {
        currentExecutor().async(operation)
    }

    static func run<T>(timeout: TimeInterval, stage: String,
                       operation: @escaping () throws -> T) async throws -> T {
        let pending = Pending<T>()
        let deadline = DispatchTime.now() + timeout
        let executor = currentExecutor()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.install(continuation)
                if Task.isCancelled {
                    pending.cancel()
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: deadline) { [weak pending] in
                    guard let pending else { return }
                    // 已开始执行仍超时 = 队列被该 invoke 堵死，毒化轮换。
                    if pending.isStarted {
                        poison(executor, stage: stage)
                    }
                    pending.expire(stage: stage, seconds: timeout)
                }
                executor.async {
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

        var isStarted: Bool {
            state.withLock { $0.started && $0.continuation != nil }
        }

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
