import Foundation
import Observation

enum TranslationBackend: String, Sendable, CaseIterable, Identifiable {
    case apple = "AppleMT"
    case llm = "LLMMT"

    var id: Self { self }
}

struct LLMRequestContext: Sendable {
    let queue: LLMQueue
    let rules: LLMRules.Compiled
    let preferredLanguages: [String]
    let passExplicitSource: Bool
    let timing: LLMQueue.Timing
}

/// 唯一的引擎切换状态机。只有实际引擎为 LLMMT 时才发放请求快照。
@MainActor
@Observable
final class LLMController {
    enum Phase: Equatable {
        case inactive, checking, downloading(received: Int64, total: Int64), verifying
        case testing, ready, paused, failed(String), removing, removed

        var isPreparing: Bool {
            switch self {
            case .checking, .downloading, .verifying, .testing: true
            default: false
            }
        }
    }

    typealias Prepare = @Sendable (@escaping @Sendable (LLMModelStore.Progress) -> Void) async throws -> URL
    private static let preferenceKey = "translation.engine"
    private static let pauseKey = "translation.llm.paused"
    private static let rulesKey = "translation.llm.rules.v1"
    private static let explicitSourceKey = "translation.llm.passExplicitSource"
    private static let queueTimeoutKey = "translation.llm.queueTimeout"
    private static let executionTimeoutKey = "translation.llm.executionTimeout"
    static let timeoutRange = 1...60

    private(set) var selected: TranslationBackend
    private(set) var actual: TranslationBackend = .apple
    private(set) var phase: Phase = .inactive
    private(set) var rules = LLMRules()
    private(set) var ruleLoadIssue: String?
    var passExplicitSource: Bool {
        didSet { defaults.set(passExplicitSource, forKey: Self.explicitSourceKey) }
    }
    var queueTimeoutSeconds: Int {
        didSet { defaults.set(queueTimeoutSeconds, forKey: Self.queueTimeoutKey) }
    }
    var executionTimeoutSeconds: Int {
        didSet { defaults.set(executionTimeoutSeconds, forKey: Self.executionTimeoutKey) }
    }
    let available: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let modelStore: LLMModelStore
    @ObservationIgnored private let prepare: Prepare
    @ObservationIgnored private let makeQueue: @Sendable (URL) -> LLMQueue
    @ObservationIgnored private let languages: @Sendable () -> [String]
    @ObservationIgnored private var compiled = LLMRules.Compiled(terms: [], global: "", conditions: [])
    @ObservationIgnored private var rulesLoaded = false
    @ObservationIgnored private var queue: LLMQueue?
    @ObservationIgnored private var queuePassedSelfTest = false
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var preparingID: UUID?
    @ObservationIgnored private var leases = 0
    @ObservationIgnored private var drain: CheckedContinuation<Void, Never>?

    init(
        stats: ServerStats, defaults: UserDefaults = .standard, modelStore: LLMModelStore = .init(),
        prepare: Prepare? = nil, makeQueue: (@Sendable (URL) -> LLMQueue)? = nil,
        languages: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        #if arch(arm64)
        available = true
        #else
        available = prepare != nil && makeQueue != nil
        #endif
        self.defaults = defaults
        self.modelStore = modelStore
        self.languages = languages
        passExplicitSource = defaults.bool(forKey: Self.explicitSourceKey)
        let wait = defaults.integer(forKey: Self.queueTimeoutKey)
        let execution = defaults.integer(forKey: Self.executionTimeoutKey)
        queueTimeoutSeconds = Self.timeoutRange.contains(wait) ? wait : 10
        executionTimeoutSeconds = Self.timeoutRange.contains(execution) ? execution : 30
        self.prepare = prepare ?? { try await modelStore.prepare(progress: $0) }
        self.makeQueue = makeQueue ?? { model in
            let worker = LLMWorkerClient(
                executable: Bundle.main.bundleURL.appending(path: "Contents/Helpers/LLMMTWorker.app/Contents/MacOS/LLMMTWorker"),
                model: model)
            return LLMQueue(stats: stats, generate: worker.generate, unload: worker.unload)
        }
        selected = available
            ? defaults.string(forKey: Self.preferenceKey).flatMap(TranslationBackend.init(rawValue:)) ?? .apple
            : .apple
    }

    var systemTarget: LLMLanguage? { LLMLanguage.systemTarget(languages()) }

    func restoreSelection() {
        guard selected == .llm else { return }
        loadRules()
        if defaults.bool(forKey: Self.pauseKey) {
            phase = .paused
        } else {
            startPreparation()
        }
    }

    func select(_ engine: TranslationBackend) {
        guard selected != engine, phase != .removing, engine == .apple || available else { return }
        selected = engine
        defaults.set(engine.rawValue, forKey: Self.preferenceKey)
        defaults.removeObject(forKey: Self.pauseKey)
        if engine == .apple {
            stopPreparing()
            actual = .apple
            phase = .inactive
            unloadIfInactive()
        } else {
            loadRules()
            if queuePassedSelfTest, leases > 0 {
                actual = .llm
                phase = .ready
            } else {
                startPreparation()
            }
        }
    }

    func pause() {
        guard selected == .llm, phase.isPreparing else { return }
        stopPreparing()
        phase = .paused
        defaults.set(true, forKey: Self.pauseKey)
        unloadIfInactive()
    }

    func resume() {
        guard selected == .llm else { return }
        switch phase {
        case .paused, .removed, .failed:
            defaults.removeObject(forKey: Self.pauseKey)
            startPreparation()
        default: break
        }
    }

    func deleteModel() {
        guard selected == .llm, phase != .removing else { return }
        stopPreparing()
        queuePassedSelfTest = false
        actual = .apple
        phase = .removing
        defaults.set(true, forKey: Self.pauseKey)
        let prior = preparation
        Task {
            await prior?.value
            if leases > 0 { await withCheckedContinuation { drain = $0 } }
            await queue?.drainAndUnload()
            queue = nil
            do {
                try modelStore.remove()
                phase = .removed
            } catch {
                phase = .failed("删除模型失败：\(error.localizedDescription)")
            }
        }
    }

    func saveRules(_ value: LLMRules) throws {
        let next = try value.compiled()
        defaults.set(try JSONEncoder().encode(value), forKey: Self.rulesKey)
        rules = value
        compiled = next
        ruleLoadIssue = nil
    }

    func acquire() -> LLMRequestContext? {
        guard actual == .llm, let queue else { return nil }
        leases += 1
        return LLMRequestContext(
            queue: queue, rules: compiled, preferredLanguages: languages(),
            passExplicitSource: passExplicitSource,
            timing: .translation(wait: .seconds(queueTimeoutSeconds), execution: .seconds(executionTimeoutSeconds)))
    }

    func release() {
        leases -= 1
        if leases == 0 {
            drain?.resume()
            drain = nil
            unloadIfInactive()
        }
    }

    func clearQueue() async { await queue?.clearQueue() }
    func resetQueue() async {
        if actual == .llm || leases > 0 { await queue?.reset() }
    }

    private func startPreparation() {
        let prior = preparation
        let id = UUID()
        queuePassedSelfTest = false
        preparingID = id
        phase = .checking
        preparation = Task { [weak self, prepare, makeQueue] in
            await prior?.value
            guard let self, !Task.isCancelled else { return }
            do {
                let directory = try await prepare { [weak self] progress in
                    Task { @MainActor in self?.receive(progress, id: id) }
                }
                guard preparingID == id, !Task.isCancelled else { return }
                let session: LLMQueue
                if let queue {
                    // 超时响应可能已释放租约，但上一作业仍在等待辅助进程退出。
                    await queue.drainAndUnload()
                    guard preparingID == id, !Task.isCancelled else { return }
                    session = queue
                } else {
                    session = makeQueue(directory)
                    queue = session
                }
                phase = .testing
                _ = try await session.submit(timing: .total(.seconds(25)), counted: false) { execution in
                    let reply = try await session.generate(LLMWorkerRequest(
                        prompt: LLMPipeline.instruction(for: LLMLanguage(code: "ZH")!) + "\n\nGood morning.",
                        maxTokens: 32, greedy: true), execution)
                    guard reply.stop == .end, reply.text.contains("早") || reply.text.contains("上午") else {
                        throw TranslationEngineError.engineFailure(message: "LLMMT self-test failed")
                    }
                    return LLMTranslation(results: [])
                }
                guard preparingID == id, !Task.isCancelled else { return }
                if leases == 0 { await session.drainAndUnload() }
                guard preparingID == id, !Task.isCancelled else { return }
                queuePassedSelfTest = true
                actual = .llm
                phase = .ready
            } catch {
                guard preparingID == id, !Task.isCancelled else { return }
                if phase == .testing {
                    phase = .failed("模型自检失败。请重试；若仍失败，可删除模型后重新下载。")
                } else {
                    phase = .failed(error.localizedDescription)
                }
                unloadIfInactive()
            }
        }
    }

    private func stopPreparing() {
        preparingID = nil
        preparation?.cancel()
    }

    private func receive(_ progress: LLMModelStore.Progress, id: UUID) {
        guard preparingID == id else { return }
        switch phase {
        case .checking, .downloading, .verifying:
            switch progress {
            case .downloading(let received, let total):
                if phase != .verifying { phase = .downloading(received: received, total: total) }
            case .verifying: phase = .verifying
            }
        default: break
        }
    }

    private func unloadIfInactive() {
        if actual == .apple, leases == 0, let queue {
            Task { await queue.requestUnload() }
        }
    }

    private func loadRules() {
        guard !rulesLoaded else { return }
        rulesLoaded = true
        guard let data = defaults.data(forKey: Self.rulesKey) else { return }
        do {
            let stored = try JSONDecoder().decode(LLMRules.self, from: data)
            compiled = try stored.compiled()
            rules = stored
        } catch {
            ruleLoadIssue = "已保存的规则读取失败。保存前会保留现有数据。"
        }
    }
}
