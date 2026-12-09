import Foundation
import Testing

@MainActor
struct LLMMTTests {
    @Test func systemTargetUsesPreferredLanguageAndChineseScript() {
        #expect(LLMLanguage.systemTarget(["en-GB", "zh-Hans"])?.code == "EN-GB")
        #expect(LLMLanguage.systemTarget(["zh-TW"])?.name == "Traditional Chinese")
        #expect(LLMLanguage.systemTarget(["zh-Hans-HK"])?.name == "Simplified Chinese")
        #expect(LLMLanguage.systemTarget(["th-TH"])?.code == "TH")
        #expect(LLMLanguage.systemTarget(["xx", "ja-JP"])?.code == "JA")
        #expect(LLMLanguage.systemTarget(["xx"]) == nil)
    }

    @Test func formatsAreRebuiltFromOriginalAndValidationChecksMarkers() async throws {
        let source = " \t# Intro\r\n<a title=\"a > b\">Render %s for {{name}} now</a>\r\n%%\r\n"
            + "- [x] Read [this page](https://example.test/a_(b)) or ``a`b``\r\n"
            + "```swift\r\nprint(\"Do not translate this\")\r\n```\r\n\t🙂 42"
        let target = try #require(LLMLanguage(code: "ZH"))
        let document = try LLMPipeline.plan(source, explicitSource: "EN", target: target)
        let result = try await LLMPipeline.translate(
            [document], target: target, rules: LLMRules().compiled(), includeDiagnostics: true
        ) { command in
            let body = command.prompt.components(separatedBy: "\n\n").last ?? ""
            return LLMWorkerReply(text: "译 \(body)", stop: .end)
        }
        let expected = " \t# 译 Intro\r\n<a title=\"a > b\">译 Render %s for {{name}} now</a>\r\n%%\r\n"
            + "- [x] 译 Read [this page](https://example.test/a_(b)) or ``a`b``\r\n"
            + "```swift\r\nprint(\"Do not translate this\")\r\n```\r\n\t🙂 42"
        #expect(result.results.map(\.text) == [expected])
        #expect(result.diagnostics.count == 3)
        let segment = try #require(segment("Show %s and {{name}} here"))
        #expect(segment.restore("显示 ⟦0⟧ 和 ⟦1⟧。") == "显示 %s 和 {{name}}。")
        #expect(segment.restore("显示 ⟦1⟧ 和 ⟦0⟧。") == "显示 {{name}} 和 %s。")
        let positional = try #require(self.segment("Show %s and %d here"))
        #expect(positional.restore("显示 ⟦1⟧ 和 ⟦0⟧。") == nil)
        #expect(segment.restore("显示 ⟦0⟧。") == nil)
        #expect(segment.restore("显示 ⟦0⟧ 和 ⟦1⟧。\n说明") == nil)
        #expect(segment.restore("<div>⟦0⟧、⟦1⟧</div>") == nil)
    }

    @Test func rulesMatchOnlyThisParagraphAndReportActualInjection() async throws {
        var rules = LLMRules()
        rules.globalEnabled = true
        rules.globalPrompt = "Use Unity menu names."
        rules.glossary = [
            .init(expression: "BlendShape", translation: "$1 混合形状"),
            .init(expression: "Shape", translation: "冲突项"),
            .init(expression: #"(?i)phys\s*bone"#, translation: "物理骨骼", isRegex: true),
            .init(expression: "設定", translation: "配置", languages: .init(source: "JA", target: "ZH-HANS")),
            .init(expression: "only in context", translation: "上下文不得匹配"),
        ]
        rules.conditions = [.init(name: "组件", pattern: #"(?i)parent\s+constraint"#, prompt: "Unity component.")]
        let target = try #require(LLMLanguage(code: "ZH"))
        let body = try #require(segment("設定 BlendShape plus BlendShape and Phys Bone, Parent Constraint."))
        let prompt = LLMPipeline.buildPrompt(
            body, source: "JA", target: target, neighbor: "only in context", rules: try rules.compiled())
        #expect(prompt.text.contains("简体中文"))
        #expect(prompt.text.contains("BlendShape 翻译成 $1 混合形状"))
        #expect(prompt.text.components(separatedBy: "BlendShape 翻译成").count == 2)
        #expect(prompt.hints.first(where: { $0.label == "术语 · BlendShape" })?.ranges.count == 2)
        #expect(prompt.text.contains("Phys Bone 翻译成 物理骨骼"))
        #expect(prompt.text.contains("設定 翻译成 配置"))
        #expect(prompt.text.contains("Unity component."))
        #expect(!prompt.text.contains("冲突项"))
        #expect(!prompt.text.contains("上下文不得匹配"))
        let other = LLMPipeline.buildPrompt(body, source: nil, target: target, neighbor: nil, rules: try rules.compiled())
        #expect(!other.text.contains("設定 翻译成 配置"))

        rules.globalPrompt = String(repeating: "g", count: 1000)
        rules.conditions[0].prompt = String(repeating: "c", count: 1000)
        let budgeted = LLMPipeline.buildPrompt(body, source: "JA", target: target, neighbor: nil, rules: try rules.compiled())
        #expect(budgeted.hints.first(where: { $0.id == "global" })?.included == false)
        #expect(budgeted.text.hasSuffix(body.masked))
    }

    @Test(arguments: ["a|", "^$", #"\s*"#, #"(a+)+"#, #"a.*a.*"#, #"a\1"#, #"a{1,1000}"#])
    func unsafeOrEmptyPatternsAreRejected(pattern: String) {
        #expect(throws: LLMRules.Issue.self) {
            try LLMRules.compile(.init(name: "样例", pattern: pattern, prompt: "提示"))
        }
    }

    @Test func onlyConfirmedChineseChangesScriptLocally() throws {
        let zh = try #require(LLMLanguage(code: "ZH"))
        let qualified = try LLMPipeline.plan("開啟 <code>繁體</code> 設定", explicitSource: "ZH-HANT", target: zh)
        #expect(!qualified.needsModel)
        #expect(try LLMPipeline.plan("設定", explicitSource: nil, target: zh).needsModel)
        #expect(try LLMPipeline.plan("中文", explicitSource: "ZH-HANS", target: zh).needsModel)
        #expect(try LLMPipeline.plan("%%\n🙂 %s <code>設定</code>", explicitSource: nil, target: zh).needsModel == false)
    }

    @Test func v2AndFreeKeepWireContractAndUseSeparatePolicy() async throws {
        try await withHarness { store, llm, router, _, _ in
            try store.update {
                $0.authEnabled = true
                $0.apiKey = "fixture"
                $0.enabledLanguages = ["EN"]
                $0.defaultTargetCode = "EN"
                $0.forceDefaultTarget = true
            }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }

            let body = #"{"text":["This is English, and it has several words.","%%","設定"],"target_lang":"AUTO"}"#
            let denied = await post(router, body, path: "/v2/translate", authenticated: false)
            #expect(denied.status == 401)
            let response = await post(router, body, path: "/v2/translate")
            #expect(response.status == 200)
            let json = try decode(response)
            let rows = try #require(json["translations"] as? [[String: String]])
            #expect(rows.compactMap { $0["text"] } == ["译：This is English, and it has several words.", "%%", "译：設定"])
            #expect(rows.allSatisfy { $0.keys.sorted() == ["detected_source_language", "text"] })

            let free = try decode(await post(router, #"{"text":"Music","source_lang":"EN","target_lang":"FR"}"#))
            #expect(free["target_lang"] as? String == "FR")
            #expect(free["method"] as? String == "Free")
            #expect(free["alternatives"] is NSNull)
            let v1 = try decode(await post(router, #"{"text":"打开檔案","source_lang":"ZH","target_lang":"ZH"}"#,
                                         path: "/v1/translate"))
            #expect(v1["data"] as? String == "打开档案")
            #expect(v1["method"] as? String == "Pro")

            let form = await post(router, "text=Hello&text=World&source_lang=EN&target_lang=ZH", path: "/v2/translate",
                                  contentType: "application/x-www-form-urlencoded")
            #expect(form.status == 200)
            #expect(await post(router, #"{"text":[""],"target_lang":"JA"}"#, path: "/v2/translate").status == 400)
            #expect(await post(router, #"{"text":"Hello","target_lang":"WRONG"}"#).status == 400)
        }
    }

    @Test func preparationAndSwitchKeepAppleAndDrainCapturedLLMRequests() async throws {
        try await withHarness { store, llm, router, fake, stats in
            try store.update { $0.defaultTargetCode = "ZH" }
            let initial = try #require(store.settings.defaultTargetCode)
            await fake.setPreparing(true)
            llm.select(.llm)
            #expect(llm.selected == .llm && llm.actual == .apple)
            let body = #"{"text":"Hello world","source_lang":"EN","target_lang":"ZH"}"#
            #expect(try decode(await post(router, body))["data"] as? String == "Apple:Hello world")
            llm.pause()
            #expect(llm.phase == .paused && llm.actual == .apple)
            await fake.setPreparing(false)
            llm.resume()
            try await eventually { llm.actual == .llm }

            var rules = LLMRules()
            rules.globalEnabled = true
            rules.globalPrompt = "first settings snapshot"
            try llm.saveRules(rules)
            await fake.setGenerating(true)
            let inFlight = Task { await post(router, body) }
            try await eventually { await stats.snapshot().running == 1 }
            let queued = Task { await post(router, body) }
            try await eventually { await stats.snapshot().queued == 1 }
            rules.globalPrompt = "second settings snapshot"
            try llm.saveRules(rules)
            llm.select(.apple)
            #expect(try decode(await post(router, body))["data"] as? String == "Apple:Hello world")
            #expect(store.settings.defaultTargetCode == initial)
            await fake.setGenerating(false)
            #expect(try decode(await inFlight.value)["data"] as? String == "译：Hello world")
            #expect(try decode(await queued.value)["data"] as? String == "译：Hello world")
            let prompts = await fake.prompts
            #expect(prompts.count == 2 && prompts.allSatisfy { $0.contains("first settings snapshot") })
            #expect(llm.rules.globalPrompt == "second settings snapshot")
        }
    }

    @Test func malformedModelResultFailsWholeBatchAfterOneRetry() async throws {
        try await withHarness { _, llm, router, fake, _ in
            await fake.setFailing(true)
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            let response = await post(
                router, #"{"text":["%%","Show %s before continuing"],"target_lang":"ZH"}"#, path: "/v2/translate")
            #expect(response.status == 503)
            #expect(try decode(response)["translations"] == nil)
            #expect(await fake.greedy == [true, false])
        }
    }

    @Test func queueFullAndDeadlineUseTheExistingRetryResponse() async throws {
        try await withHarness(queueLimit: 1) { store, llm, router, fake, stats in
            try store.update { $0.timeoutSeconds = 1 }
            llm.select(.llm)
            try await eventually { llm.actual == .llm }
            await fake.setGenerating(true)
            let body = #"{"text":"Hello world","source_lang":"EN","target_lang":"ZH"}"#
            let inFlight = Task { await post(router, body) }
            try await eventually { await stats.snapshot().running == 1 }
            let queued = Task { await post(router, body) }
            try await eventually { await stats.snapshot().queued == 1 }

            let full = await post(router, body)
            #expect(full.status == 429)
            #expect(full.headers["Retry-After"] == "1")
            queued.cancel()
            #expect(await queued.value.status == 429)
            let timeout = await inFlight.value
            #expect(timeout.status == 429)
            #expect(timeout.headers["Retry-After"] == "1")
            await fake.setGenerating(false)
            #expect(await post(router, body).status == 200)
        }
    }

    @Test func workerDeliversShortFramesWithoutClosingItsPipe() async throws {
        let scriptedWorker = URL.temporaryDirectory.appending(path: "llm-worker-fixture-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scriptedWorker) }
        let script = """
            #!/bin/sh
            while IFS= read -r request; do
                printf '%s' '{"stop":"end",'
                printf '%s\\n' '"text":"reply"}'
            done
            """
        try Data(script.utf8).write(to: scriptedWorker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptedWorker.path)
        let client = LLMWorkerClient(executable: scriptedWorker, model: URL.temporaryDirectory)
        let queue = LLMQueue(stats: ServerStats(), generate: client.generate, unload: client.unload)
        do {
            for _ in 0..<2 {
                let output = try await queue.submit(deadline: .now + .seconds(2)) {
                    let model = try await client.generate(.init(prompt: "fixture", maxTokens: 4, greedy: true))
                    return LLMTranslation(results: [.init(text: model.text, detectedSourceCode: "EN")])
                }
                #expect(output.results.map(\.text) == ["reply"])
            }
            await client.unload()
        } catch {
            await client.unload()
            throw error
        }
    }

    @Test func modelStagingRejectsWrongDigestAndInstallsVerifiedFilesAtomically() async throws {
        let root = URL.temporaryDirectory.appending(path: "LLMMT-model-\(UUID())")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = LLMModelStore(root: root, assets: [
            .init(name: "config.json", bytes: 3,
                  sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        ])
        let staged = model.staging.appending(path: "config.json")
        try fm.createDirectory(at: model.staging, withIntermediateDirectories: true)
        try Data("xyz".utf8).write(to: staged)
        await #expect(throws: LLMModelStore.Failure.self) { try await model.prepare { _ in } }
        #expect(!fm.fileExists(atPath: model.installed.path))
        #expect(!fm.fileExists(atPath: staged.path))
        try Data("abc".utf8).write(to: staged)
        #expect(try await model.prepare { _ in } == model.installed)
        #expect(!fm.fileExists(atPath: model.staging.path))
        #expect(try await model.prepare { _ in } == model.installed)
        try model.remove()
        #expect(!fm.fileExists(atPath: model.installed.path))
    }

    private func segment(_ text: String) -> LLMFormat.Segment? {
        LLMFormat.split(text).compactMap { if case .text(let segment) = $0 { segment } else { nil } }.first
    }

    private func eventually(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func withHarness(
        queueLimit: Int = 256,
        _ test: @MainActor (SettingsStore, LLMController, Router, FakeWorker, ServerStats) async throws -> Void
    ) async throws {
        let suite = "in.ckyl.applemtdeeplx.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        let stats = ServerStats()
        let fake = FakeWorker()
        let llm = LLMController(stats: stats, defaults: defaults,
                                prepare: { _ in try await fake.prepare() },
                                makeQueue: { _ in LLMQueue(stats: stats, queueLimit: queueLimit, generate: fake.translate) },
                                languages: { ["zh-Hans-CN", "en-US"] })
        llm.restoreSelection()
        let handler = DeepLXHandler(store: store, llm: llm) { texts, _, _ in
            texts.map { TranslationResult(text: "Apple:\($0)", detectedSourceCode: "EN") }
        }
        let router = Router(handler: handler, authGuard: AuthGuard())
        #expect(llm.actual == .apple)
        #expect(await fake.preparations == 0)
        try await test(store, llm, router, fake, stats)
        llm.select(.apple)
    }

    private func post(
        _ router: Router, _ text: String, path: String = "/translate", authenticated: Bool = true,
        contentType: String = "application/json"
    ) async -> HTTPResponse {
        var headers = ["content-type": contentType]
        if authenticated { headers["authorization"] = "Bearer fixture" }
        return await router.handle(HTTPRequest(method: "POST", path: path, query: [:], headers: headers, body: Data(text.utf8)))
    }

    private func decode(_ response: HTTPResponse) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
}

private actor FakeWorker {
    var preparations = 0
    var prompts: [String] = []
    var greedy: [Bool] = []
    private var preparing = false
    private var generating = false
    private var failing = false

    func setPreparing(_ value: Bool) { preparing = value }
    func setGenerating(_ value: Bool) { generating = value }
    func setFailing(_ value: Bool) { failing = value }

    func prepare() async throws -> URL {
        preparations += 1
        while preparing { try await Task.sleep(for: .milliseconds(2)) }
        return URL.temporaryDirectory
    }

    func translate(_ request: LLMWorkerRequest) async throws -> LLMWorkerReply {
        if request.prompt.hasSuffix("Good morning.") { return LLMWorkerReply(text: "早上好。", stop: .end) }
        prompts.append(request.prompt)
        greedy.append(request.greedy)
        while generating { try await Task.sleep(for: .milliseconds(2)) }
        if failing { return LLMWorkerReply(text: "漏掉占位符", stop: .end) }
        let body = request.prompt.components(separatedBy: "\n\n").last ?? ""
        return LLMWorkerReply(text: "译：\(body)", stop: .end)
    }
}
