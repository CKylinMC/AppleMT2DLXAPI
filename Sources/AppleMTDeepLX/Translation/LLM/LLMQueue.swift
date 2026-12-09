import Foundation

/// 单并发 FIFO。每个作业用同一个单调时钟截止时间覆盖排队、载入、所有段及重试。
actor LLMQueue {
    typealias Work = @Sendable () async throws -> LLMTranslation

    private struct Job {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let counted: Bool
        let work: Work
        let reply: CheckedContinuation<LLMTranslation, any Error>
        let expiry: Task<Void, Never>
    }

    private struct Active {
        let id: UUID
        var job: Job?
        let task: Task<Void, Never>
    }

    private let stats: ServerStats
    private let queueLimit: Int
    private let idleDelay: Duration
    private(set) var counts = (running: 0, queued: 0)
    private var queue: [Job] = []
    private var active: Active?
    private var idle: Task<Void, Never>?
    private var unloadOnDrain = false

    nonisolated let generate: LLMPipeline.Generate
    private let unload: @Sendable () async -> Void

    init(
        stats: ServerStats, queueLimit: Int = 256, idleDelay: Duration = .seconds(30),
        generate: @escaping LLMPipeline.Generate, unload: @escaping @Sendable () async -> Void = {}
    ) {
        self.stats = stats
        self.queueLimit = queueLimit
        self.idleDelay = idleDelay
        self.generate = generate
        self.unload = unload
    }

    func submit(
        deadline: ContinuousClock.Instant, counted: Bool = true, work: @escaping Work
    ) async throws -> LLMTranslation {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                if Task.isCancelled || deadline <= .now {
                    reply.resume(throwing: TranslationEngineError.timeout)
                    return
                }
                if queue.count >= queueLimit {
                    reply.resume(throwing: TranslationEngineError.queueFull)
                    if counted { Task { await stats.recordRejected() } }
                    return
                }
                let expiry = Task {
                    do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                    cancel(id: id, error: .timeout)
                }
                queue.append(Job(id: id, deadline: deadline, counted: counted,
                                 work: work, reply: reply, expiry: expiry))
                idle?.cancel()
                idle = nil
                pump()
            }
        } onCancel: {
            Task { await self.cancel(id: id, error: .timeout) }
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
        if let id = active?.id { cancel(id: id, error: .queueFlushed) }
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
    func drainAndUnload() async {
        if let task = active?.task { await task.value }
        await unload()
    }

    private func pump() {
        if active == nil {
            while !queue.isEmpty {
                let job = queue.removeFirst()
                if job.deadline <= .now {
                    complete(job, .failure(TranslationEngineError.timeout))
                    continue
                }
                let work = job.work
                let id = job.id
                let task = Task {
                    do {
                        let value = try await work()
                        finish(id: id, result: .success(value))
                    } catch {
                        finish(id: id, result: .failure(error))
                    }
                }
                active = Active(id: id, job: job, task: task)
                break
            }
        }
        updateGauges()
        scheduleIdle()
    }

    private func finish(id: UUID, result: Result<LLMTranslation, any Error>) {
        guard active?.id == id else { return }
        if let job = active?.job {
            complete(job, job.deadline <= .now ? .failure(TranslationEngineError.timeout) : result)
        }
        active = nil
        pump()
    }

    private func cancel(id: UUID, error: TranslationEngineError) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            complete(queue.remove(at: index), .failure(error))
            pump()
        } else if active?.id == id, let job = active?.job {
            active?.job = nil
            active?.task.cancel()
            complete(job, .failure(error))
            // 直到实际推理停止或旧任务返回才释放槽位。
            updateGauges()
        }
    }

    private func complete(_ job: Job, _ result: Result<LLMTranslation, any Error>) {
        job.expiry.cancel()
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
        let running = active?.job?.counted == true ? 1 : 0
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
