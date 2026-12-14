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
        private let replacements: [Int: String]

        fileprivate init(parts: [Atom]) {
            self.parts = parts
            original = parts.map(\.value).joined()
            matchText = parts.map {
                $0.locked ? String(repeating: " ", count: $0.value.utf16.count) : $0.value
            }.joined()
            var tokens: [String] = []
            var replacements: [Int: String] = [:]
            masked = parts.map { part in
                guard part.locked else { return part.value }
                let marker = Self.marker(tokens.count)
                replacements[tokens.count] = part.replacement
                tokens.append(part.value)
                return marker
            }.joined()
            protected = tokens
            self.replacements = replacements
        }

        var localOutput: String { parts.map(\.output).joined() }

        /// 先在完整可译正文中匹配，避免跨标签、代码或占位符的匹配吞掉原有结构。
        func protecting(_ terms: [LLMRules.Compiled.Term], source: String?, target: String)
            -> (segment: Segment, hints: [LLMParagraphDiagnostic.Hint]) {
            let rules = terms.filter {
                $0.rule.preserve == true && $0.rule.languages.includesGlossary(source: source, target: target)
            }
            guard !rules.isEmpty, matchText.utf16.count <= LLMRules.maxMatchLength else { return (self, []) }
            var occupied = IndexSet()
            var offset = 0
            for part in parts {
                let end = offset + part.value.utf16.count
                if part.locked { occupied.insert(integersIn: offset..<end) }
                offset = end
            }
            var hints: [LLMParagraphDiagnostic.Hint] = []
            var accepted: [NSRange] = []
            for entry in rules {
                let hits = entry.regex.matches(in: matchText, range: NSRange(location: 0, length: offset))
                    .map(\.range).filter { range in
                        let span = range.location..<NSMaxRange(range)
                        guard !occupied.intersects(integersIn: span), Range(range, in: original) != nil else { return false }
                        occupied.insert(integersIn: span)
                        return true
                    }
                if !hits.isEmpty {
                    accepted += hits
                    hints.append(.init(id: entry.rule.id.uuidString, label: "原样保护 · \(entry.rule.expression)",
                                       content: "已保护 \(hits.count) 处", ranges: hits, included: true))
                }
            }
            guard !accepted.isEmpty else { return (self, []) }
            var ranges = accepted.sorted { $0.location < $1.location }[...]
            var result: [Atom] = []
            offset = 0
            for part in parts {
                let end = offset + part.value.utf16.count
                defer { offset = end }
                guard !part.locked, let first = ranges.first, first.location < end else {
                    result.append(part)
                    continue
                }
                let text = part.value as NSString
                var cursor = 0
                while let range = ranges.first, range.location < end {
                    let start = range.location - offset
                    if start > cursor {
                        result.append(.init(value: text.substring(with: NSRange(location: cursor, length: start - cursor)), kind: .text))
                    }
                    result.append(.init(value: text.substring(with: NSRange(location: start, length: range.length)), kind: .term))
                    cursor = start + range.length
                    ranges.removeFirst()
                }
                if cursor < text.length { result.append(.init(value: text.substring(from: cursor), kind: .text)) }
            }
            return (Segment(parts: result), hints)
        }

        func converted(to script: ChineseScript) throws -> (text: String, changedProse: Bool) {
            var changedProse = false
            let text = try parts.map { part in
                guard !part.locked else { return part.output }
                let converted = try script.convert(part.value)
                changedProse = changedProse || converted != part.value
                return converted
            }.joined()
            return (text, changedProse)
        }

        func restore(_ generated: String) -> String? {
            let value = generated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.newlines.contains),
                  !value.contains("\u{FFFD}"), let matches = Self.markerMatches(value)
            else { return nil }
            let order = matches.compactMap { Int(value[$0].dropFirst().dropLast()) }
            guard order.count == protected.count, Set(order) == Set(protected.indices) else { return nil }

            let kinds = parts.filter(\.locked).map { part -> PlaceholderKind in
                if part.kind == .term { return .term }
                let literal = part.value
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
            // 术语、具名和编号参数可在同一结构区域内换序；标签、匿名参数仍按原顺序。
            guard order.filter({ !kinds[$0].movable }) == protected.indices.filter({ !kinds[$0].movable }),
                  Self.regions(order, kinds: kinds) == Self.regions(Array(protected.indices), kinds: kinds)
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
                result += text + (replacements[index] ?? protected[index])
                cursor = range.upperBound
            }
            let tail = value[cursor...]
            result += tail
            return hasProse || tail.contains(where: { !$0.isWhitespace }) ? result : nil
        }

        private enum PlaceholderKind {
            case term, named, positional, structure
            var movable: Bool { self == .term || self == .named }
        }

        private static func regions(_ order: [Int], kinds: [PlaceholderKind]) -> [Int: Int] {
            var structure = 0
            var regions: [Int: Int] = [:]
            for marker in order {
                if kinds[marker] == .structure { structure += 1 }
                if kinds[marker].movable { regions[marker] = structure }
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
        enum Kind: Sendable { case text, term, locked, opaque }

        let value: String
        let kind: Kind
        let replacement: String?

        init(value: String, kind: Kind, replacement: String? = nil) {
            self.value = value
            self.kind = kind
            self.replacement = replacement
        }

        var locked: Bool { kind != .text }
        var output: String { replacement ?? value }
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
        // 定义外观可照旧保护；只有块扫描确认的定义才登记为引用键。
        #"(?<definitionLike>(?m:^[ \t]{0,3}\[[^\]\r\n]+\]:[^\r\n]+))|(?<block><!--[\s\S]*?(?:-->|\z)|(?i:<!doctype[^>]*>|<(?<opaque>pre|code|script|style|kbd)(?=[\s>])(?:[^"'<>]|"[^"]*"|'[^']*')*>[\s\S]*?</\k<opaque>\s*>))"#,
        #"(?<line>\r\n|[\n\r\u2028\u2029])"#,
        #"(?m:^[ \t]*(?:>[ \t]*)*(?:#{1,6}[ \t]+|(?:[-+*]|[0-9]+[.)])[ \t]+(?:\[[ xX]\][ \t]+)?|>))"#,
        #"(?<ticks>`+)(?!`)(?:(?!\k<ticks>)[^\r\n])*?\k<ticks>(?!`)"#,
        html,
        placeholders,
        #"<｜hy_[^｜\r\n]+｜>|⟦[0-9]+⟧|[⟦⟧]|\uFEFF"#,
        #"\]\((?:[^()\r\n]|\([^()\r\n]*\))*\)|\]\[[^\]\r\n]*\]|!?\[(?=[^\]\r\n]+\][(\[])|(?:(?<![\p{L}\p{N}\p{M}_])|(?<=\p{Han}))(?:https?://|mailto:)[^\s<>，。！？；：、]+|&(?:[A-Za-z][A-Za-z0-9]+|#[0-9]+|#x[0-9a-fA-F]+);|\\[!-/:-@\[-`{-~]|\*+|(?<!\w)_+|_+(?!\w)|~~+|(?<=\|) *:?-{3,}:? *(?=\|)|\|"#,
    ].joined(separator: "|"))

    private enum Container {
        case quote
        case item(width: Int, marker: Character)
    }

    private struct MarkdownLine {
        private(set) var contents: Substring
        private var column: Int
        private var base = 0
        let next: String.Index

        var indent: Int { column - base }

        init(_ source: String, at start: String.Index) {
            let line = source[start...].prefix {
                $0 != "\n" && $0 != "\r" && $0 != "\r\n" && $0 != "\u{2028}" && $0 != "\u{2029}"
            }
            next = line.endIndex == source.endIndex ? line.endIndex : source.index(after: line.endIndex)
            let leading = line.prefix(while: Self.isIndent)
            contents = line[leading.endIndex...]
            column = Self.column(after: leading, from: 0)
        }

        static func isIndent(_ character: Character) -> Bool { character == " " || character == "\t" }

        private static func column(after whitespace: Substring, from start: Int) -> Int {
            whitespace.reduce(start) { column, character in
                column + (character == "\t" ? 4 - column % 4 : 1)
            }
        }

        // 按出现顺序剥离容器前缀；制表符的剩余列依然计入正文缩进。
        mutating func enter(_ containers: [Container]) -> Int {
            for (index, container) in containers.enumerated() {
                switch container {
                case .quote:
                    guard enterQuote() else { return index }
                case .item(let width, _):
                    guard indent >= width || contents.isEmpty else { return index }
                    base += width
                    column = max(column, base)
                }
            }
            return containers.count
        }

        mutating func enterQuote() -> Bool {
            guard indent < 4, contents.first == ">" else { return false }
            let tail = contents.dropFirst()
            let gap = tail.prefix(while: Self.isIndent)
            let afterMarker = column + 1
            base = afterMarker + (gap.isEmpty ? 0 : 1)
            column = Self.column(after: gap, from: afterMarker)
            contents = tail[gap.endIndex...]
            return true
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

        mutating func enterItem(inParagraph: Bool, siblingMarker: Character?) -> Container? {
            guard let first = contents.first else { return nil }
            let markerEnd: String.Index
            let marker: Character
            let firstItem: Bool
            if first == "-" || first == "+" || first == "*" {
                markerEnd = contents.index(after: contents.startIndex)
                marker = first
                firstItem = true
            } else {
                let digits = contents.prefix(10).prefix { ("0"..."9").contains($0) }
                guard (1...9).contains(digits.count),
                      let mark = contents[digits.endIndex...].first, mark == "." || mark == ")"
                else { return nil }
                markerEnd = contents.index(after: digits.endIndex)
                marker = mark
                firstItem = Int(digits) == 1
            }

            let tail = contents[markerEnd...]
            let gap = tail.prefix(while: Self.isIndent)
            guard !gap.isEmpty || tail.isEmpty else { return nil }
            let hasText = gap.endIndex < tail.endIndex
            if inParagraph, marker != siblingMarker, !(firstItem && hasText) { return nil }
            let afterMarker = column + contents[..<markerEnd].count
            let afterGap = Self.column(after: gap, from: afterMarker)
            let start = hasText && (1...4).contains(afterGap - afterMarker) ? afterGap : afterMarker + 1
            let width = start - base
            base = start
            column = max(afterGap, start)
            contents = tail[gap.endIndex...]
            return .item(width: width, marker: marker)
        }
    }

    private struct Fence {
        let marker: Character
        let length: Int

        init?(_ contents: Substring) {
            guard let marker = contents.first, marker == "`" || marker == "~" else { return nil }
            let fence = contents.prefix { $0 == marker }
            guard fence.count >= 3, marker != "`" || !contents[fence.endIndex...].contains("`") else { return nil }
            self.marker = marker
            length = fence.count
        }

        func closes(with line: MarkdownLine) -> Bool {
            guard line.indent < 4 else { return false }
            let closing = line.contents.prefix { $0 == marker }
            return closing.count >= length && line.contents[closing.endIndex...].allSatisfy(MarkdownLine.isIndent)
        }
    }

    private struct MarkdownBlocks {
        enum Block {
            case fence(Fence)
            case indented
            case definition(Data)
        }

        private(set) var containers: [Container] = []
        var inParagraph = false
        private var emptyItem = false

        mutating func start(at first: MarkdownLine) -> Block? {
            var line = first
            let depth = line.enter(containers)
            let followingEmptyItem = emptyItem && depth == containers.count
            emptyItem = false
            var path = containers
            if depth < path.count { path.removeLast(path.count - depth) }
            var continuing = inParagraph
            var entering = false
            while line.indent < 4 {
                if line.endsParagraph(continuing && depth == containers.count) {
                    containers = path
                    inParagraph = false
                    return nil
                }
                let siblingMarker: Character?
                if !entering, depth < containers.count, case .item(_, let marker) = containers[depth] {
                    siblingMarker = marker
                } else {
                    siblingMarker = nil
                }
                if line.enterQuote() {
                    path.append(.quote)
                } else if let item = line.enterItem(inParagraph: continuing, siblingMarker: siblingMarker) {
                    path.append(item)
                } else {
                    break
                }
                continuing = false
                entering = true
            }

            if line.contents.isEmpty {
                if entering, case .item? = path.last {
                    emptyItem = true
                } else if !entering, followingEmptyItem {
                    // 首行已空的列表项遇到下一空行即结束。
                    path.removeLast()
                }
                containers = path
                inParagraph = false
                return nil
            }
            if line.indent < 4, let fence = Fence(line.contents) {
                containers = path
                inParagraph = false
                return .fence(fence)
            }
            // 没有新块打断时，缩进不足的行仍可续接原段落。
            if !continuing {
                containers = path
                inParagraph = false
                if line.indent >= 4 { return .indented }
                if let key = referenceDefinition(line.contents) { return .definition(key) }
            }
            inParagraph = true
            return nil
        }
    }

    private static let label = #"(?:\\[\[\]\\]|\\(?![\[\]\\])|[^\[\]\\\r\n\u2028\u2029]){1,999}"#
    private static let definitionHead = try! NSRegularExpression(pattern: #"^\[("# + label + #")\]:[ \t]*"#)
    private static let angleDestination = try! NSRegularExpression(pattern: #"^<(?:\\.|[^<>\\])*>"#)
    private static let linkTitle = try! NSRegularExpression(
        pattern: #"^[ \t]+(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^()\\])*\))[ \t]*\z"#)
    private static let implicitReference = try! NSRegularExpression(
        pattern: #"(!?\[)("# + label + #")(\](?:\[\]|(?![\[(])))"#)

    private static func referenceKey(_ label: Substring) -> Data? {
        guard label.unicodeScalars.count <= 999 else { return nil }
        let compact = label.split(whereSeparator: MarkdownLine.isIndent).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return Data(compact.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).utf8)
    }

    private static func referenceDefinition(_ contents: Substring) -> Data? {
        guard contents.first == "[" else { return nil }
        let value = String(contents)
        guard let head = definitionHead.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let headRange = Range(head.range, in: value), let labelRange = Range(head.range(at: 1), in: value)
        else { return nil }
        let tail = value[headRange.upperBound...]
        guard let first = tail.first else { return nil }
        let remainder: Substring
        if first == "<" {
            guard let destination = angleDestination.firstMatch(
                in: value, range: NSRange(tail.startIndex..., in: value)),
                  let range = Range(destination.range, in: value)
            else { return nil }
            remainder = value[range.upperBound...]
        } else {
            let destination = tail.prefix { !MarkdownLine.isIndent($0) }
            var depth = 0
            var escaping = false
            for character in destination {
                guard character.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
                if escaping { escaping = false }
                else if character == "\\" { escaping = true }
                else if character == "(" { depth += 1 }
                else if character == ")" {
                    depth -= 1
                    if depth < 0 { return nil }
                }
            }
            guard depth == 0 else { return nil }
            remainder = value[destination.endIndex...]
        }
        guard remainder.allSatisfy(MarkdownLine.isIndent)
                || linkTitle.firstMatch(
                    in: value, range: NSRange(remainder.startIndex..., in: value)) != nil
        else { return nil }
        return referenceKey(value[labelRange])
    }

    private static func resolvedReferences(
        in atoms: [Atom], keys: Set<Data>, checkCancellation: () throws -> Void
    ) throws -> [Atom] {
        guard !keys.isEmpty, atoms.contains(where: { $0.value.contains("[") }),
              atoms.contains(where: { !$0.locked && containsLetter($0.value) })
        else { return atoms }
        let line = atoms.map(\.value).joined()
        var locked: [NSRange] = []
        var markers: [NSRange: Atom] = [:]
        var offset = 0
        for atom in atoms {
            let length = atom.value.utf16.count
            if atom.locked {
                let range = NSRange(location: offset, length: length)
                locked.append(range)
                markers[range] = atom
            }
            offset += length
        }

        // 引用边界可以落在正文或旧链接标记上，不能拆开转义、行内代码或其它已锁定结构。
        var position = 0
        func canLock(_ range: NSRange) -> Bool {
            while position < locked.count, NSMaxRange(locked[position]) <= range.location { position += 1 }
            return position == locked.count || locked[position] == range || locked[position].location >= NSMaxRange(range)
        }
        var resolved = false
        for match in implicitReference.matches(in: line, range: NSRange(location: 0, length: offset)) {
            try checkCancellation()
            let opening = match.range(at: 1)
            let closing = match.range(at: 3)
            guard canLock(opening), canLock(closing),
                  let opener = Range(opening, in: line), let closer = Range(closing, in: line),
                  let raw = Range(match.range(at: 2), in: line), let key = referenceKey(line[raw]), keys.contains(key)
            else { continue }
            markers[opening] = Atom(value: String(line[opener]), kind: .locked)
            markers[closing] = Atom(value: String(line[closer]), kind: .locked, replacement: "][\(line[raw])]")
            resolved = true
        }
        guard resolved else { return atoms }

        var result: [Atom] = []
        var cursor = line.startIndex
        for (span, atom) in markers.sorted(by: { $0.key.location < $1.key.location }) {
            try checkCancellation()
            // 原有标记及新增引用标记都已经过字符边界检查。
            guard let range = Range(span, in: line) else { continue }
            if cursor < range.lowerBound {
                result.append(Atom(value: String(line[cursor..<range.lowerBound]), kind: .text))
            }
            result.append(atom)
            cursor = range.upperBound
        }
        if cursor < line.endIndex { result.append(Atom(value: String(line[cursor...]), kind: .text)) }
        return result
    }

    private static func appendLine(_ atoms: [Atom], to pieces: inout [Piece]) {
        var start = atoms.startIndex
        for index in atoms.indices where atoms[index].kind == .opaque {
            if start < index { appendProse(atoms[start..<index], to: &pieces) }
            pieces.append(.verbatim(atoms[index].value))
            start = index + 1
        }
        if start < atoms.endIndex { appendProse(atoms[start...], to: &pieces) }
    }

    private static func appendProse(_ atoms: ArraySlice<Atom>, to pieces: inout [Piece]) {
        func hasProse(_ atom: Atom) -> Bool {
            !atom.locked && containsLetter(atom.value)
        }
        guard let first = atoms.firstIndex(where: hasProse),
              let last = atoms.lastIndex(where: hasProse)
        else {
            pieces.append(.verbatim(atoms.map(\.output).joined()))
            return
        }
        var translatable = Array(atoms[first...last])
        let firstValue = translatable[0].value
        let lastValue = translatable[translatable.count - 1].value
        let prefix = firstValue.prefix(while: \.isWhitespace)
        let suffix = lastValue.reversed().prefix(while: \.isWhitespace).reversed()
        let before = atoms[..<first].map(\.output).joined() + prefix
        let after = String(suffix) + atoms[(last + 1)...].map(\.output).joined()
        if translatable.count == 1 {
            translatable[0] = Atom(
                value: String(firstValue.dropFirst(prefix.count).dropLast(suffix.count)), kind: .text)
        } else {
            translatable[0] = Atom(value: String(firstValue.dropFirst(prefix.count)), kind: .text)
            translatable[translatable.count - 1] = Atom(
                value: String(lastValue.dropLast(suffix.count)), kind: .text)
        }
        if !before.isEmpty { pieces.append(.verbatim(before)) }
        pieces.append(.text(Segment(parts: translatable)))
        if !after.isEmpty { pieces.append(.verbatim(after)) }
    }

    private enum SourceRun {
        case verbatim(String)
        case inline([Atom])
    }

    static func split(_ source: String, checkCancellation: () throws -> Void = {}) throws -> [Piece] {
        try checkCancellation()
        var runs: [SourceRun] = []
        var atoms: [Atom] = []
        var keys: Set<Data> = []
        var cursor = source.startIndex
        var markdown = MarkdownBlocks()

        func saveInline() {
            guard !atoms.isEmpty else { return }
            runs.append(.inline(atoms))
            atoms = []
        }

        // 代码和引用定义直接取原文范围，正文才交给行内扫描。
        func consumeBlock() throws -> Bool {
            guard cursor < source.endIndex else { return false }
            try checkCancellation()
            let first = MarkdownLine(source, at: cursor)
            guard let block = markdown.start(at: first) else { return false }
            var end = first.next
            switch block {
            case .definition(let key):
                keys.insert(key)
            case .indented:
                var next = end
                while next < source.endIndex {
                    try checkCancellation()
                    var line = MarkdownLine(source, at: next)
                    next = line.next
                    guard line.enter(markdown.containers) == markdown.containers.count else { break }
                    if line.contents.isEmpty { continue }
                    guard line.indent >= 4 else { break }
                    end = next
                }
            case .fence(let fence):
                while end < source.endIndex {
                    try checkCancellation()
                    var line = MarkdownLine(source, at: end)
                    guard line.enter(markdown.containers) == markdown.containers.count else { break }
                    end = line.next
                    if fence.closes(with: line) { break }
                }
            }
            runs.append(.verbatim(String(source[cursor..<end])))
            cursor = end
            return true
        }

        while cursor < source.endIndex {
            if try consumeBlock() { continue }
            var skippedBlock = false
            var cancellation: (any Error)?
            syntax.enumerateMatches(
                in: source, options: .reportProgress, range: NSRange(cursor..., in: source)
            ) { match, _, stop in
                do {
                    try checkCancellation()
                    guard let match, let range = Range(match.range, in: source) else { return }
                    if cursor < range.lowerBound {
                        atoms.append(Atom(value: String(source[cursor..<range.lowerBound]), kind: .text))
                    }
                    let value = String(source[range])
                    let lineBreak = match.range(withName: "line").location != NSNotFound
                    let block = match.range(withName: "block").location != NSNotFound
                    let definitionLike = match.range(withName: "definitionLike").location != NSNotFound
                    if block, atoms.reversed().prefix(while: { $0.kind != .opaque })
                        .allSatisfy({ $0.value.allSatisfy(MarkdownLine.isIndent) }) {
                        let tail = MarkdownLine(source, at: range.upperBound)
                        markdown.inParagraph = !tail.contents.isEmpty
                    }
                    let multiline = value.unicodeScalars.contains(where: CharacterSet.newlines.contains)
                    if block && !multiline {
                        // 同一行的引用可跨过行内 HTML，模型切段仍保持原有边界。
                        atoms.append(Atom(value: value, kind: .opaque))
                    } else if lineBreak || block || definitionLike || multiline {
                        saveInline()
                        runs.append(.verbatim(value))
                    } else {
                        atoms.append(Atom(value: value, kind: .locked))
                    }
                    cursor = range.upperBound
                    if lineBreak, try consumeBlock() {
                        skippedBlock = true
                        stop.pointee = true
                    }
                } catch {
                    cancellation = error
                    stop.pointee = true
                }
            }
            if let cancellation { throw cancellation }
            if !skippedBlock { break }
        }
        try checkCancellation()
        if cursor < source.endIndex {
            atoms.append(Atom(value: String(source[cursor...]), kind: .text))
        }
        saveInline()

        // 定义可在引用之后出现。收齐键再生成提示标记和本地回填片段。
        var pieces: [Piece] = []
        for run in runs {
            try checkCancellation()
            switch run {
            case .verbatim(let value): pieces.append(.verbatim(value))
            case .inline(let atoms):
                appendLine(try resolvedReferences(in: atoms, keys: keys, checkCancellation: checkCancellation), to: &pieces)
            }
        }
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
