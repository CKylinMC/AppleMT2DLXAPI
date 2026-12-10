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
    private static let printfPlaceholder: String = {
        func conversion(star: String) -> String {
            let field = "(?:[0-9]+|" + star + ")"
            return #"[-+#0 ]*"# + field + #"?(?:\."# + field + #"?)?(?:hh|ll|[hlLzjt])?[@diuoxXfFeEgGaAcCsSp]"#
        }

        let index = #"[1-9][0-9]*\$"#
        let sequential = conversion(star: #"\*"#)
        let numbered = index + conversion(star: #"\*"# + index)
        return "%(?:%|" + numbered + "|(?! )" + sequential
            + "| +" + sequential + #"(?![\p{L}\p{N}\p{M}_]|['’]\p{L}))"#
    }()
    private static let placeholders = #"\{\{[^{}\r\n]+\}\}|\$\{[^{}\r\n]+\}|\{[0-9]+(?::[^{}\r\n]+)?\}|"#
        + printfPlaceholder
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
        #"\]\((?:[^()\r\n]|\([^()\r\n]*\))*\)|\]\[[^\]\r\n]*\]|!?\[(?=[^\]\r\n]+\][(\[])|(?<![\p{L}\p{N}\p{M}_])(?:https?://|mailto:)[^\s<>，。！？；：、]+|&(?:[A-Za-z][A-Za-z0-9]+|#[0-9]+|#x[0-9a-fA-F]+);|\\[!-/:-@\[-`{-~]|\*+|(?<!\w)_+|_+(?!\w)|~~+|(?<=\|) *:?-{3,}:? *(?=\|)|\|"#,
    ].joined(separator: "|"))

    private struct MarkdownLine {
        /// 去掉行首缩进；行尾按与 syntax 相同的边界定位。
        let contents: Substring
        let indent: Int
        let next: String.Index

        init(_ source: String, at start: String.Index) {
            let line = source[start...].prefix {
                $0 != "\n" && $0 != "\r" && $0 != "\r\n" && $0 != "\u{2028}" && $0 != "\u{2029}"
            }
            next = line.endIndex == source.endIndex ? line.endIndex : source.index(after: line.endIndex)
            let leading = line.prefix(while: Self.isIndent)
            contents = line[leading.endIndex...]
            indent = Self.column(after: leading, from: 0)
        }

        static func isIndent(_ character: Character) -> Bool { character == " " || character == "\t" }

        private static func column(after whitespace: Substring, from start: Int) -> Int {
            whitespace.reduce(start) { column, character in
                column + (character == "\t" ? 4 - column % 4 : 1)
            }
        }

        /// 仅为识别块去掉 `>` 前缀，输出仍直接取原始行范围。
        func quoteContent(base: Int, limit: Int = .max) -> (depth: Int, indent: Int, contents: Substring) {
            var depth = 0
            var column = indent
            var relativeIndent = indent - base
            var tail = contents
            while depth < limit, (0..<4).contains(relativeIndent), tail.first == ">" {
                depth += 1
                column += 1
                tail = tail.dropFirst()
                let gap = tail.prefix(while: Self.isIndent)
                let afterGap = Self.column(after: gap, from: column)
                relativeIndent = afterGap - column - (gap.isEmpty ? 0 : 1)
                column = afterGap
                tail = tail[gap.endIndex...]
            }
            return (depth, relativeIndent, tail)
        }

        func endsParagraph(_ inParagraph: Bool) -> Bool {
            guard let first = contents.first else { return false }
            if first == "#" {
                let hashes = contents.prefix { $0 == "#" }
                return hashes.count <= 6 && (contents[hashes.endIndex...].first.map(Self.isIndent) ?? true)
            }
            if first == "-" || first == "*" || first == "_" {
                var count = 0
                for character in contents {
                    if character == first { count += 1 } else if !Self.isIndent(character) { return false }
                }
                if count >= 3 { return true }
            }
            // Setext 标题的下划线必须紧接正文。
            return inParagraph && (first == "=" || first == "-")
                && contents.drop(while: { $0 == first }).allSatisfy(Self.isIndent)
        }

        func listItem(inParagraph: Bool) -> (column: Int, hasText: Bool)? {
            guard let first = contents.first else { return nil }
            let markerEnd: String.Index
            var mayInterrupt = true
            if first == "-" || first == "+" || first == "*" {
                markerEnd = contents.index(after: contents.startIndex)
            } else {
                let digits = contents.prefix(10).prefix { ("0"..."9").contains($0) }
                guard (1...9).contains(digits.count),
                      let mark = contents[digits.endIndex...].first, mark == "." || mark == ")"
                else { return nil }
                markerEnd = contents.index(after: digits.endIndex)
                mayInterrupt = Int(digits) == 1
            }

            let tail = contents[markerEnd...]
            let gap = tail.prefix(while: Self.isIndent)
            guard !gap.isEmpty || tail.isEmpty else { return nil }
            let hasText = gap.endIndex < tail.endIndex
            if inParagraph, !(mayInterrupt && hasText) { return nil }
            let afterMarker = indent + contents[..<markerEnd].count
            let afterGap = Self.column(after: gap, from: afterMarker)
            let padding = afterGap - afterMarker
            return ((1...4).contains(padding) ? afterGap : afterMarker + 1, hasText)
        }
    }

    private struct MarkdownBlocks {
        var inParagraph = false
        var listColumns: [Int] = []
        var lineIndent = 0

        mutating func indentedCodeColumn(_ line: MarkdownLine) -> Int? {
            lineIndent = line.indent
            if line.contents.isEmpty {
                inParagraph = false
                return nil
            }

            let depth = listDepth(at: line.indent)
            let codeColumn = (depth > 0 ? listColumns[depth - 1] : 0) + 4
            if line.indent >= codeColumn {
                if !inParagraph {
                    closeLists(to: depth)
                    return codeColumn
                }
            } else {
                if line.endsParagraph(inParagraph) {
                    closeLists(to: depth)
                    inParagraph = false
                    return nil
                }
                if let item = line.listItem(inParagraph: inParagraph && depth == listColumns.count) {
                    closeLists(to: depth)
                    listColumns.append(item.column)
                    inParagraph = item.hasText
                    return nil
                }
            }
            // 未被块打断的段落可跨过缩进不足的续行。
            if !inParagraph { closeLists(to: depth) }
            inParagraph = true
            return nil
        }

        mutating func endedBlock(hasTrailingText: Bool = false) {
            inParagraph = hasTrailingText
            closeLists(to: listDepth(at: lineIndent))
        }

        func listColumn(at indent: Int) -> Int {
            listColumns.last { $0 <= indent } ?? 0
        }

        private func listDepth(at column: Int) -> Int {
            listColumns.lastIndex { $0 <= column }.map { $0 + 1 } ?? 0
        }

        private mutating func closeLists(to depth: Int) {
            listColumns.removeLast(listColumns.count - depth)
        }
    }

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
        var markdown = MarkdownBlocks()

        // 代码按原文整块输出，块里的 HTML 和分隔符也属于代码。
        func consumeCodeBlock() throws -> Bool {
            guard cursor < source.endIndex else { return false }
            try checkCancellation()
            let first = MarkdownLine(source, at: cursor)
            var end = first.next
            if let codeColumn = markdown.indentedCodeColumn(first) {
                var next = end
                while next < source.endIndex {
                    try checkCancellation()
                    let line = MarkdownLine(source, at: next)
                    next = line.next
                    if line.contents.isEmpty { continue }
                    guard line.indent >= codeColumn else { break }
                    end = next
                }
            } else {
                guard first.contents.first == ">" else { return false }
                let base = markdown.listColumn(at: first.indent)
                let opening = first.quoteContent(base: base)
                guard opening.depth > 0, opening.indent < 4,
                      let marker = opening.contents.first, marker == "`" || marker == "~"
                else { return false }
                let fence = opening.contents.prefix { $0 == marker }
                guard fence.count >= 3, marker != "`" || !opening.contents[fence.endIndex...].contains("`")
                else { return false }

                while end < source.endIndex {
                    try checkCancellation()
                    let line = MarkdownLine(source, at: end)
                    let quoted = line.quoteContent(base: base, limit: opening.depth)
                    guard quoted.depth == opening.depth else { break }
                    end = line.next
                    let closing = quoted.contents.prefix { $0 == marker }
                    if quoted.indent < 4, closing.count >= fence.count,
                       quoted.contents[closing.endIndex...].allSatisfy(MarkdownLine.isIndent) {
                        break
                    }
                }
                markdown.endedBlock()
            }
            pieces.append(.verbatim(String(source[cursor..<end])))
            cursor = end
            return true
        }

        while cursor < source.endIndex {
            if try consumeCodeBlock() { continue }
            var skippedCode = false
            var cancellation: (any Error)?
            syntax.enumerateMatches(
                in: source, options: .reportProgress, range: NSRange(cursor..., in: source)
            ) { match, _, stop in
                do {
                    try checkCancellation()
                    guard let match, let range = Range(match.range, in: source) else { return }
                    if cursor < range.lowerBound {
                        atoms.append(Atom(value: String(source[cursor..<range.lowerBound]), locked: false))
                    }
                    let value = String(source[range])
                    let lineBreak = match.range(withName: "line").location != NSNotFound
                    let block = match.range(withName: "block").location != NSNotFound
                    if block, atoms.allSatisfy({ $0.value.allSatisfy(MarkdownLine.isIndent) }) {
                        let tail = MarkdownLine(source, at: range.upperBound)
                        markdown.endedBlock(hasTrailingText: !tail.contents.isEmpty)
                    }
                    if lineBreak || block || value.unicodeScalars.contains(where: CharacterSet.newlines.contains) {
                        flushLine()
                        pieces.append(.verbatim(value))
                    } else {
                        atoms.append(Atom(value: value, locked: true))
                    }
                    cursor = range.upperBound
                    if lineBreak, try consumeCodeBlock() {
                        skippedCode = true
                        stop.pointee = true
                    }
                } catch {
                    cancellation = error
                    stop.pointee = true
                }
            }
            if let cancellation { throw cancellation }
            if !skippedCode { break }
        }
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
