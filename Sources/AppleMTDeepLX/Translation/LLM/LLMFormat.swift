import Foundation

/// 保留原始字节的结构切分：有文字的行送模型，其余交由 Swift 直接回填。
/// 可识别的内联结构用顺序占位符标记；块和行界限始终留在模型之外。
enum LLMFormat {
    enum Piece: Sendable {
        case verbatim(String)
        case text(Segment)
    }

    struct Segment: Sendable {
        let original: String
        let matchText: String
        let masked: String
        let protected: [String]
        private let parts: [Atom]

        fileprivate init(parts: [Atom]) {
            self.parts = parts
            original = parts.map(\.value).joined()
            matchText = parts.map {
                $0.locked ? String(repeating: " ", count: $0.value.utf16.count) : $0.value
            }.joined()
            var tokens: [String] = []
            masked = parts.map { part in
                guard part.locked else { return part.value }
                let marker = Self.marker(tokens.count)
                tokens.append(part.value)
                return marker
            }.joined()
            protected = tokens
        }

        func converted(to script: ChineseScript) throws -> String {
            try parts.map { try $0.locked ? $0.value : script.convert($0.value) }.joined()
        }

        func restore(_ generated: String) -> String? {
            let value = generated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.newlines.contains),
                  !value.contains("\u{FFFD}"), let matches = Self.markerMatches(value)
            else { return nil }
            let order = matches.compactMap { Int(value[$0].dropFirst().dropLast()) }
            guard order.count == protected.count, Set(order) == Set(protected.indices) else { return nil }

            let kinds = protected.map { literal in
                let range = NSRange(literal.startIndex..., in: literal)
                if LLMFormat.namedPlaceholder.firstMatch(in: literal, range: range) != nil {
                    return PlaceholderKind.named
                }
                if LLMFormat.placeholderRegex.firstMatch(in: literal, range: range)?.range == range,
                   literal != "%%" {
                    return .positional
                }
                return .structure
            }
            // 具名和带编号的参数可随译文语序移动；标签、匿名参数等维持原顺序。
            guard order.filter({ kinds[$0] != .named }) == protected.indices.filter({ kinds[$0] != .named }),
                  Self.namedRegions(order, kinds: kinds) == Self.namedRegions(Array(protected.indices), kinds: kinds)
            else { return nil }
            // 模型应生成文字和约定标记；额外的 HTML 标签或模板占位符会改变客户端结构。
            guard LLMFormat.outputStructure.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
            else { return nil }
            var result = ""
            var cursor = value.startIndex
            var hasProse = false
            for (range, index) in zip(matches, order) {
                let text = value[cursor..<range.lowerBound]
                hasProse = hasProse || text.contains { !$0.isWhitespace }
                result += text + protected[index]
                cursor = range.upperBound
            }
            let tail = value[cursor...]
            result += tail
            return hasProse || tail.contains(where: { !$0.isWhitespace }) ? result : nil
        }

        private enum PlaceholderKind { case named, positional, structure }

        private static func namedRegions(_ order: [Int], kinds: [PlaceholderKind]) -> [Int: Int] {
            var structure = 0
            var regions: [Int: Int] = [:]
            for marker in order {
                if kinds[marker] == .structure { structure += 1 }
                if kinds[marker] == .named { regions[marker] = structure }
            }
            return regions
        }

        private static func marker(_ index: Int) -> String { "⟦\(index)⟧" }

        private static func markerMatches(_ value: String) -> [Range<String.Index>]? {
            let matches = LLMFormat.markers.matches(in: value, range: NSRange(value.startIndex..., in: value))
            let ranges = matches.compactMap { Range($0.range, in: value) }
            let brackets = value.unicodeScalars.filter { $0 == "⟦" || $0 == "⟧" }.count
            return brackets == ranges.count * 2 ? ranges : nil
        }
    }

    fileprivate struct Atom: Sendable {
        let value: String
        let locked: Bool
    }

    private static let markers = try! NSRegularExpression(pattern: "⟦[0-9]+⟧")
    private static let html = #"</?[A-Za-z][A-Za-z0-9:_-]*(?=[\s/>])(?:[^"'<>]|"[^"]*"|'[^']*')*>"#
    private static let placeholders = #"\{\{[^{}\r\n]+\}\}|\$\{[^{}\r\n]+\}|\{[0-9]+(?::[^{}\r\n]+)?\}|%(?:%|(?:[1-9][0-9]*\$)?[-+#0 ]*[0-9]*(?:\.[0-9]+)?(?:hh|ll|[hlLzjt])?[@diuoxXfFeEgGaAcsp])"#
    private static let placeholderRegex = try! NSRegularExpression(pattern: placeholders)
    private static let namedPlaceholder = try! NSRegularExpression(pattern: #"^(?:\{\{|\$\{|\{[0-9]|%[1-9][0-9]*\$)"#)
    private static let outputStructure = try! NSRegularExpression(
        pattern: html + "|" + placeholders + #"|!?\[[^\]\r\n]+\]\(|\*\*|~~|`|^[ \t]*#{1,6} "#)

    private static let syntax = try! NSRegularExpression(pattern: [
        // fenced Markdown、参考链接定义、HTML 注释与无需翻译的容器
        #"(?<block>(?m:^ {0,3}(?<backFence>`{3,}+)[^`\r\n]*(?:\r\n|\r|\n|\z)[\s\S]*?(?:^ {0,3}\k<backFence>`*[ \t]*(?=[\r\n]|\z)|\z))|(?m:^ {0,3}(?<tildeFence>~{3,}+)[^\r\n]*(?:\r\n|\r|\n|\z)[\s\S]*?(?:^ {0,3}\k<tildeFence>~*[ \t]*(?=[\r\n]|\z)|\z))|(?m:^[ \t]{0,3}\[[^\]\r\n]+\]:[^\r\n]+)|<!--[\s\S]*?(?:-->|\z)|(?i:<!doctype[^>]*>|<(?<opaque>pre|code|script|style|kbd)(?=[\s>])(?:[^"'<>]|"[^"]*"|'[^']*')*>[\s\S]*?</\k<opaque>\s*>))"#,
        #"(?<line>\r\n|[\n\r\u2028\u2029])"#,
        #"(?m:^[ \t]*(?:>[ \t]*)*(?:#{1,6}[ \t]+|(?:[-+*]|[0-9]+[.)])[ \t]+(?:\[[ xX]\][ \t]+)?|>))"#,
        #"(?<ticks>`+)(?!`)(?:(?!\k<ticks>)[^\r\n])*?\k<ticks>(?!`)"#,
        html,
        placeholders,
        #"<｜hy_[^｜\r\n]+｜>|⟦[0-9]+⟧|[⟦⟧]|\uFEFF"#,
        #"\]\((?:[^()\r\n]|\([^()\r\n]*\))*\)|\]\[[^\]\r\n]*\]|!?\[(?=[^\]\r\n]+\][(\[])|(?<!\S)(?:https?://|mailto:)[^\s<>]+|&(?:[A-Za-z][A-Za-z0-9]+|#[0-9]+|#x[0-9a-fA-F]+);|\\[!-/:-@\[-`{-~]|\*+|(?<!\w)_+|_+(?!\w)|~~+|(?<=\|) *:?-{3,}:? *(?=\|)|\|"#,
    ].joined(separator: "|"))

    static func split(_ source: String, checkCancellation: () throws -> Void = {}) throws -> [Piece] {
        try checkCancellation()
        var pieces: [Piece] = []
        var atoms: [Atom] = []

        func flushLine() {
            guard !atoms.isEmpty else { return }
            defer { atoms.removeAll(keepingCapacity: true) }
            func hasProse(_ atom: Atom) -> Bool {
                !atom.locked && containsLetter(atom.value)
            }
            guard let first = atoms.firstIndex(where: hasProse),
                  let last = atoms.lastIndex(where: hasProse)
            else {
                pieces.append(.verbatim(atoms.map(\.value).joined()))
                return
            }
            var translatable = Array(atoms[first...last])
            let firstValue = translatable[0].value
            let lastValue = translatable[translatable.count - 1].value
            let prefix = firstValue.prefix(while: \.isWhitespace)
            let suffix = lastValue.reversed().prefix(while: \.isWhitespace).reversed()
            let before = atoms[..<first].map(\.value).joined() + prefix
            let after = String(suffix) + atoms[(last + 1)...].map(\.value).joined()
            if translatable.count == 1 {
                translatable[0] = Atom(
                    value: String(firstValue.dropFirst(prefix.count).dropLast(suffix.count)), locked: false)
            } else {
                translatable[0] = Atom(value: String(firstValue.dropFirst(prefix.count)), locked: false)
                translatable[translatable.count - 1] = Atom(
                    value: String(lastValue.dropLast(suffix.count)), locked: false)
            }
            if !before.isEmpty { pieces.append(.verbatim(before)) }
            pieces.append(.text(Segment(parts: translatable)))
            if !after.isEmpty { pieces.append(.verbatim(after)) }
        }

        var cursor = source.startIndex
        var cancellation: (any Error)?
        syntax.enumerateMatches(
            in: source, options: .reportProgress, range: NSRange(source.startIndex..., in: source)
        ) { match, _, stop in
            do {
                try checkCancellation()
            } catch {
                cancellation = error
                stop.pointee = true
                return
            }
            guard let match, let range = Range(match.range, in: source) else { return }
            if cursor < range.lowerBound {
                atoms.append(Atom(value: String(source[cursor..<range.lowerBound]), locked: false))
            }
            let value = String(source[range])
            if match.range(withName: "line").location != NSNotFound
                || match.range(withName: "block").location != NSNotFound
                || value.unicodeScalars.contains(where: CharacterSet.newlines.contains)
            {
                flushLine()
                pieces.append(.verbatim(value))
            } else {
                atoms.append(Atom(value: value, locked: true))
            }
            cursor = range.upperBound
        }
        if let cancellation { throw cancellation }
        try checkCancellation()
        if cursor < source.endIndex {
            atoms.append(Atom(value: String(source[cursor...]), locked: false))
        }
        flushLine()
        try checkCancellation()
        return pieces
    }

    static func containsLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
            default: false
            }
        }
    }
}
