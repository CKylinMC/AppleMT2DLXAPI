import Foundation
import Testing

@MainActor
struct TranslationPreviewTests {
    @Test func fallbackPreviewCanCancelAndRestartWhileAnHTTPRequestRuns() async throws {
        let suite = "in.ckyl.applemtdeeplx.preview.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        let stats = ServerStats()
        let llm = LLMController(stats: stats, defaults: defaults,
                                prepare: { _ in URL.temporaryDirectory },
                                makeQueue: { _ in LLMQueue(stats: stats) { _, _ in .init(stop: .failure) } })
        llm.select(.llm)
        llm.pause()
        try #require(llm.phase == .paused && llm.actual == .apple)
        let probe = PreviewProbe()
        defer { Task { await probe.releaseAll() } }
        let handler = DeepLXHandler(store: store, llm: llm, applePreview: probe.preview) { texts, _, _ in
            await probe.translate(texts, job: 0)
        }
        let router = Router(handler: handler, authGuard: AuthGuard())
        let run = TranslationTestRun()

        let previous = run.start {
            try await handler.testTranslation(text: "First preview", source: "EN", target: "FR")
        }
        let http = Task {
            await router.handle(HTTPRequest(method: "POST", path: "/translate", query: [:], headers: [:],
                                            body: Data(#"{"text":"HTTP request","source_lang":"EN","target_lang":"FR"}"#.utf8)))
        }
        try await eventually { await probe.waiting == [0, 1] }
        run.cancel()
        #expect(!run.isRunning)
        let next = run.start {
            try await handler.testTranslation(text: "Second preview", source: "EN", target: "FR")
        }
        try await eventually { await probe.cancelled == [1] }
        try await eventually { await probe.waiting == [0, 1, 2] }
        await previous.value
        #expect(run.isRunning && run.result == nil && run.error == nil)
        #expect(await probe.languagePairs == ["EN–FR", "EN–FR"])

        await probe.release(0)
        let response = await http.value
        let body = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let text = body["data"] as? String
        #expect(response.status == 200)
        #expect(text == "HTTP:HTTP request")

        await probe.release(2)
        await next.value
        #expect(run.result?.engine == .apple)
        #expect(run.result?.translation.results.map(\.text) == ["Preview:Second preview"])
        #expect(await probe.cancelled == [1])
    }

    @Test func cancelledRunCannotOverwriteItsReplacementEvenIfOldWorkReturns() async throws {
        let probe = PreviewProbe()
        defer { Task { await probe.releaseAll() } }
        let run = TranslationTestRun()
        let previous = run.start {
            let results = await probe.translate(["Old result"], job: 1)
            return .init(engine: .apple, target: "FR", translation: .init(results: results))
        }
        try await eventually { await probe.waiting == [1] }
        run.cancel()
        let next = run.start {
            let results = await probe.translate(["New result"], job: 2)
            return .init(engine: .apple, target: "FR", translation: .init(results: results))
        }
        try await eventually { await probe.waiting == [1, 2] }
        await probe.release(1)
        await previous.value
        #expect(run.isRunning && run.result == nil && run.error == nil)
        await probe.release(2)
        await next.value
        #expect(!run.isRunning)
        #expect(run.result?.translation.results.map(\.text) == ["Preview:New result"])
    }

    @Test func previewTimeoutEndsWaitingAndCancelsOnlyItsSession() async throws {
        let probe = PreviewProbe()
        defer { Task { await probe.releaseAll() } }
        let preview = probe.preview
        do {
            _ = try await preview.translate(
                texts: ["Preview"], source: Locale.Language(identifier: "en"),
                target: Locale.Language(identifier: "fr"), timeoutSeconds: 0.4)
            Issue.record("The held preview should reach its deadline.")
        } catch TranslationEngineError.timeout {
            try await eventually { await probe.cancelled == [1] }
            #expect(await probe.waiting == [1])
        }
    }

    private func eventually(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor PreviewProbe {
    private(set) var languagePairs: [String] = []
    private(set) var cancelled: [Int] = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var finished = false
    var waiting: Set<Int> { Set(waiters.keys) }

    nonisolated var preview: AppleMTPreview {
        AppleMTPreview { source, target in await self.open(source: source, target: target) }
    }

    private func open(source: Locale.Language, target: Locale.Language) -> AppleMTPreview.Session {
        languagePairs.append("\(LanguageCodes.deeplCode(for: source))–\(LanguageCodes.deeplCode(for: target))")
        let job = languagePairs.count
        return .init(translate: { texts in
            await self.translate(texts, job: job)
        }, cancel: {
            Task { await self.recordCancellation(job) }
        })
    }

    func translate(_ texts: [String], job: Int) async -> [TranslationResult] {
        // 模拟框架收到取消后仍需要异步收尾；测试自行决定何时返回。
        if !finished { await withCheckedContinuation { waiters[job] = $0 } }
        let prefix = job == 0 ? "HTTP:" : "Preview:"
        return texts.map { .init(text: prefix + $0, detectedSourceCode: "EN") }
    }

    func release(_ job: Int) { waiters.removeValue(forKey: job)?.resume() }

    func releaseAll() {
        finished = true
        for waiter in waiters.values { waiter.resume() }
        waiters.removeAll()
    }

    private func recordCancellation(_ job: Int) { cancelled.append(job) }
}
