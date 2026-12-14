import Foundation

struct LLMParagraphDiagnostic: Identifiable, Equatable, Sendable {
    enum Route: String, Sendable {
        case model = "模型翻译"
        case preserved = "原样保护"
        case chineseScript = "本地简繁转换"
    }

    struct Hint: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let content: String
        let ranges: [NSRange]
        let included: Bool
    }

    let id: Int
    let original: String
    let source: LLMSource
    var route: Route
    var hints: [Hint] = []
    var skippedMatching = false
    var prompt: String?
}

struct LLMTranslation: Sendable {
    let results: [TranslationResult]
    var diagnostics: [LLMParagraphDiagnostic] = []
    var inputTokens = 0
    var outputTokens = 0
    var truncated = false
}

enum LLMPipeline {
    typealias Generate = @Sendable (LLMWorkerRequest) async throws -> LLMWorkerReply

    struct Document: Sendable {
        let pieces: [Piece]
        let sourceCode: String

        enum Piece: Sendable {
            case verbatim(String)
            case converted(String, LLMParagraphDiagnostic)
            case translate(LLMFormat.Segment, LLMParagraphDiagnostic, neighbor: String?)
        }

        var needsModel: Bool {
            pieces.contains { if case .translate = $0 { true } else { false } }
        }
    }

    static func plan(
        _ text: String, explicitSource: String?, target: LLMLanguage, terms: [LLMRules.Compiled.Term] = [],
        checkCancellation: () throws -> Void = {}
    ) throws -> Document {
        let chunks = try LLMFormat.split(text, checkCancellation: checkCancellation)
        var pieces: [Document.Piece] = []
        var detected: [String: Int] = [:]
        var priorText: String?
        var paragraph = 0

        for piece in chunks {
            try checkCancellation()
            switch piece {
            case .verbatim(let literal):
                pieces.append(.verbatim(literal))
            case .text(let segment):
                let source = LLMSource.infer(segment.matchText, explicit: explicitSource)
                if let code = source.code {
                    detected[code, default: 0] += segment.matchText.utf16.count
                }
                if let code = source.code, let inputScript = ChineseScript(languageCode: code),
                   let outputScript = ChineseScript(languageCode: target.code) {
                    let locked = segment.protecting(terms, source: code, target: target.code)
                    let converted = try locked.segment.converted(to: outputScript)
                    if inputScript != outputScript || (explicitSource == "ZH" && converted.changedProse) {
                        pieces.append(.converted(converted.text, LLMParagraphDiagnostic(
                            id: paragraph, original: segment.original, source: source, route: .chineseScript, hints: locked.hints)))
                        priorText = segment.matchText
                        paragraph += 1
                        continue
                    }
                }
                pieces.append(.translate(segment, LLMParagraphDiagnostic(
                    id: paragraph, original: segment.original, source: source, route: .model),
                    neighbor: priorText))
                priorText = segment.matchText
                paragraph += 1
            }
        }

        let dominant = detected.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.first?.key
        return Document(
            pieces: pieces, sourceCode: dominant ?? LLMSource.infer("", explicit: explicitSource).responseCode)
    }

    static func translate(
        _ documents: [Document],
        target: LLMLanguage,
        rules: LLMRules.Compiled,
        includeDiagnostics: Bool,
        modelSource: LLMLanguage? = nil,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() },
        onPiece: TextSink? = nil,
        generate: Generate
    ) async throws -> LLMTranslation {
        var results: [TranslationResult] = []
        var diagnostics: [LLMParagraphDiagnostic] = []
        var inputTokens = 0, outputTokens = 0
        for document in documents {
            try checkCancellation()
            var text = ""
            var buffered = ""
            for piece in document.pieces {
                try checkCancellation()
                let local: String
                switch piece {
                case .verbatim(let literal):
                    local = literal
                case .converted(let converted, let diagnostic):
                    local = converted
                    if includeDiagnostics { diagnostics.append(diagnostic) }
                case .translate(let segment, var diagnostic, let neighbor):
                    let locked = segment.protecting(rules.terms, source: diagnostic.source.code, target: target.code)
                    if !locked.hints.isEmpty && !LLMFormat.containsLetter(locked.segment.matchText) {
                        local = locked.segment.localOutput
                        diagnostic.route = .preserved
                        diagnostic.hints = locked.hints
                        if includeDiagnostics { diagnostics.append(diagnostic) }
                        break
                    }
                    if !buffered.isEmpty {
                        try await onPiece?(buffered)
                        buffered = ""
                    }
                    var prompt = try buildPrompt(
                        segment, source: diagnostic.source.code, target: target, neighbor: neighbor, rules: rules, locked: locked,
                        modelSource: modelSource, checkCancellation: checkCancellation)
                    var budget = LLMRules.optionalPromptBytes
                    var translation: String?
                    var attempt = 0
                    while attempt < 2 {
                        try checkCancellation()
                        let result = try await generate(.init(
                            prompt: prompt.text, maxTokens: 1024, greedy: attempt == 0))
                        try checkCancellation()
                        inputTokens += result.inputTokens ?? 0
                        outputTokens += result.outputTokens ?? 0
                        switch result.stop {
                        case .inputTooLong:
                            guard prompt.hints.contains(where: \.included) else {
                                throw TranslationEngineError.engineFailure(message: "LLMMT paragraph exceeds the model input limit")
                            }
                            budget = budget > 128 ? budget / 2 : 0
                            prompt = try buildPrompt(
                                segment, source: diagnostic.source.code, target: target, neighbor: neighbor, rules: rules, locked: locked,
                                optionalBudget: budget, modelSource: modelSource, checkCancellation: checkCancellation)
                            continue
                        case .end:
                            translation = locked.segment.restore(result.text)
                        case .failure, .limit:
                            break
                        }
                        if translation != nil { break }
                        attempt += 1
                    }
                    guard let translation else {
                        throw TranslationEngineError.engineFailure(message: "LLMMT returned an incomplete or invalid translation")
                    }
                    text += translation
                    try await onPiece?(translation)
                    if includeDiagnostics {
                        diagnostic.hints = locked.hints + prompt.hints
                        diagnostic.skippedMatching = prompt.skippedMatching
                        diagnostic.prompt = prompt.text
                        diagnostics.append(diagnostic)
                    }
                    continue
                }
                text += local
                // 连续换行、代码和纯保护片段按约 8 KiB 合并，正文仍在校验通过后立即发送。
                if let onPiece {
                    buffered += local
                    if buffered.utf8.count >= 8192 {
                        var remainder = buffered[...]
                        while remainder.utf8.count >= 8192 {
                            try checkCancellation()
                            var end = remainder.utf8.index(remainder.startIndex, offsetBy: 8192)
                            while String.Index(end, within: remainder) == nil {
                                remainder.utf8.formIndex(after: &end)
                            }
                            try await onPiece(String(remainder[..<end]))
                            remainder = remainder[end...]
                        }
                        buffered = String(remainder)
                    }
                }
            }
            if !buffered.isEmpty { try await onPiece?(buffered) }
            results.append(TranslationResult(text: text, detectedSourceCode: document.sourceCode))
        }
        return LLMTranslation(results: results, diagnostics: diagnostics, inputTokens: inputTokens, outputTokens: outputTokens)
    }

    struct Prompt: Sendable {
        let text: String
        let hints: [LLMParagraphDiagnostic.Hint]
        let skippedMatching: Bool
    }

    static func instruction(for target: LLMLanguage, source: LLMLanguage? = nil) -> String {
        let simplifiedSource = source.map { "（源语言：\($0.name)）" } ?? ""
        let traditionalSource = source.map { "（來源語言：\($0.name)）" } ?? ""
        let englishSource = source.map { " from \($0.name)" } ?? ""
        switch ChineseScript(languageCode: target.code) {
        case .simplified: return "将以下文本\(simplifiedSource)翻译为简体中文，注意只需要输出翻译后的结果，不要额外解释："
        case .traditional: return "將以下文本\(traditionalSource)翻譯為繁體中文，注意只需要輸出翻譯後的結果，不要額外解釋："
        case nil: return "Translate the following text\(englishSource) into \(target.name). Note that you should only output the translated result without any additional explanation:"
        }
    }

    static func buildPrompt(
        _ segment: LLMFormat.Segment,
        source: String?,
        target: LLMLanguage,
        neighbor: String?,
        rules: LLMRules.Compiled,
        locked: (segment: LLMFormat.Segment, hints: [LLMParagraphDiagnostic.Hint])? = nil,
        optionalBudget: Int = LLMRules.optionalPromptBytes,
        modelSource: LLMLanguage? = nil,
        checkCancellation: () throws -> Void = {}
    ) throws -> Prompt {
        struct Candidate {
            let id: String
            let label: String
            let text: String
            var ranges: [NSRange] = []
        }

        let protected = locked ?? segment.protecting(rules.terms, source: source, target: target.code)
        let chinese = ChineseScript(languageCode: target.code) != nil
        var fixed = chinese ? "只翻译末尾的待译正文，不翻译背景与说明。" : "Translate only the source passage at the end, not the context or notes."
        if !protected.segment.protected.isEmpty {
            fixed += chinese
                ? " 原样保留每个 ⟦数字⟧ 标记，各出现一次；保持标记对应的格式和参数。"
                : " Preserve every ⟦number⟧ marker exactly once. Retain the structure and parameters."
        }

        // 原样保护会隐藏主语和宾语。参考未遮蔽的可译正文可帮助模型辨别周围词义。
        let prior = neighbor?.trimmingCharacters(in: .whitespacesAndNewlines).suffix(120)
        var background = prior.map(String.init) ?? ""
        if !protected.hints.isEmpty, segment.matchText.utf8.count <= 768 {
            if !background.isEmpty { background += "\n" }
            background += segment.matchText
        }
        let context = background.isEmpty ? nil : Candidate(id: "context", label: "参考上下文", text: background)
        let global = rules.global.isEmpty
            ? nil : Candidate(id: "global", label: "全局提示词", text: rules.global)
        let style = rules.style.isEmpty ? nil : Candidate(id: "style", label: "翻译风格", text: rules.style)
        let extra = rules.extra.isEmpty ? nil : Candidate(id: "extra", label: "本次要求", text: rules.extra)
        var conditions: [Candidate] = []
        var terms: [Candidate] = []
        let search = segment.matchText
        let skippedMatching = search.utf16.count > LLMRules.maxMatchLength
            && (!rules.conditions.isEmpty || !rules.terms.isEmpty)
        if !skippedMatching {
            let whole = NSRange(search.startIndex..., in: search)
            for entry in rules.conditions where entry.rule.languages.includes(source: source, target: target.code) {
                try checkCancellation()
                let hits = entry.regex.matches(in: search, range: whole).map(\.range)
                guard !hits.isEmpty else { continue }
                conditions.append(Candidate(
                    id: entry.rule.id.uuidString, label: entry.rule.name, text: entry.rule.prompt, ranges: hits))
            }

            let matchText = search as NSString
            var excluded = IndexSet()
            for hit in protected.hints.flatMap(\.ranges) {
                excluded.insert(integersIn: hit.location..<NSMaxRange(hit))
            }
            for entry in rules.terms where entry.rule.preserve != true && entry.rule.languages.includesGlossary(source: source, target: target.code) {
                try checkCancellation()
                let hits = entry.regex.matches(in: search, range: whole).map(\.range)
                    .filter { !excluded.intersects(integersIn: $0.location..<NSMaxRange($0)) }
                guard !hits.isEmpty else { continue }
                var seen: Set<String> = []
                let surfaces = hits.compactMap { range -> String? in
                    let surface = matchText.substring(with: range)
                    return seen.insert(surface).inserted ? surface : nil
                }
                let sourceTerms = surfaces.joined(separator: chinese ? "、" : ", ")
                terms.append(Candidate(
                    id: entry.rule.id.uuidString, label: "术语 · \(entry.rule.expression)",
                    text: chinese ? "\(sourceTerms) 翻译成 \(entry.rule.translation)"
                        : "\(sourceTerms) \(surfaces.count == 1 ? "translates" : "translate") to \(entry.rule.translation)",
                    ranges: hits))
            }
        }

        var remaining = optionalBudget
        var included: [String: String] = [:]
        // 预算分配与实际注入顺序独立。
        let candidates = terms + conditions + [extra, style, global, context].compactMap { $0 }
        for candidate in candidates {
            let value = neutralizeModelControls(candidate.text)
            let cost = value.utf8.count + 32
            if cost <= remaining {
                remaining -= cost
                included[candidate.id] = value
            }
        }
        let ordered = [context, style, global, extra].compactMap { $0 } + conditions + terms
        if !included.isEmpty {
            fixed += chinese ? " 优先遵守指定的目标语种和格式。"
                : " Follow the target language and formatting requirements first."
        }
        var sections: [String] = included.isEmpty && protected.segment.protected.isEmpty ? [] : [fixed]
        if let value = included["context"] {
            sections.append((chinese ? "〖背景信息〗\n" : "Background information:\n") + value)
        }
        if let value = included["style"] {
            sections.append((chinese ? "翻译风格：\n" : "Translation style:\n") + value)
        }
        if let value = included["global"] {
            sections.append((chinese ? "译文要求：\n" : "Translation requirements:\n") + value)
        }
        if let value = included["extra"] {
            sections.append((chinese ? "本次要求：\n" : "Additional instructions:\n") + value)
        }
        let activeConditions = conditions.compactMap { included[$0.id] }
        if !activeConditions.isEmpty {
            sections.append((chinese ? "本段要求：\n" : "Requirements for this passage:\n") + activeConditions.joined(separator: "\n"))
        }
        let activeTerms = terms.compactMap { included[$0.id] }
        if !activeTerms.isEmpty {
            sections.append((chinese ? "参考下面的翻译：\n" : "Reference the following translations:\n") + activeTerms.joined(separator: "\n"))
        }
        if rules.generic {
            let from = modelSource.map { " from \($0.name)" } ?? ""
            sections.append("Translate the passage below\(from) into \(target.name). Return only the translation, with no commentary or quotes.")
        } else {
            sections.append(instruction(for: target, source: modelSource))
        }
        sections.append(protected.segment.masked)
        return Prompt(text: sections.joined(separator: "\n\n"), hints: ordered.map {
            LLMParagraphDiagnostic.Hint(
                id: $0.id, label: $0.label, content: included[$0.id] ?? $0.text, ranges: $0.ranges,
                included: included[$0.id] != nil)
        }, skippedMatching: skippedMatching)
    }

    private static func neutralizeModelControls(_ text: String) -> String {
        text.replacingOccurrences(of: "<｜hy_", with: "＜｜hy_")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
    }
}
