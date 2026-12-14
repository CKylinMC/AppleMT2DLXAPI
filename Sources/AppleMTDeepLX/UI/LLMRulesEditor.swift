import SwiftUI

struct LLMRulesEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rules: LLMRules
    @State private var editor: RuleDraft?
    @State private var error: String?

    private enum Tab: String, CaseIterable {
        case styles = "翻译风格", global = "全局提示", conditions = "条件提示", glossary = "术语表"
        var symbol: String {
            switch self {
            case .styles: "paintbrush"
            case .global: "globe"
            case .conditions: "text.magnifyingglass"
            case .glossary: "character.book.closed"
            }
        }
    }

    @State private var tab: Tab = .styles
    @State private var search = ""
    @State private var testing = false
    @State private var custom: TranslationStyle?
    let controller: LLMController
    let handler: DeepLXHandler

    init(controller: LLMController, handler: DeepLXHandler) {
        self.controller = controller
        self.handler = handler
        _rules = State(initialValue: controller.rules)
    }

    private var isFull: Bool { rules.glossary.count + rules.conditions.count >= LLMRules.maxRules }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("翻译规则").font(.title2.bold())
                Spacer()
                if tab == .styles { Button("新建风格…") { custom = .init(name: "", prompt: "") } }
                Button("试译草稿…") { testing = true }.disabled(controller.actual != .llm)
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        try controller.saveRules(rules)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 4) {
                    ForEach(Tab.allCases, id: \.self) { item in
                        Button { tab = item } label: {
                            Label(item.rawValue, systemImage: item.symbol)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(tab == item ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    }
                    Spacer()
                }.padding(10).frame(width: 152).background(.bar)
                Divider()
                Form {
                    if tab == .styles { styles }
                    if tab == .conditions || tab == .glossary {
                        TextField("搜索名称、匹配内容或提示", text: $search).textFieldStyle(.roundedBorder)
                        if isFull {
                            Text("已达到 \(LLMRules.maxRules) 条规则上限。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if tab == .glossary { glossary }
                    if tab == .global {
                        Section("全局提示词") {
                            Toggle("附加到每段模型翻译", isOn: $rules.globalEnabled)
                            promptEditor($rules.globalPrompt, title: "全局提示词")
                            examples($rules.globalPrompt)
                        }
                        Text("风格和全局提示会同时生效。试译可查看实际注入内容及因预算省略的提示。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if tab == .conditions { conditions }
                }.formStyle(.grouped)
            }
            if let error { Text(error).foregroundStyle(.red).padding() }
        }
        .frame(width: 740, height: 500)
        .onChange(of: tab) { search = ""; error = nil }
        .onChange(of: controller.rules.selectedStyleID) { rules.selectedStyleID = controller.rules.selectedStyleID }
        .sheet(item: $editor) { item in LLMRuleDetail(draft: item, commit: apply) }
        .sheet(item: $custom) { style in
            StyleEditor(style: style) { value in
                var list = rules.styles ?? []
                if let index = list.firstIndex(where: { $0.id == value.id }) { list[index] = value }
                else { list.append(value) }
                rules.styles = list
                rules.selectedStyleID = value.id
            }
        }
        .sheet(isPresented: $testing) { LLMTestView(controller: controller, handler: handler, draft: rules) }
    }

    @ViewBuilder private var styles: some View {
        Section("内置风格") {
            ForEach(TranslationStyle.presets) { style in
                Button {
                    rules.selectedStyleID = style.id
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: rules.style.id == style.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(rules.style.id == style.id ? Color.accentColor : Color.secondary)
                        Text(style.name).fontWeight(.medium)
                        Text(style.prompt.isEmpty ? "沿用模型默认表达，保留全局和条件提示。" : style.prompt)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        Section("当前选择 · \(rules.style.name)") {
            HStack {
                Button("复制为自定义…") { custom = .init(name: rules.style.name + " 副本", prompt: rules.style.prompt) }
            }
        }
        if let list = rules.styles, !list.isEmpty {
            Section("自定义风格") {
                ForEach(list) { style in
                    if let index = list.firstIndex(where: { $0.id == style.id }) {
                        HStack {
                            Button(style.name) { rules.selectedStyleID = style.id }.buttonStyle(.plain)
                            if rules.style.id == style.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                            Spacer()
                            Button("编辑") { custom = style }
                            Menu {
                                Button("复制") { custom = .init(name: style.name + " 副本", prompt: style.prompt) }
                                Button("上移") { rules.styles?.swapAt(index, index - 1) }.disabled(index == 0)
                                Button("下移") { rules.styles?.swapAt(index, index + 1) }.disabled(index == list.count - 1)
                                Button("删除", role: .destructive) {
                                    if rules.style.id == style.id { rules.selectedStyleID = nil }
                                    rules.styles?.remove(at: index)
                                }
                            } label: { Image(systemName: "ellipsis.circle") }.menuIndicator(.hidden)
                        }
                    }
                }
            }
        }
    }

    private var glossary: some View {
        Section("术语表") {
            Toggle("使用术语表", isOn: $rules.glossaryEnabled)
            ForEach(rules.glossary) { rule in
                if matches(rule.expression, rule.translation), let index = rules.glossary.firstIndex(where: { $0.id == rule.id }) {
                    ruleRow(title: rule.expression, detail: rule.preserve == true ? "保留原文" : rule.translation,
                            enabled: $rules.glossary[index].enabled, duplicate: { duplicate(RuleDraft(rule)) },
                            index: index, count: rules.glossary.count,
                            edit: { editor = RuleDraft(rule) },
                            move: { rules.glossary.swapAt(index, index + $0) },
                            delete: { rules.glossary.remove(at: index) })
                }
            }
            Button("添加术语…") { editor = RuleDraft(LLMRules.GlossaryRule()) }
                .disabled(isFull)
            Text("每条命中的术语列出本段所有不同的词面。提示预算有限，靠前的词条优先加入。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var conditions: some View {
        Section("条件提示词") {
            Toggle("使用条件提示词", isOn: $rules.conditionsEnabled)
            ForEach(rules.conditions) { rule in
                if matches(rule.name, rule.pattern, rule.prompt), let index = rules.conditions.firstIndex(where: { $0.id == rule.id }) {
                    ruleRow(title: rule.name, detail: rule.pattern, enabled: $rules.conditions[index].enabled,
                            duplicate: { duplicate(RuleDraft(rule)) },
                            index: index, count: rules.conditions.count,
                            edit: { editor = RuleDraft(rule) },
                            move: { rules.conditions.swapAt(index, index + $0) },
                            delete: { rules.conditions.remove(at: index) })
                }
            }
            Button("添加条件…") { editor = RuleDraft(LLMRules.ConditionRule()) }.disabled(isFull)
        }
    }

    private func matches(_ values: String...) -> Bool {
        search.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(search) }
    }

    private func duplicate(_ draft: RuleDraft) {
        var copy = draft
        copy.id = UUID()
        if copy.kind == .condition { copy.name += " 副本" }
        editor = copy
    }

    private func apply(_ item: RuleDraft) {
        switch item.kind {
        case .term:
            if let index = rules.glossary.firstIndex(where: { $0.id == item.id }) {
                rules.glossary[index] = item.term
            } else {
                rules.glossary.append(item.term)
            }
        case .condition:
            if let index = rules.conditions.firstIndex(where: { $0.id == item.id }) {
                rules.conditions[index] = item.condition
            } else {
                rules.conditions.append(item.condition)
            }
        }
    }

    private func ruleRow(
        title: String, detail: String, enabled: Binding<Bool>, duplicate: @escaping () -> Void, index: Int, count: Int,
        edit: @escaping () -> Void, move: @escaping (Int) -> Void, delete: @escaping () -> Void
    ) -> some View {
        HStack {
            Toggle(title, isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1)
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("编辑", action: edit).accessibilityLabel("编辑 \(title)")
            Menu {
                Button("复制", action: duplicate).disabled(isFull)
                Button("上移") { move(-1) }.disabled(index == 0)
                Button("下移") { move(1) }.disabled(index + 1 == count)
                Divider()
                Button("移除", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel("调整 \(title)")
            }
            .menuIndicator(.hidden)
        }
    }
}

private struct RuleDraft: Identifiable {
    enum Kind {
        case term, condition
    }

    var id: UUID
    let kind: Kind
    var enabled: Bool
    var expression: String
    var text: String
    var name: String
    var regex: Bool
    var caseSensitive: Bool
    var languages: LLMRules.LanguageRange
    var preserve = false

    init(_ term: LLMRules.GlossaryRule) {
        id = term.id
        kind = .term
        enabled = term.enabled
        expression = term.expression
        text = term.translation
        name = ""
        regex = term.isRegex
        caseSensitive = term.caseSensitive
        languages = term.languages
        preserve = term.preserve == true
    }

    init(_ condition: LLMRules.ConditionRule) {
        id = condition.id
        kind = .condition
        enabled = condition.enabled
        expression = condition.pattern
        text = condition.prompt
        name = condition.name
        regex = condition.isRegex ?? true
        caseSensitive = condition.caseSensitive ?? true
        languages = condition.languages
    }

    var term: LLMRules.GlossaryRule {
        .init(id: id, enabled: enabled, expression: expression, translation: text,
              isRegex: regex, caseSensitive: caseSensitive, languages: languages, preserve: preserve)
    }

    var condition: LLMRules.ConditionRule {
        .init(id: id, enabled: enabled, name: name, pattern: expression, prompt: text, languages: languages,
              isRegex: regex, caseSensitive: caseSensitive)
    }

    func compile() throws -> NSRegularExpression {
        switch kind {
        case .term: try LLMRules.compile(term).regex
        case .condition: try LLMRules.compile(condition).regex
        }
    }
}

private struct LLMRuleDetail: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RuleDraft
    @State private var sample = ""
    @State private var issue: String?
    let commit: (RuleDraft) -> Void

    init(draft: RuleDraft, commit: @escaping (RuleDraft) -> Void) {
        _draft = State(initialValue: draft)
        self.commit = commit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.kind == .term ? "编辑术语" : "编辑条件提示词").font(.title2.bold()).padding(18)
            Form {
                Section {
                    Toggle("启用", isOn: $draft.enabled)
                    Group {
                        Picker("匹配方式", selection: $draft.regex) {
                            Text("普通文本").tag(false)
                            Text("正则").tag(true)
                        }
                        Toggle("区分大小写", isOn: $draft.caseSensitive)
                    }
                    if draft.kind == .condition {
                        TextField("名称", text: $draft.name)
                    }
                    TextField(draft.regex ? "正则表达式" : "原文词条", text: $draft.expression)
                    if draft.kind == .term {
                        Picker("处理方式", selection: $draft.preserve) {
                            Text("指定译文").tag(false)
                            Text("保留原文").tag(true)
                        }
                        if !draft.preserve { TextField("目标译文", text: $draft.text) }
                    } else {
                        promptEditor($draft.text, title: "追加提示")
                        examples($draft.text)
                    }
                    if draft.regex {
                        Text(#"示例：(?i)phys\s*bone。支持字符类、锚点和分支；每个分支最多一个可变量词，如 * 或 +。"#)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("语言范围") {
                    languagePicker("源语言", value: $draft.languages.source)
                    languagePicker("目标语言", value: $draft.languages.target)
                }
                Section("匹配预览") {
                    TextField("输入一段原文", text: $sample)
                    if !sample.isEmpty {
                        if let regex = try? draft.compile(), sample.utf16.count <= LLMRules.maxMatchLength {
                            Text(highlight(sample, ranges: regex.matches(in: sample, range: NSRange(sample.startIndex..., in: sample)).map(\.range)))
                        }
                        Text(preview).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if let issue { Text(issue).foregroundStyle(.red).font(.footnote) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") {
                    do {
                        _ = try draft.compile()
                        commit(draft)
                        dismiss()
                    } catch {
                        issue = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(18)
        }
        .frame(width: 520, height: 510)
    }

    private var preview: String {
        guard sample.utf16.count <= LLMRules.maxMatchLength else { return "样例超过匹配长度上限。" }
        do {
            let regex = try draft.compile()
            let matches = regex.matches(in: sample, range: NSRange(sample.startIndex..., in: sample))
            if matches.isEmpty { return "未命中" }
            let examples = matches.prefix(8).compactMap { match in
                Range(match.range, in: sample).map { "「\(sample[$0])」 @ \(match.range.location)" }
            }
            return "命中 \(matches.count) 处：" + examples.joined(separator: "、")
        } catch {
            return error.localizedDescription
        }
    }

    private func languagePicker(_ title: String, value: Binding<String?>) -> some View {
        Picker(title, selection: value) {
            Text("不限").tag(String?.none)
            ForEach(LanguageCodes.validTargetCodes, id: \.self) { code in
                Text(LanguageCodes.displayName(for: code) + " · " + code).tag(String?.some(code))
                if draft.kind == .term, let wildcard = LLMRules.LanguageRange.regionalWildcard(for: code) {
                    Text(LanguageCodes.displayName(for: code) + "（已指定地区） · " + wildcard)
                        .tag(String?.some(wildcard))
                }
            }
        }
    }
}


@ViewBuilder
private func promptEditor(_ prompt: Binding<String>, title: String) -> some View {
    TextEditor(text: prompt).frame(minHeight: 88).accessibilityLabel(title)
    Text("\(prompt.wrappedValue.utf8.count) / \(LLMRules.maxFieldBytes) 字节")
        .font(.caption).foregroundStyle(prompt.wrappedValue.utf8.count > LLMRules.maxFieldBytes ? Color.red : Color.secondary)
}

private func examples(_ prompt: Binding<String>) -> some View {
    Menu("插入示例") {
        ForEach(["技术文章：使用软件工程领域的常用表达，区分客户端和服务端。",
                 "游戏文本：保留角色的说话习惯，界面操作使用简短动词。",
                 "商务邮件：称呼得体，保留日期、金额和承诺的语气。",
                 "社交媒体：使用日常短句，保留幽默、表情和原文语气。"], id: \.self) { example in
            Button(String(example.prefix(4))) {
                prompt.wrappedValue += (prompt.wrappedValue.isEmpty ? "" : "\n") + example
            }
        }
    }
}

private struct StyleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var style: TranslationStyle
    let save: (TranslationStyle) -> Void

    var body: some View {
        VStack(alignment: .leading) {
            Text("自定义风格").font(.headline)
            TextField("名称", text: $style.name)
            promptEditor($style.prompt, title: "风格提示词")
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") { save(style); dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled([style.name, style.prompt].contains {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.utf8.count > LLMRules.maxFieldBytes
                    })
            }
        }.padding(20).frame(width: 430, height: 280)
    }
}
