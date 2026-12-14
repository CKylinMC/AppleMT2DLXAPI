import Foundation
import Observation

enum TranslationBackend: String, Sendable, CaseIterable, Identifiable {
    case apple = "AppleMT"
    case llm = "LLMMT"

    var id: Self { self }
}

struct LLMRequestContext: Sendable {
    let queue: LLMQueue
    var rules: LLMRules.Compiled
    let model: LocalModel
    let directory: URL
    let cache: LLMCache?
    let generation: UUID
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
    let cache = LLMCache()
    var cacheEnabled: Bool {
        didSet {
            defaults.set(cacheEnabled, forKey: "translation.llm.cache")
            if oldValue != cacheEnabled { cache.clear() }
        }
    }
    var passExplicitSource: Bool {
        didSet {
            defaults.set(passExplicitSource, forKey: Self.explicitSourceKey)
            if oldValue != passExplicitSource { cache.clear() }
        }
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
    @ObservationIgnored private let prepare: Prepare?
    private(set) var models: [LocalModel] = [.builtin]
    private(set) var defaultID = LocalModel.builtin.id
    private(set) var operation: LocalModel?
    private(set) var downloading = false
    private(set) var replacing = false
    var current: LocalModel { models.first { $0.id == defaultID } ?? .builtin }
    var installed: [LocalModel] { models.filter { isInstalled($0) } }
    var exposed: [LocalModel] {
        let checkingID = !downloading && phase.isPreparing ? operation?.id : nil
        return installed.filter { $0.verified && $0.id != blockedID && $0.id != checkingID }
    }
    private var blockedID: String?
    var busy: Bool { phase.isPreparing || phase == .removing }
    func directory(_ model: LocalModel) -> URL { model.store(in: modelStore).installed }
    func isInstalled(_ model: LocalModel) -> Bool { prepare != nil || model.store(in: modelStore).isInstalled }
    func hasPartial(_ model: LocalModel) -> Bool {
        FileManager.default.fileExists(atPath: model.store(in: modelStore).staging.path)
    }
    @ObservationIgnored private let makeQueue: @Sendable (URL) -> LLMQueue
    private let selfTestTimeout: Duration
    @ObservationIgnored private let languages: @Sendable () -> [String]
    @ObservationIgnored private var compiled = LLMRules.Compiled(terms: [], global: "", conditions: [])
    @ObservationIgnored private var rulesLoaded = false
    @ObservationIgnored private var queue: LLMQueue?
    @ObservationIgnored private var queuePassedSelfTest = false
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var preparingID: UUID?
    @ObservationIgnored private var counts: [String: Int] = [:]
    private var leases: Int { counts.values.reduce(0, +) }
    @ObservationIgnored private var drain: CheckedContinuation<Void, Never>?

    init(
        stats: ServerStats, defaults: UserDefaults = .standard, modelStore: LLMModelStore = .init(),
        prepare: Prepare? = nil, makeQueue: (@Sendable (URL) -> LLMQueue)? = nil,
        selfTestTimeout: Duration = .seconds(60),
        languages: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        #if arch(arm64)
        available = true
        #else
        available = prepare != nil && makeQueue != nil
        #endif
        self.defaults = defaults
        self.modelStore = modelStore
        self.selfTestTimeout = selfTestTimeout
        self.languages = languages
        passExplicitSource = defaults.bool(forKey: Self.explicitSourceKey)
        let wait = defaults.integer(forKey: Self.queueTimeoutKey)
        let execution = defaults.integer(forKey: Self.executionTimeoutKey)
        queueTimeoutSeconds = Self.timeoutRange.contains(wait) ? wait : 10
        executionTimeoutSeconds = Self.timeoutRange.contains(execution) ? execution : 30
        self.prepare = prepare
        cacheEnabled = defaults.object(forKey: "translation.llm.cache") as? Bool ?? true
        self.makeQueue = makeQueue ?? { model in
            let worker = LLMWorkerClient(
                executable: LLMWorkerClient.executableURL,
                model: model)
            return LLMQueue(stats: stats, generate: worker.generate, unload: worker.unload)
        }
        selected = available
            ? defaults.string(forKey: Self.preferenceKey).flatMap(TranslationBackend.init(rawValue:)) ?? .apple
            : .apple
        if let data = defaults.data(forKey: "translation.llm.models"),
           let saved = try? JSONDecoder().decode([LocalModel].self, from: data) {
            models += saved.filter { $0.id != LocalModel.builtin.id && ModelHub.validID($0.id) }
            if let first = saved.first(where: { $0.id == LocalModel.builtin.id && $0.revision == LocalModel.builtin.revision }) {
                models[0] = first
            }
        }
        if let value = defaults.string(forKey: "translation.llm.default"), models.contains(where: { $0.id == value }) {
            defaultID = value
        }
    }

    var systemTarget: LLMLanguage? { LLMLanguage.systemTarget(languages()) }

    func restoreSelection() {
        guard selected == .llm else { return }
        loadRules()
        if defaults.bool(forKey: Self.pauseKey) && hasPartial(current) && !isInstalled(current) {
            phase = .paused
        } else {
            startPreparation()
        }
    }

    func select(_ engine: TranslationBackend) {
        guard selected != engine, phase != .removing, !replacing, engine == .apple || available else { return }
        selected = engine
        defaults.set(engine.rawValue, forKey: Self.preferenceKey)
        defaults.removeObject(forKey: Self.pauseKey)
        if engine == .apple {
            stopPreparing()
            operation = nil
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
        guard selected == .llm, phase.isPreparing, !replacing else { return }
        stopPreparing()
        phase = .paused
        defaults.set(true, forKey: Self.pauseKey)
        unloadIfInactive()
    }

    func resume() {
        guard selected == .llm, !busy else { return }
        let model = operation ?? current
        startPreparation(model, download: downloading || !isInstalled(model))
    }

    func download(_ model: LocalModel) {
        guard selected == .llm, !busy else { return }
        startPreparation(model, download: true)
    }

    func cancelDownload() {
        guard !replacing, phase != .removing else { return }
        let task = preparation
        let model = operation ?? current
        let discard = downloading || (!isInstalled(model) && hasPartial(model))
        stopPreparing()
        operation = nil
        downloading = false
        defaults.removeObject(forKey: Self.pauseKey)
        phase = .removing
        Task {
            await task?.value
            do {
                if discard { try model.store(in: modelStore).removePartial() }
                phase = actual == .llm ? .ready : (isInstalled(current) ? .paused : .removed)
            } catch { phase = .failed(error.localizedDescription) }
        }
    }

    func use(_ model: LocalModel) {
        guard selected == .llm, !busy else { return }
        if defaultID != model.id {
            cache.clear()
            defaultID = model.id
            defaults.set(defaultID, forKey: "translation.llm.default")
        }
        actual = .apple
        queuePassedSelfTest = false
        startPreparation()
    }

    private func persist(_ model: LocalModel) {
        if let index = models.firstIndex(where: { $0.id == model.id }) { models[index] = model }
        else { models.append(model) }
        defaults.set(try? JSONEncoder().encode(models), forKey: "translation.llm.models")
    }

    private func block(_ model: LocalModel) async {
        blockedID = model.id
        if defaultID == model.id {
            queuePassedSelfTest = false
            actual = .apple
        }
        if counts[model.id, default: 0] > 0 { await withCheckedContinuation { drain = $0 } }
    }

    func deleteModel(_ item: LocalModel? = nil) {
        guard selected == .llm, !busy else { return }
        let model = item ?? current
        let prior = preparation
        stopPreparing()
        phase = .removing
        operation = model
        downloading = false
        Task {
            await prior?.value
            await block(model)
            defer { blockedID = nil }
            await queue?.unloadWhenIdle()
            do {
                try model.store(in: modelStore).remove()
                if model.id == defaultID { cache.clear() }
                var removed = model
                removed.verified = false
                removed.translates = false
                persist(removed)
                operation = nil
                phase = actual == .llm ? .ready : .removed
            } catch {
                phase = .failed("删除模型失败：\(error.localizedDescription)")
            }
        }
    }

    func selectStyle(_ id: String) {
        guard ruleLoadIssue == nil, rules.style.id != id else { return }
        var updated = rules
        updated.selectedStyleID = id
        do { try saveRules(updated) } catch { ruleLoadIssue = error.localizedDescription }
    }

    func saveRules(_ value: LLMRules) throws {
        let next = try value.compiled()
        defaults.set(try JSONEncoder().encode(value), forKey: Self.rulesKey)
        if value != rules { cache.clear() }
        rules = value
        compiled = next
        ruleLoadIssue = nil
    }

    func acquire(model requested: LocalModel? = nil) -> LLMRequestContext? {
        let model = requested ?? current
        guard selected == .llm, model.id != blockedID,
              requested == nil ? actual == .llm : exposed.contains(model) else { return nil }
        let queue = self.queue ?? makeQueue(directory(model))
        self.queue = queue
        counts[model.id, default: 0] += 1
        var rules = compiled
        rules.generic = model.generic
        return LLMRequestContext(
            queue: queue, rules: rules, model: model, directory: directory(model),
            cache: cacheEnabled ? cache : nil, generation: cache.generation, preferredLanguages: languages(),
            passExplicitSource: passExplicitSource,
            timing: .translation(wait: .seconds(queueTimeoutSeconds), execution: .seconds(executionTimeoutSeconds)))
    }

    func release(_ id: String? = nil) {
        let key = id ?? defaultID
        counts[key, default: 0] -= 1
        if blockedID == key && counts[key] == 0 {
            drain?.resume()
            drain = nil
        }
        if leases == 0 { unloadIfInactive() }
    }

    func clearQueue() async { await queue?.clearQueue() }
    func resetQueue() async {
        if actual == .llm || leases > 0 { await queue?.reset() }
    }

    private func startPreparation(_ item: LocalModel? = nil, download: Bool = false) {
        var model = item ?? current
        let store = model.store(in: modelStore)
        let prior = preparation
        stopPreparing()
        defaults.removeObject(forKey: Self.pauseKey)
        downloading = download
        let previous = download ? models.first { $0.id == model.id && isInstalled($0) } : nil
        if download && previous == nil {
            // 暂存目录按 revision 定位。删除后重下须先更新清单；仍有安装时保留旧记录至替换成功。
            model.verified = false
            model.translates = false
            persist(model)
        }
        operation = model
        if !download {
            queuePassedSelfTest = false
            actual = .apple
        }
        guard download || prepare != nil || store.isInstalled else {
            phase = hasPartial(model) ? .paused : .removed
            return
        }
        let id = UUID()
        preparingID = id
        phase = .checking
        preparation = Task { [weak self, prepare, makeQueue] in
            await prior?.value
            guard let self, !Task.isCancelled else { return }
            let wasReady = actual == .llm
            defer {
                if preparingID == id {
                    replacing = false
                    blockedID = nil
                    preparingID = nil
                }
            }
            do {
                let progress: @Sendable (LLMModelStore.Progress) -> Void = { [weak self] progress in
                    Task { @MainActor in self?.receive(progress, id: id) }
                }
                let path = try await prepare?(progress) ?? store.installed
                try Task.checkCancellation()
                let session = queue ?? makeQueue(path)
                queue = session
                var checked = model
                if download {
                    try await store.stage(progress: progress)
                    try Task.checkCancellation()
                    phase = .testing
                    replacing = true
                    await block(model)
                    checked.translates = try await test(model, path: store.staging, session: session)
                    // 重新下载不得以降级的能力覆盖可用翻译模型。
                    if !checked.translates && (previous?.translates == true || model.id == defaultID) {
                        throw ModelHub.Problem("未通过翻译自检，已保留原模型。")
                    }
                    try store.install()
                } else {
                    if leases == 0 { await session.drainAndUnload() }
                    try Task.checkCancellation()
                    phase = .testing
                    do {
                        checked.translates = try await test(model, path: path, session: session)
                    } catch {
                        // 只撤销本次实际复检的已安装模型。取消或暂存文件失败均保留旧记录。
                        guard preparingID == id, !Task.isCancelled else { return }
                        switch error {
                        case TranslationEngineError.queueTimeout, TranslationEngineError.queueFull:
                            let reuse = model.id == defaultID && model.verified && model.translates && isInstalled(model)
                            if reuse {
                                queuePassedSelfTest = true
                                actual = .llm
                            }
                            let reason = reuse ? "已沿用上次验证结果。" : "暂由 AppleMT 提供翻译。"
                            throw ModelHub.Problem("队列繁忙，模型自检尚未执行。\(reason)可稍后重试。")
                        case TranslationEngineError.queueFlushed: throw error
                        default: break
                        }
                        checked.verified = false
                        checked.translates = false
                        persist(checked)
                        throw error
                    }
                }
                guard preparingID == id else { return }
                checked.verified = true
                persist(checked)
                if defaultID == model.id {
                    guard checked.translates else { throw ModelHub.Problem("模型已通过文本生成验证，未通过翻译自检。") }
                    if download { cache.clear() }
                    queuePassedSelfTest = true
                    actual = .llm
                }
                phase = actual == .llm ? .ready : .removed
                downloading = false
                operation = nil
            } catch {
                guard preparingID == id else { return }
                if wasReady && download {
                    actual = .llm
                    queuePassedSelfTest = true
                }
                phase = .failed(error.localizedDescription)
                unloadIfInactive()
            }
        }
    }

    private func test(_ model: LocalModel, path: URL, session: LLMQueue) async throws -> Bool {
        let result = try await session.submit(timing: .total(selfTestTimeout), counted: false) { execution in
            let prompt = model.generic ? "Translate into Simplified Chinese. Output only the translation:\n\nGood morning."
                : LLMPipeline.instruction(for: LLMLanguage(code: "ZH")!) + "\n\nGood morning."
            let reply = try await session.generate(.init(prompt: prompt, maxTokens: 64, greedy: true, directory: path), execution)
            guard reply.stop == .end, !reply.text.isEmpty else { throw ModelHub.Problem("模型生成自检失败。") }
            return LLMTranslation(results: [.init(text: reply.text, detectedSourceCode: "EN")])
        }
        await session.unloadWhenIdle()
        let text = result.results[0].text
        return text.contains("早") || text.contains("上午")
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
