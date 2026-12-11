import Foundation
import NaturalLanguage

struct LLMLanguage: Equatable, Sendable {
    let code: String
    let name: String

    private static let english = Locale(identifier: "en_US")

    init?(code: String) {
        let identifier = code.uppercased()
        let name: String?
        switch identifier {
        case "ZH", "ZH-HANS": name = "Simplified Chinese"
        case "ZH-HANT": name = "Traditional Chinese"
        case "EN-GB": name = "British English"
        case "EN-US": name = "American English"
        case "PT-BR": name = "Brazilian Portuguese"
        case "PT-PT": name = "European Portuguese"
        case "ES-419": name = "Latin American Spanish"
        case "NB": name = "Norwegian Bokmål"
        case "KK-ARAB": name = "Kazakh in Arabic script"
        case "KK-CYRL": name = "Kazakh in Cyrillic script"
        case "MN-MONG": name = "Traditional Mongolian"
        case "MN-CYRL": name = "Mongolian in Cyrillic script"
        default: name = Self.english.localizedString(forLanguageCode: identifier.lowercased())
        }
        guard let name else { return nil }
        self.code = identifier
        self.name = name
    }

    static func systemTarget(_ preferences: [String]) -> Self? {
        preferences.lazy.compactMap { preference -> Self? in
            let language = Locale.Language(identifier: preference)
            guard let base = language.languageCode?.identifier else { return nil }
            if base == "zh" {
                let traditional = language.script?.identifier == "Hant"
                return Self(code: traditional ? "ZH-HANT" : "ZH")
            }
            if base == "kk" { return Self(code: language.script?.identifier == "Arab" ? "KK-ARAB" : "KK-CYRL") }
            if base == "mn" { return Self(code: language.script?.identifier == "Mong" ? "MN-MONG" : "MN-CYRL") }
            if let code = LanguageCodes.mappedDeepLCode(for: language) { return Self(code: code) }
            guard additionalSystemLanguages.contains(base) else { return nil }
            return Self(code: base)
        }.first
    }

    // 模型卡「Supported Languages」中，现有 DeepLX 请求码之外的 Locale。
    // 显式 API 语言码校验仍由 LanguageCodes 承担。
    private static let additionalSystemLanguages: Set<String> = [
        "af", "am", "as", "az", "ba", "be", "bn", "bo", "ca", "ceb", "ckb", "cy", "eo", "eu",
        "fa", "fil", "ga", "gl", "gu", "hi", "hr", "ht", "hy", "is", "jv", "ka", "km", "kn", "ku",
        "ky", "lb", "lo", "mg", "mk", "ml", "mr", "ms", "mt", "my", "nn", "or", "pa", "ps", "sa",
        "sd", "si", "so", "sq", "sr", "su", "sw", "ta", "te", "tg", "th", "tk", "tl", "tt", "ug",
        "ur", "uz", "war", "yi", "yue",
    ]
}

struct LLMSource: Equatable, Sendable {
    enum Origin: String, Sendable {
        case explicit = "请求指定"
        case detected = "逐段识别"
        case undetermined = "未确认（响应回填 EN）"
    }

    var code: String?
    let origin: Origin

    var responseCode: String { code ?? "EN" }

    static func infer(_ text: String, explicit: String?) -> LLMSource {
        if let explicit {
            let canonical = LanguageCodes.localeLanguage(forSourceCode: explicit)
                .map(LanguageCodes.deeplCode(for:)) ?? explicit
            return LLMSource(code: canonical, origin: .explicit)
        }
        let unknown = LLMSource(code: nil, origin: .undetermined)
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        // 「設定」「更新」等短汉字串可属于中、日文，不能靠识别分数走简繁直转。
        if letters.count < 8, letters.allSatisfy({ (0x3400...0x9FFF).contains($0.value) }) {
            return unknown
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let candidates = recognizer.languageHypotheses(withMaximum: 2).sorted { $0.value > $1.value }
        guard let first = candidates.first, first.value >= 0.8,
              first.value - (candidates.dropFirst().first?.value ?? 0) >= 0.2,
              let code = LanguageCodes.mappedDeepLCode(for: Locale.Language(identifier: first.key.rawValue))
        else { return unknown }
        return LLMSource(code: code, origin: .detected)
    }
}
