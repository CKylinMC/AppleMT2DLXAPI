import Foundation
import Observation

/// 只保存翻译结果；协议包装、鉴权和请求 ID 每次重新生成。
@MainActor @Observable
final class LLMCache {
    struct Key: Hashable, Sendable {
        let generation: UUID
        let model: String
        let source: String?
        let target: String
        let texts: [Data] // Swift String 的规范等价比较会混淆字节不同的原文。
    }

    private final class Entry {
        let key: Key
        let value: LLMTranslation
        let expiration: ContinuousClock.Instant
        let size: Int
        // 字典持有所有节点；清空时无需逐个拆链。
        weak var older: Entry?
        weak var newer: Entry?

        init(key: Key, value: LLMTranslation, expiration: ContinuousClock.Instant, size: Int) {
            self.key = key
            self.value = value
            self.expiration = expiration
            self.size = size
        }
    }

    private struct FlightKey: Hashable {
        let result: Key
        let timing: LLMQueue.Timing
    }

    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<LLMTranslation, any Error>]
    }

    private(set) var generation = UUID()
    private(set) var bytes = 0
    private(set) var count = 0
    private(set) var hits = 0
    private(set) var requests = 0
    let capacity: Int
    private let ttl: Duration
    @ObservationIgnored private var entries = [Key: Entry]()
    @ObservationIgnored private var oldest: Entry?
    @ObservationIgnored private var newest: Entry?
    @ObservationIgnored private var pending = [FlightKey: Flight]()
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(capacity: Int = 64 * 1024 * 1024, ttl: Duration = .seconds(7200)) {
        self.capacity = capacity
        self.ttl = ttl
    }

    func clear() {
        generation = UUID()
        oldest = nil
        newest = nil
        entries.removeAll()
        expiry?.cancel()
        expiry = nil
        bytes = 0
        count = 0
        hits = 0
        requests = 0
    }

    func resolve(_ key: Key, timing: LLMQueue.Timing,
                 work: @escaping @Sendable () async throws -> LLMTranslation) async throws -> LLMTranslation {
        try Task.checkCancellation()
        guard key.generation == generation else { return try await work() }
        requests += 1
        if let entry = entries[key] {
            if entry.expiration > .now {
                markUsed(entry)
                hits += 1
                return entry.value
            }
            remove(entry)
        }
        let flightKey = FlightKey(result: key, timing: timing)
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                if pending[flightKey] != nil {
                    pending[flightKey]?.waiters[waiter] = reply
                    return
                }
                let id = UUID()
                let task = Task {
                    do {
                        let value = try await work()
                        finish(flightKey, id: id, result: .success(value))
                    } catch {
                        finish(flightKey, id: id, result: .failure(error))
                    }
                }
                pending[flightKey] = Flight(id: id, task: task, waiters: [waiter: reply])
            }
        } onCancel: {
            Task { @MainActor in
                guard let reply = self.pending[flightKey]?.waiters.removeValue(forKey: waiter) else { return }
                if self.pending[flightKey]?.waiters.isEmpty == true {
                    self.pending.removeValue(forKey: flightKey)?.task.cancel()
                }
                reply.resume(throwing: TranslationEngineError.timeout)
            }
        }
    }

    private func finish(_ flightKey: FlightKey, id: UUID, result: Result<LLMTranslation, any Error>) {
        guard pending[flightKey]?.id == id, let flight = pending.removeValue(forKey: flightKey) else { return }
        for reply in flight.waiters.values { reply.resume(with: result) }
        let key = flightKey.result
        guard key.generation == generation, case .success(let value) = result else { return }
        // 不同时限的作业可能先后完成，保留首次成功的结果及到期时间。
        if let entry = entries[key] {
            if entry.expiration > .now { return }
            remove(entry)
        }
        let size = key.texts.reduce(256) { $0 + $1.count + 64 } + value.results.reduce(0) { $0 + $1.text.utf8.count }
        guard size <= capacity else { return }
        while bytes + size > capacity, let oldest { remove(oldest) }
        let entry = Entry(key: key, value: value, expiration: .now + ttl, size: size)
        entries[key] = entry
        markUsed(entry)
        bytes += size
        count = entries.count
        if expiry == nil { scheduleExpiry() }
    }

    private func markUsed(_ entry: Entry) {
        guard newest !== entry else { return }
        unlink(entry)
        entry.older = newest
        newest?.newer = entry
        newest = entry
        if oldest == nil { oldest = entry }
    }

    private func unlink(_ entry: Entry) {
        entry.older?.newer = entry.newer
        entry.newer?.older = entry.older
        if oldest === entry { oldest = entry.newer }
        if newest === entry { newest = entry.older }
        entry.older = nil
        entry.newer = nil
    }

    private func remove(_ entry: Entry) {
        unlink(entry)
        entries.removeValue(forKey: entry.key)
        bytes -= entry.size
        count = entries.count
    }

    private func scheduleExpiry() {
        guard let next = entries.values.lazy.map(\.expiration).min() else { expiry = nil; return }
        expiry = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: next) } catch { return }
            guard let self else { return }
            let now = ContinuousClock.now
            for entry in entries.values.filter({ $0.expiration <= now }) { remove(entry) }
            scheduleExpiry()
        }
    }
}
