import Foundation
import Testing

@MainActor
struct TranslationFlowTests {
    private let german = "Das ist ein deutscher Satz. Er enthält mehrere Wörter für die Spracherkennung."

    @Test func sameLanguageRespectsToggleAndDefaultTarget() async throws {
        try await withRouter({ $0.defaultTargetCode = "DE" }) { store, router, engine in
            let input = #"{"text":"Hello world","source_lang":"EN","target_lang":"EN-US"}"#
            let direct = try await payload(router, input)
            #expect(direct["data"] as? String == "Hello world")
            #expect(direct["source_lang"] as? String == "EN")
            #expect(direct["target_lang"] as? String == "EN-US")
            let initialCalls = await engine.calls
            #expect(initialCalls.isEmpty)

            try store.update { $0.passthroughSameLanguage = false }
            let fallback = try await payload(router, input, path: "/v1/translate")
            #expect(fallback["data"] as? String == "译：Hello world")
            #expect(fallback["target_lang"] as? String == "DE")
            #expect(fallback["method"] as? String == "Pro")

            try store.update { $0.defaultTargetCode = nil }
            let rejected = await post(router, input)
            #expect(rejected.status == 400)
            let calls = await engine.calls
            #expect(calls == [
                .init(texts: ["Hello world"], source: "EN", target: "DE"),
                .init(texts: ["Hello world"], source: "EN", target: "EN-US")
            ])
        }
    }

    @Test func forcedLanguagePriorityIsPreserved() async throws {
        try await withRouter({
            $0.defaultSourceCode = "EN"
            $0.forceDefaultSource = true
            $0.defaultTargetCode = "EN"
            $0.forceDefaultTarget = true
        }) { _, router, engine in
            let same = try await payload(router, #"{"text":"Hello","source_lang":"DE","target_lang":"EN-US"}"#)
            #expect(same["data"] as? String == "Hello")
            #expect(same["source_lang"] as? String == "EN")
            #expect(same["target_lang"] as? String == "EN")

            let different = try await payload(router, #"{"text":"Hello","source_lang":"DE","target_lang":"FR"}"#)
            #expect(different["target_lang"] as? String == "FR")
            let calls = await engine.calls
            #expect(calls == [.init(texts: ["Hello"], source: "EN", target: "FR")])
        }
    }

    @Test func fallbackSourceDoesNotTriggerSameLanguagePassthrough() async throws {
        #expect(SourceLanguageDetector.detect(german) == "DE")
        try await withRouter({
            $0.enabledLanguages = ["EN"]
            $0.autoTargetRules = [AutoTargetRule(languages: ["EN"], allowAutoDetect: false, targetCode: "EN")]
        }) { _, router, engine in
            let explicitTarget = await post(router, #"{"text":"\#(german)","target_lang":"EN"}"#)
            #expect(explicitTarget.status == 400)
            let autoTarget = await post(router, #"{"text":"\#(german)","target_lang":"AUTO"}"#)
            #expect(autoTarget.status == 400)

            let english = "This sentence is written in English."
            let detected = try await payload(router, #"{"text":"\#(english)","target_lang":"EN"}"#)
            #expect(detected["data"] as? String == english)
            #expect(detected["source_lang"] as? String == "EN")

            let nonText = try await payload(router, #"{"text":"123 !","target_lang":"AUTO"}"#)
            #expect(nonText["data"] as? String == "123 !")
            #expect(nonText["target_lang"] as? String == "EN")
            let calls = await engine.calls
            #expect(calls == [.init(texts: [german], source: "EN", target: "EN")])
        }
    }

    @Test func configuredFallbackStillSupportsTargetResolutionAndAForcedSourceCanPassThrough() async throws {
        try await withRouter({
            $0.enabledLanguages = ["EN", "FR"]
            $0.defaultSourceCode = "EN"
            $0.defaultTargetCode = "FR"
            $0.autoTargetRules = [AutoTargetRule(languages: ["EN"], allowAutoDetect: false, targetCode: "FR")]
        }) { store, router, engine in
            let input = #"{"text":"\#(german)","target_lang":"EN"}"#
            let fallback = try await payload(router, input)
            #expect(fallback["target_lang"] as? String == "FR")
            let autoTarget = try await payload(router, #"{"text":"\#(german)","target_lang":"AUTO"}"#)
            #expect(autoTarget["target_lang"] as? String == "FR")

            try store.update { $0.forceDefaultSource = true }
            let forced = try await payload(router, input)
            #expect(forced["data"] as? String == german)
            #expect(forced["target_lang"] as? String == "EN")
            let calls = await engine.calls
            let expected = TranslationProbe.Call(texts: [german], source: "EN", target: "FR")
            #expect(calls == [expected, expected])
        }
    }

    @Test func autoPrefersCrossLanguageAndFallsBackToFirstSameLanguage() async throws {
        try await withRouter({
            $0.autoTargetRules = ["EN-GB", "EN-US", "EN", "FR", "DE"].map { AutoTargetRule(mode: .any, targetCode: $0) }
        }) { store, router, engine in
            let input = #"{"text":"Hello world","source_lang":"EN","target_lang":"AUTO"}"#
            let translated = try await payload(router, input)
            #expect(translated["target_lang"] as? String == "FR")

            try store.update { $0.autoTargetRules.removeLast(2) }
            let direct = try await payload(router, input)
            #expect(direct["data"] as? String == "Hello world")
            #expect(direct["target_lang"] as? String == "EN-US")

            try store.update { $0.passthroughSameLanguage = false }
            let rejected = await post(router, input)
            #expect(rejected.status == 400)
            let calls = await engine.calls
            #expect(calls == [.init(texts: ["Hello world"], source: "EN", target: "FR")])
        }
    }

    @Test func chineseTargetsControlBothDirectionsEvenWithGenericSourceCode() async throws {
        try await withRouter({ $0.defaultTargetCode = "DE" }) { store, router, engine in
            let mixed = #"{"text":"這個网页同时有繁體和简体 123\n🙂","source_lang":"ZH","target_lang":"ZH"}"#
            let unchanged = try await payload(router, mixed)
            #expect(unchanged["data"] as? String == "這個网页同时有繁體和简体 123\n🙂")

            try store.update { $0.convertChineseScript = true }
            let simplified = try await payload(router, mixed)
            #expect(simplified["data"] as? String == "这个网页同时有繁体和简体 123\n🙂")
            #expect(simplified["source_lang"] as? String == "ZH")

            try store.update { $0.passthroughSameLanguage = false }
            let alias = try await payload(
                router, #"{"text":"繁體中文","source_lang":"ZH","target_lang":"ZH-HANS"}"#)
            #expect(alias["data"] as? String == "繁体中文")
            #expect(alias["target_lang"] as? String == "ZH-HANS")

            let traditional = try await payload(router, #"{"text":"简繁汉字","target_lang":"ZH-HANT"}"#)
            #expect(traditional["data"] as? String == "簡繁漢字")
            #expect(traditional["target_lang"] as? String == "ZH-HANT")
            let calls = await engine.calls
            #expect(calls.isEmpty)
        }
    }

    @Test func autoPicksChineseConversionAheadOfLaterCrossLanguageRule() async throws {
        try await withRouter({
            $0.passthroughSameLanguage = false
            $0.autoTargetRules = ["ZH-HANT", "EN"].map { AutoTargetRule(mode: .any, targetCode: $0) }
        }) { store, router, engine in
            let input = #"{"text":"简繁汉字","source_lang":"ZH","target_lang":"auto"}"#
            let translated = try await payload(router, input)
            #expect(translated["target_lang"] as? String == "EN")

            try store.update { $0.convertChineseScript = true }
            let converted = try await payload(router, input)
            #expect(converted["data"] as? String == "簡繁漢字")
            #expect(converted["target_lang"] as? String == "ZH-HANT")
            let calls = await engine.calls
            #expect(calls == [.init(texts: ["简繁汉字"], source: "ZH", target: "EN")])
        }
    }

    @Test func unicodeNonTextUsesDefaultSourceAndKeepsOriginalContent() async throws {
        try await withRouter({
            $0.defaultSourceCode = "JA"
            $0.passthroughSameLanguage = false
        }) { _, router, engine in
            let inputs = [" 👩‍💻1️⃣🇨🇳 ", "１２۳−٫５％，Ⅳ½", "\t\n  ", "\u{0301}"]
            let body = try JSONSerialization.data(withJSONObject: ["text": inputs, "target_lang": "DE"])
            let result = try await payload(router, String(decoding: body, as: UTF8.self), path: "/v2/translate")
            let items = try #require(result["translations"] as? [[String: String]])
            #expect(items.compactMap { $0["text"] } == inputs)
            #expect(items.compactMap { $0["detected_source_language"] } == Array(repeating: "JA", count: inputs.count))
            let calls = await engine.calls
            #expect(calls.isEmpty)
        }
    }

    @Test(arguments: [false, true]) func mixedV2BatchOnlyTranslatesText(form: Bool) async throws {
        try await withRouter { _, router, engine in
            let first = "This is an English sentence."
            let second = "Please leave item number 2 here."
            let contentType = form ? "application/x-www-form-urlencoded" : "application/json"
            let body: String
            if form {
                let fields = "text=%2B12&text=This+is+an+English+sentence.&text=+%21+"
                body = fields + "&text=Please+leave+item+number+2+here.&target_lang=DE"
            } else {
                let data = try JSONSerialization.data(
                    withJSONObject: ["text": ["+12", first, " ! ", second], "target_lang": "DE"])
                body = String(decoding: data, as: UTF8.self)
            }
            let result = try await payload(router, body, path: "/v2/translate", contentType: contentType)
            let items = try #require(result["translations"] as? [[String: String]])
            #expect(items.compactMap { $0["text"] } == ["+12", "译：\(first)", " ! ", "译：\(second)"])
            #expect(items.compactMap { $0["detected_source_language"] } == ["EN", "EN", "EN", "EN"])
            let calls = await engine.calls
            #expect(calls == [.init(texts: [first, second], source: "EN", target: "DE")])
        }
    }

    @Test func passthroughPreservesAuthenticationAndInputValidation() async throws {
        try await withRouter { store, router, engine in
            let numeric = #"{"text":"123","target_lang":"EN"}"#
            try store.update {
                $0.authEnabled = true
                $0.apiKey = "local-test-key"
            }
            let denied = await post(router, numeric)
            #expect(denied.status == 401)
            try store.update {
                $0.authEnabled = false
                $0.enabledLanguages = ["EN"]
            }
            let invalid: [(path: String, body: String, status: Int)] = [
                ("/translate", #"{"text":"123","source_lang":"XX","target_lang":"EN"}"#, 400),
                ("/translate", #"{"text":"123","target_lang":"DE"}"#, 400),
                ("/translate", #"{"text":123,"target_lang":"EN"}"#, 400),
                ("/translate", #"{"text":"123"}"#, 400),
                ("/translate", #"{"text":"","target_lang":"EN"}"#, 404),
                ("/v2/translate", #"{"text":["123",""],"target_lang":"EN"}"#, 400)
            ]
            for test in invalid {
                let response = await post(router, test.body, path: test.path)
                #expect(response.status == test.status)
            }
            let calls = await engine.calls
            #expect(calls.isEmpty)
        }
    }

    @Test func legacySettingsKeepValuesAndNewSettingsPersist() throws {
        let json = """
            {"serviceEnabled":true,"port":12345,"autoSelectPort":false,"launchAtLogin":false,
             "maxConcurrency":3,"timeoutSeconds":12,"authEnabled":true,"apiKey":"fixture-key","allowLAN":false,
             "enabledLanguages":["EN","DE"],"defaultSourceCode":"EN","defaultTargetCode":"DE",
             "forceDefaultTarget":true,"autoTargetRules":[]}
            """
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(AppSettings.self, from: Data(json.utf8))
        #expect(legacy == AppSettings(
            serviceEnabled: true, port: 12345, autoSelectPort: false, maxConcurrency: 3, timeoutSeconds: 12,
            authEnabled: true, apiKey: "fixture-key", enabledLanguages: ["EN", "DE"],
            defaultSourceCode: "EN", defaultTargetCode: "DE", forceDefaultTarget: true))

        var changed = legacy
        changed.passthroughSameLanguage = false
        changed.convertChineseScript = true
        #expect(legacy.serverEquals(changed))
        let reloaded = try decoder.decode(AppSettings.self, from: JSONEncoder().encode(changed))
        #expect(reloaded == changed)
    }

    private func withRouter(
        _ configure: (inout AppSettings) -> Void = { _ in },
        run: @MainActor (SettingsStore, Router, TranslationProbe) async throws -> Void
    ) async throws {
        let suiteName = "in.ckyl.applemtdeeplx.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SettingsStore(defaults: defaults)
        try store.update(configure)
        let engine = TranslationProbe()
        let handler = DeepLXHandler(store: store) { texts, source, target in
            try await engine.translate(texts, source: source, target: target)
        }
        try await run(store, Router(handler: handler, authGuard: AuthGuard(store: store)), engine)
    }

    private func post(
        _ router: Router, _ body: String, path: String = "/translate", contentType: String = "application/json"
    ) async -> HTTPResponse {
        await router.handle(HTTPRequest(
            method: "POST", path: path, query: [:], headers: ["content-type": contentType], body: Data(body.utf8)))
    }

    private func payload(
        _ router: Router, _ body: String, path: String = "/translate", contentType: String = "application/json"
    ) async throws -> [String: Any] {
        let result = await post(router, body, path: path, contentType: contentType)
        #expect(result.status == 200)
        return try #require(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
    }
}

private actor TranslationProbe {
    struct Call: Equatable {
        let texts: [String]
        let source: String
        let target: String
    }

    private(set) var calls: [Call] = []

    func translate(_ texts: [String], source: Locale.Language, target: Locale.Language) throws -> [TranslationResult] {
        let sourceCode = LanguageCodes.deeplCode(for: source)
        calls.append(Call(texts: texts, source: sourceCode, target: LanguageCodes.deeplCode(for: target)))
        guard source.minimalIdentifier != target.minimalIdentifier else {
            throw TranslationEngineError.unsupportedPair(message: "unsupported language pair")
        }
        return texts.map { TranslationResult(text: "译：\($0)", detectedSourceCode: sourceCode) }
    }
}
