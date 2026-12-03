import Foundation

/// 使用系统 ICU 规则调整中文书写体系，无需 Translation 会话或语言包。
enum ChineseScript: Sendable {
    case simplified
    case traditional

    init?(languageCode: String) {
        switch LanguageCodes.ruleFamilyKey(of: languageCode) {
        case "ZH-HANS": self = .simplified
        case "ZH-HANT": self = .traditional
        default: return nil
        }
    }

    func convert(_ text: String) throws -> String {
        let result = NSMutableString(string: text)
        guard result.applyTransform(
            StringTransform("Traditional-Simplified"), reverse: self == .traditional,
            range: NSRange(location: 0, length: result.length), updatedRange: nil
        ) else {
            throw TranslationEngineError.engineFailure(message: "Chinese script conversion failed")
        }
        return result as String
    }
}
