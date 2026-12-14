import Foundation
import os

/// DeepLX 协议适配层：解析校验 → 原样返回、转换或调度翻译 → 组装响应。
///
/// 错误语义对齐 DeepLX v1.2.1：
/// - 400：target_lang/source_lang 非法（响应附合法码列表）
/// - 401：鉴权失败
/// - 404：text 为空
/// - 429：队列满 / 请求超时（附 Retry-After）
/// - 503：语言包未安装 / 引擎内部错误
final class DeepLXHandler: Sendable {
    typealias Translate = @Sendable ([String], Locale.Language, Locale.Language) async throws -> [TranslationResult]

    private let logger = Logger(subsystem: "in.ckyl.applemtdeeplx", category: "DeepLX")
    let store: SettingsStore
    private let translate: Translate
    let llm: LLMController?
    private let applePreview: AppleMTPreview

    convenience init(scheduler: TranslationScheduler, store: SettingsStore, llm: LLMController) {
        self.init(store: store, llm: llm) { texts, source, target in
            try await scheduler.translate(texts: texts, source: source, target: target)
        }
    }

    init(
        store: SettingsStore, llm: LLMController? = nil,
        applePreview: AppleMTPreview = .init(), translate: @escaping Translate
    ) {
        self.store = store
        self.llm = llm
        self.translate = translate
        self.applePreview = applePreview
    }

    // MARK: - 端点入口

    func rootInfo() -> HTTPResponse {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return .jsonEncoded(RootInfoResponse(
            name: "AppleMTDeepLX",
            version: version,
            message: "DeepLX-compatible translation API backed by Apple Translation",
            endpoints: ["POST /translate", "POST /v1/translate", "POST /v2/translate"]))
    }

    /// DeepLX free / v1 端点（单文本）。
    func handleFreeTranslate(
        _ request: HTTPRequest, authGuard: AuthGuard, method: String, monitor: Router.StartDisconnectMonitoring?
    ) async -> HTTPResponse {
        let snapshot = await snapshot()
        defer { release(snapshot) }
        if let denied = authGuard.authorize(request, settings: snapshot.settings) { return denied }

        guard let dto = try? JSONDecoder().decode(FreeTranslateRequest.self, from: request.body) else {
            return errorResponse(400, "invalid request body")
        }
        let text = dto.text ?? ""
        if text.isEmpty {
            return errorResponse(404, "Translation text is empty")
        }

        return await translateAndRespond(
            texts: [text], sourceLang: dto.source_lang, targetLang: dto.target_lang, snapshot: snapshot, monitor: monitor
        ) { results, targetEcho in
            let result = results[0]
            return FreeTranslateResponse(
                code: 200,
                data: result.text,
                id: Self.requestID(),
                method: method,
                source_lang: result.detectedSourceCode,
                target_lang: targetEcho)
        }
    }

    /// DeepL 官方 v2 端点（文本数组，JSON 或 form-urlencoded）。
    func handleV2Translate(
        _ request: HTTPRequest, authGuard: AuthGuard, monitor: Router.StartDisconnectMonitoring?
    ) async -> HTTPResponse {
        let snapshot = await snapshot()
        defer { release(snapshot) }
        if let denied = authGuard.authorize(request, settings: snapshot.settings) { return denied }

        guard let dto = decodeV2Body(request) else {
            return errorResponse(400, "invalid request body")
        }
        if dto.text.isEmpty {
            return errorResponse(404, "Translation text is empty")
        }
        if dto.text.contains(where: { $0.isEmpty }) {
            return errorResponse(400, "text entries must not be empty")
        }

        return await translateAndRespond(
            texts: dto.text, sourceLang: dto.source_lang, targetLang: dto.target_lang, snapshot: snapshot, monitor: monitor
        ) { results, _ in
            V2TranslateResponse(translations: results.map {
                V2TranslationItem(detected_source_language: $0.detectedSourceCode, text: $0.text)
            })
        }
    }

    // MARK: - 核心流程

    private struct RequestSnapshot: Sendable {
        let settings: AppSettings
        var llm: LLMRequestContext?
    }

    struct InvalidRequest: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func snapshot() async -> RequestSnapshot {
        await MainActor.run {
            RequestSnapshot(settings: store.settings, llm: llm?.acquire())
        }
    }

    private func release(_ snapshot: RequestSnapshot) {
        if let context = snapshot.llm, let llm { Task { @MainActor in llm.release(context.model.id) } }
    }

    struct TestOutput: Sendable {
        let engine: TranslationBackend
        let target: String
        let translation: LLMTranslation
    }

    /// 本机设置页沿用实际引擎与语言决策；AppleMT 试译使用独占会话。
    func testTranslation(text: String, source: String?, target: String?, draft: LLMRules? = nil) async throws -> TestOutput {
        try Task.checkCancellation()
        guard !text.isEmpty else { throw InvalidRequest(message: "请输入待译文本。") }
        var snapshot = await snapshot()
        defer { release(snapshot) }
        if let draft {
            guard let model = snapshot.llm?.model else { throw InvalidRequest(message: "请先准备好 LLMMT 模型。") }
            snapshot.llm?.rules = try draft.compiled()
            snapshot.llm?.rules.generic = model.generic
        }
        let (translation, echo) = try await runTranslation(
            texts: [text], sourceLang: source, targetLang: target, snapshot: snapshot, includeDiagnostics: true)
        try Task.checkCancellation()
        return TestOutput(engine: snapshot.llm == nil ? .apple : .llm, target: echo, translation: translation)
    }

    private func translateAndRespond<Payload: Encodable>(
        texts: [String],
        sourceLang: String?,
        targetLang: String?,
        snapshot: RequestSnapshot,
        monitor: Router.StartDisconnectMonitoring?,
        buildPayload: ([TranslationResult], _ targetEcho: String) -> Payload
    ) async -> HTTPResponse {
        do {
            let (translation, targetEcho) = try await runTranslation(
                texts: texts, sourceLang: sourceLang, targetLang: targetLang, snapshot: snapshot, monitor: monitor)
            return .jsonEncoded(buildPayload(translation.results, targetEcho))
        } catch let invalid as InvalidRequest {
            return errorResponse(400, invalid.message)
        } catch let engineError as TranslationEngineError {
            logger.warning("翻译请求失败（\(engineError.httpStatus)）：\(engineError.userMessage, privacy: .public)")
            return errorResponse(engineError.httpStatus, engineError.userMessage)
        } catch {
            logger.error("翻译请求异常：\(error.localizedDescription, privacy: .public)")
            return errorResponse(503, "translation failed: \(error.localizedDescription)")
        }
    }

    private func runTranslation(
        texts: [String], sourceLang: String?, targetLang: String?, snapshot: RequestSnapshot,
        includeDiagnostics: Bool = false, monitor: Router.StartDisconnectMonitoring? = nil
    ) async throws -> (LLMTranslation, String) {
        if let context = snapshot.llm {
            return try await runLLM(
                texts: texts, sourceLang: sourceLang, targetLang: targetLang, context: context,
                includeDiagnostics: includeDiagnostics, monitor: monitor)
        }
        return try await runAppleMT(
            texts: texts, sourceLang: sourceLang, targetLang: targetLang, settings: snapshot.settings,
            isPreview: includeDiagnostics)
    }

    private func runAppleMT(
        texts: [String], sourceLang: String?, targetLang: String?, settings: AppSettings, isPreview: Bool
    ) async throws -> (LLMTranslation, String) {
        let policy = LanguagePolicy(settings: settings)

        // 非文字项绕过检测与翻译，结果按原始下标回填。
        let textIndices = texts.indices.filter { Self.containsLetter(texts[$0]) }
        let languageTexts = textIndices.map { texts[$0] }
        let source: SourceDescriptor
        switch resolveSourceLocale(sourceLang: sourceLang, texts: languageTexts, policy: policy) {
        case .success(let descriptor):
            source = descriptor
        case .failure(let message):
            throw InvalidRequest(message: message)
        }

        let targetLocale: Locale.Language
        let targetEcho: String
        switch resolveTargetLocale(
            targetLang: targetLang, source: source, rawSource: sourceLang,
            policy: policy, rules: settings.autoTargetRules) {
        case .success(let resolvedLocale, let resolvedEcho):
            targetLocale = resolvedLocale
            targetEcho = resolvedEcho
        case .failure(let message):
            throw InvalidRequest(message: message)
        }

        let sourceCode = LanguageCodes.deeplCode(for: source.locale)
        var results = texts.map { TranslationResult(text: $0, detectedSourceCode: sourceCode) }
        if let script = policy.chineseScriptConversion(source: source.locale, targetCode: targetEcho) {
            for index in textIndices {
                results[index] = TranslationResult(
                    text: try script.convert(texts[index]), detectedSourceCode: sourceCode)
            }
        } else if !languageTexts.isEmpty,
                  !source.canUseSameLanguageTarget(targetLocale, policy: policy) {
            let translated = if isPreview {
                try await applePreview.translate(
                    texts: languageTexts, source: source.locale, target: targetLocale, timeoutSeconds: settings.timeoutSeconds)
            } else {
                try await translate(languageTexts, source.locale, targetLocale)
            }
            for (index, result) in zip(textIndices, translated) {
                results[index] = result
            }
        }
        return (LLMTranslation(results: results), targetEcho)
    }

    func runLLM(
        texts: [String], sourceLang: String?, targetLang: String?, context: LLMRequestContext,
        includeDiagnostics: Bool, monitor: Router.StartDisconnectMonitoring?,
        allowCache: Bool = true, onPiece: TextSink? = nil
    ) async throws -> (LLMTranslation, String) {
        guard LanguageCodes.isValidSourceCode(sourceLang) else {
            throw InvalidRequest(message: "unsupported source_lang \"\(sourceLang ?? "")\"; \(LanguageCodes.validCodesMessage)")
        }
        let normalizedSource = sourceLang?.trimmingCharacters(in: .whitespaces).uppercased()
        let source = normalizedSource == "AUTO" || normalizedSource == "" ? nil : normalizedSource
        let normalizedTarget = targetLang?.trimmingCharacters(in: .whitespaces).uppercased()
        let target: LLMLanguage
        if let code = normalizedTarget, !code.isEmpty, code != "AUTO" {
            guard LanguageCodes.isValidTargetCode(code), let language = LLMLanguage(code: code) else {
                throw InvalidRequest(message: "unsupported target_lang \"\(targetLang ?? code)\"; \(LanguageCodes.validCodesMessage)")
            }
            target = language
        } else {
            guard let language = LLMLanguage.systemTarget(context.preferredLanguages) else {
                throw InvalidRequest(message: "LLMMT does not support the system languages; specify target_lang")
            }
            target = language
        }

        try await monitor?()
        let modelSource = context.passExplicitSource ? source.flatMap(LLMLanguage.init(code:)) : nil
        let work: @Sendable () async throws -> LLMTranslation = {
            try await context.queue.submit(timing: context.timing, counted: !includeDiagnostics) { execution in
                let documents = try texts.map {
                    try LLMPipeline.plan($0, explicitSource: source, target: target, terms: context.rules.terms,
                                         checkCancellation: execution.check)
                }
                return try await LLMPipeline.translate(
                    documents, target: target, rules: context.rules, includeDiagnostics: includeDiagnostics,
                    modelSource: modelSource, checkCancellation: execution.check, onPiece: onPiece
                ) { request in
                    var directed = request
                    directed.directory = context.directory
                    return try await context.queue.generate(directed, execution)
                }
            }
        }
        if allowCache, !includeDiagnostics, let cache = context.cache {
            let key = LLMCache.Key(generation: context.generation, model: context.model.id + "@" + context.model.revision,
                                   source: source, target: target.code, texts: texts.map { Data($0.utf8) })
            return (try await cache.resolve(key, timing: context.timing, work: work), target.code)
        }
        return (try await work(), target.code)
    }

    private static func containsLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
            default: false
            }
        }
    }

    // MARK: - 语言策略解析

    /// 源语言解析结果：失败时携带 400 错误文案。
    private enum SourceResolution {
        case success(SourceDescriptor)
        case failure(String)
    }

    /// 源语言的有效值及其来源，供直出和 AUTO 规则分别判断。
    private struct SourceDescriptor: Sendable {
        enum Origin: String, Sendable {
            case explicit = "显式指定"
            case forced = "强制默认"
            case detected = "自动检测"
            case fallback = "服务器回退"
            case nonTextDefault = "非文字回填"
        }

        let locale: Locale.Language
        let code: String
        let origin: Origin

        /// 含文字时要求已确定的源语言；纯非文字项可保留原有的目标选择。
        func canUseSameLanguageTarget(_ target: Locale.Language, policy: LanguagePolicy) -> Bool {
            origin != .fallback && policy.shouldPassThrough(source: locale, target: target)
        }

        var resolutionLog: String { "\(origin.rawValue) \(code)" }
    }

    /// 目标语言解析结果：成功时携带实际生效的语言与回填码。
    private enum TargetResolution {
        case success(locale: Locale.Language, echo: String)
        case failure(String)
    }

    /// 解析源语言：强制默认 → 显式指定（校验启用）→ 自动检测（不可用时回退默认输入）。
    private func resolveSourceLocale(
        sourceLang: String?, texts: [String], policy: LanguagePolicy
    ) -> SourceResolution {
        // 强制使用默认输入语言：跳过检测与请求码
        if policy.forceDefaultSource, let forced = policy.defaultSource, let code = policy.defaultSourceCode {
            logger.notice("强制使用默认输入语言 \(code, privacy: .public)")
            return .success(SourceDescriptor(locale: forced, code: code, origin: .forced))
        }

        // 显式指定（非空且非 auto）
        if let sourceLang, !sourceLang.isEmpty,
           sourceLang.trimmingCharacters(in: .whitespaces).uppercased() != "AUTO" {
            guard LanguageCodes.isValidSourceCode(sourceLang) else {
                return .failure("unsupported source_lang \"\(sourceLang)\"; \(LanguageCodes.validCodesMessage)")
            }
            guard policy.isEnabled(sourceLang) else {
                return .failure("source_lang \"\(sourceLang.uppercased())\" is disabled by server configuration")
            }
            guard let locale = LanguageCodes.localeLanguage(forSourceCode: sourceLang) else {
                return .failure("unsupported source_lang \"\(sourceLang)\"; \(LanguageCodes.validCodesMessage)")
            }
            return .success(SourceDescriptor(
                locale: locale,
                code: sourceLang.trimmingCharacters(in: .whitespaces).uppercased(),
                origin: .explicit))
        }

        // auto / 缺省：合并有文字的条目检测主导语言。全为非文字时直接使用默认输入。
        let detectedCode = texts.isEmpty ? nil : SourceLanguageDetector.detect(texts.joined(separator: "\n"))
        if let detectedCode, policy.isEnabled(detectedCode),
           let locale = LanguageCodes.localeLanguage(forTargetCode: detectedCode) {
            return .success(SourceDescriptor(locale: locale, code: detectedCode, origin: .detected))
        }
        let fallbackOrigin: SourceDescriptor.Origin = texts.isEmpty ? .nonTextDefault : .fallback
        // 检测失败或检测出的语言不可用 → 回退默认输入语言
        if let fallback = policy.defaultSource, let code = policy.defaultSourceCode {
            if !texts.isEmpty {
                logger.notice("输入语言不可用（检测：\(detectedCode ?? "失败", privacy: .public)），回退默认输入语言 \(code, privacy: .public)")
            }
            return .success(SourceDescriptor(locale: fallback, code: code, origin: fallbackOrigin))
        }
        // 未设置默认输入语言：保持存量行为（EN）
        return .success(SourceDescriptor(
            locale: Locale.Language(identifier: "en"), code: "EN", origin: fallbackOrigin))
    }

    /// 解析目标语言：强制默认 → auto 规则池 → 缺失回退默认 → 校验显式目标。
    /// 仅当 target_lang 显式为 auto/AUTO 时进入规则池；缺失/空仍沿用默认输出语言回退。
    private func resolveTargetLocale(
        targetLang: String?, source: SourceDescriptor, rawSource: String?,
        policy: LanguagePolicy, rules: [AutoTargetRule]
    ) -> TargetResolution {
        // 强制使用默认输出语言
        if policy.forceDefaultTarget, let forced = policy.defaultTarget, let code = policy.defaultTargetCode {
            // 边界：强制后与源相同且请求显式指定了不同的合法目标时，优先尊重请求
            if forced.minimalIdentifier == source.locale.minimalIdentifier,
               let requested = targetLang,
               policy.isEnabled(requested),
               let requestedLocale = LanguageCodes.localeLanguage(forTargetCode: requested),
               requestedLocale.minimalIdentifier != source.locale.minimalIdentifier {
                logger.notice("强制默认输出与输入相同，改用请求指定的 \(requested.uppercased(), privacy: .public)")
                return .success(locale: requestedLocale, echo: requested.uppercased())
            }
            logger.notice("强制使用默认输出语言 \(code, privacy: .public)")
            return .success(locale: forced, echo: code)
        }

        // target_lang 显式为 auto/AUTO → 按规则池决定输出语言
        let normalizedTarget = targetLang?.trimmingCharacters(in: .whitespaces).uppercased()
        if normalizedTarget == "AUTO" {
            return resolveAutoTarget(source: source, rawSource: rawSource, policy: policy, rules: rules)
        }

        // 缺失/空 → 回退默认输出语言
        guard let targetLang, !targetLang.isEmpty else {
            if let fallback = policy.defaultTarget, let code = policy.defaultTargetCode {
                logger.notice("未指定输出语言，使用默认输出语言 \(code, privacy: .public)")
                return .success(locale: fallback, echo: code)
            }
            return .failure("target_lang is required")
        }

        guard let locale = LanguageCodes.localeLanguage(forTargetCode: targetLang) else {
            return .failure("unsupported target_lang \"\(targetLang)\"; \(LanguageCodes.validCodesMessage)")
        }
        guard policy.isEnabled(targetLang) else {
            return .failure("target_lang \"\(targetLang.uppercased())\" is disabled by server configuration")
        }

        // 可本地处理的同语对保留目标；其余沿用旧的同语回退。
        if locale.minimalIdentifier == source.locale.minimalIdentifier,
           !source.canUseSameLanguageTarget(locale, policy: policy),
           policy.chineseScriptConversion(source: source.locale, targetCode: targetLang) == nil,
           let fallback = policy.defaultTarget, let code = policy.defaultTargetCode,
           fallback.minimalIdentifier != source.locale.minimalIdentifier {
            logger.notice("输出与输入语言相同，改用默认输出语言 \(code, privacy: .public)")
            return .success(locale: fallback, echo: code)
        }
        return .success(locale: locale, echo: targetLang.uppercased())
    }

    /// AUTO 优先取首个命中的跨语或简繁转换目标，其次取首个可直出的同语目标。
    private func resolveAutoTarget(
        source: SourceDescriptor, rawSource: String?, policy: LanguagePolicy, rules: [AutoTargetRule]
    ) -> TargetResolution {
        let rulePool = rules.isEmpty ? AutoTargetRule.defaultRules() : rules
        let sourceBase = LanguageCodes.baseCode(of: LanguageCodes.deeplCode(for: source.locale))
        let sourceFamily = LanguageCodes.ruleFamilyKey(of: source.code)
        var passthroughTarget: (locale: Locale.Language, echo: String)?
        for rule in rulePool {
            guard let targetLocale = LanguageCodes.localeLanguage(forTargetCode: rule.targetCode),
                  policy.isEnabled(rule.targetCode) else { continue }

            let matched: Bool
            switch rule.mode {
            case .any:
                matched = true
            case .languages:
                // 检测结果仅在规则允许自动判断时参与；服务器回退仍可匹配语言条件。
                matched = (source.origin != .detected || rule.allowAutoDetect) && rule.languages.contains {
                    LanguageCodes.ruleFamilyKey(of: $0) == sourceFamily
                }
            case .pattern:
                // 直接匹配 source_lang 原始字符串（不做解析）；缺失/空不参与
                let pattern = rule.pattern.trimmingCharacters(in: .whitespaces)
                guard let raw = rawSource,
                      !raw.isEmpty,
                      let regex = try? NSRegularExpression(pattern: pattern) else {
                    matched = false
                    break
                }
                matched = regex.firstMatch(
                    in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
            }
            guard matched else { continue }

            let echo = rule.targetCode.trimmingCharacters(in: .whitespaces).uppercased()
            if LanguageCodes.baseCode(of: echo) == sourceBase,
               policy.chineseScriptConversion(source: source.locale, targetCode: echo) == nil {
                if passthroughTarget == nil, source.canUseSameLanguageTarget(targetLocale, policy: policy) {
                    passthroughTarget = (targetLocale, echo)
                }
                continue
            }
            logger.notice("target_lang=auto：源 \(source.resolutionLog, privacy: .public) → 输出 \(echo, privacy: .public)")
            return .success(locale: targetLocale, echo: echo)
        }
        if let passthroughTarget {
            return .success(locale: passthroughTarget.locale, echo: passthroughTarget.echo)
        }
        return .failure(
            "no auto language rule matched source_lang (\(source.code)); check auto language rules in settings")
    }

    // MARK: - 辅助

    /// v2 支持 JSON 与 application/x-www-form-urlencoded 两种请求体。
    private func decodeV2Body(_ request: HTTPRequest) -> V2TranslateRequest? {
        if request.contentType.contains("x-www-form-urlencoded") {
            return parseForm(request.body)
        }
        if let json = try? JSONDecoder().decode(V2TranslateRequest.self, from: request.body) {
            return json
        }
        // 未声明类型时兜底尝试 form 解析
        return parseForm(request.body)
    }

    private func parseForm(_ body: Data) -> V2TranslateRequest? {
        guard let raw = String(data: body, encoding: .utf8), !raw.isEmpty else { return nil }
        var texts: [String] = []
        var sourceLang: String?
        var targetLang: String?

        for pair in raw.split(separator: "&") {
            let keyValue = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = Self.formDecode(keyValue[0])
            let value = Self.formDecode(keyValue.count > 1 ? keyValue[1] : "")
            switch key {
            case "text": texts.append(value)
            case "source_lang": sourceLang = value
            case "target_lang": targetLang = value
            default: break
            }
        }
        // target_lang 允许缺失（由语言策略回退默认输出语言）
        guard !texts.isEmpty else { return nil }
        return V2TranslateRequest(text: texts, source_lang: sourceLang, target_lang: targetLang)
    }

    /// form-urlencoded 解码：先还原 '+' 再百分号解码。
    private static func formDecode(_ substring: Substring) -> String {
        let plusRestored = substring.replacingOccurrences(of: "+", with: " ")
        return plusRestored.removingPercentEncoding ?? plusRestored
    }

    private func errorResponse(_ status: Int, _ message: String) -> HTTPResponse {
        var extraHeaders: [String: String] = [:]
        if status == 429 {
            extraHeaders["Retry-After"] = "1"
        }
        return .jsonEncoded(
            status: status,
            DeepLXErrorResponse(code: status, message: message),
            extraHeaders: extraHeaders)
    }

    /// DeepLX 风格请求 ID：毫秒时间戳。
    private static func requestID() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
