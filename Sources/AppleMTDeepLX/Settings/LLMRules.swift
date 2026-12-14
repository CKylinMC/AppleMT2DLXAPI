import Foundation

struct LLMRules: Codable, Equatable, Sendable {
    static let maxRules = 64
    static let maxFieldBytes = 1024
    static let maxMatchLength = 4096 // UTF-16
    static let optionalPromptBytes = 2048

    var glossaryEnabled = true
    var glossary: [GlossaryRule] = []
    var globalEnabled = false
    var globalPrompt = ""
    var conditionsEnabled = true
    var conditions: [ConditionRule] = []

    // 2.0 的规则 JSON 缺省风格、保留模式和条件匹配选项。
    var styles: [TranslationStyle]?
    var selectedStyleID: String?
    var allStyles: [TranslationStyle] { TranslationStyle.presets + (styles ?? []) }
    var style: TranslationStyle { allStyles.first { $0.id == selectedStyleID } ?? TranslationStyle.presets[0] }

    struct LanguageRange: Codable, Equatable, Sendable {
        var source: String?
        var target: String?

        private static let regions = Dictionary(grouping: LanguageCodes.validTargetCodes.filter { code in
            Locale.Language(identifier: code).region != nil
        }, by: LanguageCodes.baseCode)

        static func regionalWildcard(for base: String) -> String? {
            regions[base] == nil ? nil : base + "-*"
        }

        func includes(source sourceCode: String?, target targetCode: String) -> Bool {
            func matches(_ filter: String?, _ actual: String?) -> Bool {
                guard let filter else { return true }
                guard let actual else { return false }
                return LanguageCodes.ruleFamilyKey(of: filter) == LanguageCodes.ruleFamilyKey(of: actual)
            }
            return matches(source, sourceCode) && matches(target, targetCode)
        }

        func includesGlossary(source sourceCode: String?, target targetCode: String) -> Bool {
            func normalize(_ code: String) -> String {
                let key = code.trimmingCharacters(in: .whitespaces).uppercased()
                return key == "ZH" ? "ZH-HANS" : key
            }
            func matches(_ filter: String?, _ actual: String?) -> Bool {
                guard let filter else { return true }
                guard let actual else { return false }
                let key = normalize(filter)
                let code = normalize(actual)
                if key.hasSuffix("-*") {
                    return Self.regions[String(key.dropLast(2))]?.contains(code) == true
                }
                return key == code
            }
            return matches(source, sourceCode) && matches(target, targetCode)
        }
    }

    struct GlossaryRule: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        var enabled = true
        var expression = ""
        var translation = ""
        var isRegex = false
        var caseSensitive = false
        var languages = LanguageRange()
        var preserve: Bool?
    }

    struct ConditionRule: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        var enabled = true
        var name = ""
        var pattern = ""
        var prompt = ""
        var languages = LanguageRange()
        var isRegex: Bool?
        var caseSensitive: Bool?
    }

    enum Issue: LocalizedError, Equatable {
        case tooMany, blank, tooLong, invalidRegex, unsupportedRegex, emptyMatch

        var errorDescription: String? {
            switch self {
            case .tooMany: "术语和条件提示词合计最多 \(LLMRules.maxRules) 条。"
            case .blank: "请填写所有必填项。"
            case .tooLong: "单个字段最多 \(LLMRules.maxFieldBytes) 字节，正则最多 256 字节。"
            case .invalidRegex: "正则语法有误。"
            case .unsupportedRegex: "支持字面量、字符类、首尾锚点、分支和每分支一个普通量词；请移除分组、环视或反向引用。"
            case .emptyMatch: "每个正则分支都需要匹配至少一个字符。"
            }
        }
    }

    struct Compiled: Sendable {
        struct Term: Sendable {
            let rule: GlossaryRule
            let regex: NSRegularExpression
        }
        struct Condition: Sendable {
            let rule: ConditionRule
            let regex: NSRegularExpression
        }
        let terms: [Term]
        let global: String
        let conditions: [Condition]
        var style = ""
        var extra = ""
        var generic = false
    }

    func compiled() throws -> Compiled {
        guard glossary.count + conditions.count <= Self.maxRules else { throw Issue.tooMany }
        try Self.validateField(globalPrompt, required: false)
        for item in styles ?? [] {
            try Self.validateField(item.name)
            try Self.validateField(item.prompt)
        }
        let terms = try glossary.map {
            try Self.compile($0)
        }
        let hints = try conditions.map {
            try Self.compile($0)
        }
        return Compiled(
            terms: glossaryEnabled ? terms.filter(\.rule.enabled) : [],
            global: globalEnabled ? globalPrompt.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            conditions: conditionsEnabled ? hints.filter(\.rule.enabled) : [], style: style.prompt)
    }

    static func compile(_ rule: GlossaryRule) throws -> Compiled.Term {
        try validateField(rule.expression)
        if rule.preserve != true { try validateField(rule.translation) }
        let regex = try rule.isRegex
            ? boundedRegex(rule.expression, caseSensitive: rule.caseSensitive)
            : NSRegularExpression(
                pattern: NSRegularExpression.escapedPattern(for: rule.expression),
                options: rule.caseSensitive ? [] : [.caseInsensitive])
        return Compiled.Term(rule: rule, regex: regex)
    }

    static func compile(_ rule: ConditionRule) throws -> Compiled.Condition {
        try validateField(rule.name)
        try validateField(rule.prompt)
        let sensitive = rule.caseSensitive ?? true
        let regex: NSRegularExpression
        if rule.isRegex == false {
            try validateField(rule.pattern)
            regex = try NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: rule.pattern),
                                            options: sensitive ? [] : [.caseInsensitive])
        } else {
            // 2.0 的条件都是正则，连续空格等有实际匹配意义，沿用正则语法校验。
            regex = try boundedRegex(rule.pattern, caseSensitive: sensitive)
        }
        return Compiled.Condition(rule: rule, regex: regex)
    }

    private static func validateField(_ field: String, required: Bool = true) throws {
        if required, field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw Issue.blank }
        if field.utf8.count > maxFieldBytes { throw Issue.tooLong }
    }

    /// 在 Foundation 的正则之上收窄语法：分支为原子序列，至多一个可变重复；
    /// 无嵌套或相互组合的回溯路径。固定重复最多 64 次。
    private static func boundedRegex(_ pattern: String, caseSensitive: Bool) throws -> NSRegularExpression {
        if pattern.utf8.count > 256 { throw Issue.tooLong }
        let insensitive = pattern.hasPrefix("(?i)")
        let body = insensitive ? String(pattern.dropFirst(4)) : pattern
        var cursor = body.unicodeScalars.makeIterator()
        var next = cursor.next()
        func take() -> Unicode.Scalar? {
            defer { next = cursor.next() }
            return next
        }
        func escape() throws -> Bool {
            guard let escaped = take() else { throw Issue.invalidRegex }
            if "bB".unicodeScalars.contains(escaped) { return false }
            guard "dDsSwWnrt\\.^$[]{}*+?|()-".unicodeScalars.contains(escaped) else {
                throw Issue.unsupportedRegex
            }
            return true
        }

        repeat {
            var variableRepeat = false
            var consumes = false
            while let scalar = next, scalar != "|" {
                _ = take()
                let atomConsumes: Bool
                switch scalar {
                case "^", "$": atomConsumes = false
                case "\\": atomConsumes = try escape()
                case "[":
                    if next == "^" { _ = take() }
                    var hasCharacter = false
                    while let char = take(), char != "]" {
                        if char == "\\" {
                            guard try escape() else { throw Issue.unsupportedRegex }
                        } else if char == "[" || (char == "&" && next == "&") {
                            throw Issue.unsupportedRegex
                        }
                        hasCharacter = true
                        if next == "]" { break }
                    }
                    guard hasCharacter, next == "]" else { throw Issue.invalidRegex }
                    _ = take()
                    atomConsumes = true
                case "(", ")", "]", "{", "}", "*", "+", "?":
                    throw Issue.unsupportedRegex
                default: atomConsumes = true
                }
                var minimum = 1
                var variable = false
                if let quantifier = next, "*+?{".unicodeScalars.contains(quantifier) {
                    guard atomConsumes else { throw Issue.unsupportedRegex }
                    _ = take()
                    if quantifier == "{" {
                        func number() -> Int? {
                            var digits = ""
                            while let digit = next, (48...57).contains(digit.value) {
                                digits.unicodeScalars.append(digit)
                                _ = take()
                            }
                            return Int(digits)
                        }
                        guard let lower = number(), lower <= 64 else { throw Issue.unsupportedRegex }
                        minimum = lower
                        if next == "," {
                            _ = take()
                            guard let upper = number(), upper >= lower, upper <= 64 else {
                                throw Issue.unsupportedRegex
                            }
                            variable = lower != upper
                        }
                        guard take() == "}" else { throw Issue.invalidRegex }
                    } else {
                        minimum = quantifier == "+" ? 1 : 0
                        variable = true
                    }
                    guard !variable || !variableRepeat else { throw Issue.unsupportedRegex }
                    variableRepeat = variableRepeat || variable
                }
                consumes = consumes || (atomConsumes && minimum > 0)
            }
            guard consumes else { throw Issue.emptyMatch }
        } while take() == "|"

        do {
            return try NSRegularExpression(pattern: body, options: insensitive || !caseSensitive ? [.caseInsensitive] : [])
        } catch {
            throw Issue.invalidRegex
        }
    }
}

struct TranslationStyle: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    var name: String
    var prompt: String

    static let presets: [TranslationStyle] = [
        .init(id: "default", name: "默认", prompt: ""),
        .init(id: "natural", name: "自然", prompt: "用自然、地道的目标语言表达，按母语习惯调整语序，避免生硬直译。保持原文语气和完整信息。"),
        .init(id: "formal", name: "书面", prompt: "采用正式、克制的现代书面语，像杂志上的深度报道。句子完整，衔接自然，避免口头禅和网络用语。"),
        .init(id: "technical", name: "专业", prompt: "面向专业读者，采用行业报告的文风。术语准确、前后一致，明确动作主体和因果关系，保留数字与不确定性，措辞简洁。"),
        .init(id: "casual", name: "口语", prompt: "像跟熟悉的朋友当面讲这件事一样，用自然的口语。多用短句和日常说法，少用书面套话，读起来像真人在说话。"),
        .init(id: "concise", name: "简洁", prompt: "用精炼的短句表达，省去冗余措辞，完整保留每项事实、条件、数字和语气。")
    ]
}
