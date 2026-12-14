import Foundation
import os

/// 单并发 FIFO。翻译在取得执行槽后才开始计执行时限。
actor LLMQueue {
    static let defaultQueueLimit = 16
    typealias Work = @Sendable (Execution) async throws -> LLMTranslation
    typealias Generate = @Sendable (LLMWorkerRequest, Execution) async throws -> LLMWorkerReply

    enum Timing: Hashable, Sendable {
        case translation(wait: Duration, execution: Duration)
        case total(Duration) // 模型自检沿用整笔时限
    }

    struct Execution: Sendable {
        fileprivate let deadline: ContinuousClock.Instant
        fileprivate let cancelled: OSAllocatedUnfairLock<Bool>

        func check() throws {
            guard deadline > .now, !Task.isCancelled, !cancelled.withLock({ $0 }) else {
                throw TranslationEngineError.timeout
            }
        }
    }

    private struct Job {
        let id: UUID
        let waitDeadline: ContinuousClock.Instant
        let executionLimit: Duration?
        let cancelled: OSAllocatedUnfairLock<Bool>
        let counted: Bool
        let work: Work
        let reply: CheckedContinuation<LLMTranslation, any Error>
        let waitTimer: Task<Void, Never>
    }

    private struct Active {
        let job: Job
        let execution: Execution
        let task: Task<Void, Never>
        let timer: Task<Void, Never>
        var replied = false
    }

    private let stats: ServerStats
    private let queueLimit: Int
    private let idleDelay: Duration
    private(set) var counts = (running: 0, queued: 0)
    private var queue: [Job] = []
    private var active: Active?
    private var idle: Task<Void, Never>?
    private var unloadOnDrain = false

    private let generateReply: Generate
    private let unload: @Sendable () async -> Void

    init(
        stats: ServerStats, queueLimit: Int = defaultQueueLimit, idleDelay: Duration = .seconds(30),
        generate: @escaping Generate, unload: @escaping @Sendable () async -> Void = {}
    ) {
        self.stats = stats
        self.queueLimit = queueLimit
        self.idleDelay = idleDelay
        self.generateReply = generate
        self.unload = unload
    }

    nonisolated func generate(_ request: LLMWorkerRequest, _ execution: Execution) async throws -> LLMWorkerReply {
        try execution.check()
        return try await generateReply(request, execution)
    }

    func submit(
        timing: Timing, counted: Bool = true, work: @escaping Work
    ) async throws -> LLMTranslation {
        let id = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let waitLimit: Duration
        let executionLimit: Duration?
        switch timing {
        case .translation(let wait, let execution):
            waitLimit = wait
            executionLimit = execution
        case .total(let limit):
            waitLimit = limit
            executionLimit = nil
        }
        let waitDeadline = ContinuousClock.now + waitLimit
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                if cancelled.withLock({ $0 }) {
                    reply.resume(throwing: TranslationEngineError.timeout)
                    return
                }
                if waitDeadline <= .now {
                    reply.resume(throwing: TranslationEngineError.queueTimeout)
                    return
                }
                if active != nil, queue.count >= queueLimit {
                    reply.resume(throwing: TranslationEngineError.queueFull)
                    if counted { Task { await stats.recordRejected() } }
                    return
                }
                let waitTimer = Task {
                    do { try await ContinuousClock().sleep(until: waitDeadline) } catch { return }
                    cancelWaiting(id: id, error: .queueTimeout)
                }
                queue.append(Job(id: id, waitDeadline: waitDeadline, executionLimit: executionLimit,
                                 cancelled: cancelled, counted: counted, work: work, reply: reply, waitTimer: waitTimer))
                idle?.cancel()
                idle = nil
                pump()
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { await self.cancelRequest(id: id) }
        }
    }

    func clearQueue() {
        let queued = queue
        queue.removeAll()
        for job in queued { complete(job, .failure(TranslationEngineError.queueFlushed)) }
        pump()
    }

    func reset() {
        clearQueue()
        if let id = active?.job.id { cancelActive(id: id, error: .queueFlushed) }
        requestUnload()
    }

    /// 切离 LLMMT 时，在已持有快照的请求用完后立即卸载。
    func requestUnload() {
        unloadOnDrain = true
        idle?.cancel()
        idle = nil
        scheduleIdle()
    }

    /// 删除模型前调用，提交方此时已停止接收新请求。
    func unloadWhenIdle() async {
        if active == nil { await unload() } else { requestUnload() }
    }

    func drainAndUnload() async {
        while let task = active?.task { await task.value }
        await unload()
    }

    private func pump() {
        if active == nil {
            while !queue.isEmpty {
                let job = queue.removeFirst()
                let started = ContinuousClock.now
                if job.cancelled.withLock({ $0 }) {
                    complete(job, .failure(TranslationEngineError.timeout))
                    continue
                }
                if job.waitDeadline <= started {
                    complete(job, .failure(TranslationEngineError.queueTimeout))
                    continue
                }
                job.waitTimer.cancel()
                let work = job.work
                let id = job.id
                let execution = Execution(
                    deadline: job.executionLimit.map { started + $0 } ?? job.waitDeadline,
                    cancelled: job.cancelled)
                // 切段和语言识别是同步 CPU 工作；保留队列 actor 来即时处理取消和到期。
                let task = Task.detached(priority: Task.currentPriority) { [unload] in
                    let result: Result<LLMTranslation, any Error>
                    do {
                        try execution.check()
                        let value = try await work(execution)
                        result = .success(value)
                    } catch is CancellationError {
                        result = .failure(TranslationEngineError.timeout)
                    } catch {
                        result = .failure(error)
                    }
                    if (try? execution.check()) == nil { await unload() }
                    await self.finish(id: id, result: result)
                }
                let timer = Task {
                    do { try await ContinuousClock().sleep(until: execution.deadline) } catch { return }
                    cancelActive(id: id, error: .timeout)
                }
                active = Active(job: job, execution: execution, task: task, timer: timer)
                break
            }
        }
        updateGauges()
        scheduleIdle()
    }

    private func finish(id: UUID, result: Result<LLMTranslation, any Error>) {
        guard let running = active, running.job.id == id else { return }
        running.timer.cancel()
        if !running.replied {
            let live = (try? running.execution.check()) != nil
            complete(running.job, live ? result : .failure(TranslationEngineError.timeout))
        }
        active = nil
        pump()
    }

    @discardableResult
    private func cancelWaiting(id: UUID, error: TranslationEngineError) -> Bool {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return false }
        complete(queue.remove(at: index), .failure(error))
        pump()
        return true
    }

    private func cancelRequest(id: UUID) {
        if !cancelWaiting(id: id, error: .timeout) { cancelActive(id: id, error: .timeout) }
    }

    private func cancelActive(id: UUID, error: TranslationEngineError) {
        guard let running = active, running.job.id == id, !running.replied else { return }
        running.job.cancelled.withLock { $0 = true }
        active?.replied = true
        running.timer.cancel()
        running.task.cancel()
        complete(running.job, .failure(error))
        // 回复可先返回；直到作业和清理完成才由 finish 交还执行槽。
    }

    private func complete(_ job: Job, _ result: Result<LLMTranslation, any Error>) {
        job.waitTimer.cancel()
        job.reply.resume(with: result)
        guard job.counted else { return }
        Task {
            switch result {
            case .success: await stats.recordCompleted()
            case .failure(let error):
                if (error as? TranslationEngineError)?.httpStatus == 429 {
                    await stats.recordRejected()
                } else {
                    await stats.recordFailed()
                }
            }
        }
    }

    private func updateGauges() {
        let running = active?.job.counted == true ? 1 : 0
        let queued = queue.filter(\.counted).count
        guard running != counts.running || queued != counts.queued else { return }
        counts = (running, queued)
        Task { await stats.setLLMGauges(running: running, queued: queued) }
    }

    private func scheduleIdle() {
        guard active == nil, queue.isEmpty, idle == nil else { return }
        let delay = unloadOnDrain ? Duration.zero : idleDelay
        unloadOnDrain = false
        idle = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            if !Task.isCancelled, active == nil, queue.isEmpty {
                idle = nil
                await unload()
            }
        }
    }
}
