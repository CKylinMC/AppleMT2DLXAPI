import SwiftUI

struct LLMRulesEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rules: LLMRules
    @State private var editor: RuleDraft?
    @State private var error: String?

    let save: (LLMRules) throws -> Void

    init(rules: LLMRules, save: @escaping (LLMRules) throws -> Void) {
        _rules = State(initialValue: rules)
        self.save = save
    }

    private var isFull: Bool { rules.glossary.count + rules.conditions.count >= LLMRules.maxRules }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("LLMMT 翻译规则").font(.title2.bold()).padding(18)
            Form {
                Section("术语表") {
                    Toggle("使用术语表", isOn: $rules.glossaryEnabled)
                    ForEach(rules.glossary) { rule in
                        if let index = rules.glossary.firstIndex(where: { $0.id == rule.id }) {
                            ruleRow(title: rule.expression, detail: rule.translation, enabled: rule.enabled,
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
                Section("全局提示词") {
                    Toggle("附加到每段模型翻译", isOn: $rules.globalEnabled)
                    TextEditor(text: $rules.globalPrompt)
                        .frame(height: 66)
                        .accessibilityLabel("全局提示词")
                }
                Section("条件提示词") {
                    Toggle("使用条件提示词", isOn: $rules.conditionsEnabled)
                    ForEach(rules.conditions) { rule in
                        if let index = rules.conditions.firstIndex(where: { $0.id == rule.id }) {
                            ruleRow(title: rule.name, detail: rule.pattern, enabled: rule.enabled,
                                    index: index, count: rules.conditions.count,
                                    edit: { editor = RuleDraft(rule) },
                                    move: { rules.conditions.swapAt(index, index + $0) },
                                    delete: { rules.conditions.remove(at: index) })
                        }
                    }
                    Button("添加条件…") { editor = RuleDraft(LLMRules.ConditionRule()) }.disabled(isFull)
                }
                if isFull {
                    Text("已达到 \(LLMRules.maxRules) 条规则上限。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            if let error { Text(error).foregroundStyle(.red).padding(.horizontal, 18) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        try save(rules)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(18)
        }
        .frame(width: 600, height: 530)
        .sheet(item: $editor) { item in
            LLMRuleDetail(draft: item, commit: apply)
        }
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
        title: String, detail: String, enabled: Bool, index: Int, count: Int,
        edit: @escaping () -> Void, move: @escaping (Int) -> Void, delete: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title + (enabled ? "" : "（停用）")).lineLimit(1)
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("编辑", action: edit).accessibilityLabel("编辑 \(title)")
            Menu {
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

    let id: UUID
    let kind: Kind
    var enabled: Bool
    var expression: String
    var text: String
    var name: String
    var regex: Bool
    var caseSensitive: Bool
    var languages: LLMRules.LanguageRange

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
    }

    init(_ condition: LLMRules.ConditionRule) {
        id = condition.id
        kind = .condition
        enabled = condition.enabled
        expression = condition.pattern
        text = condition.prompt
        name = condition.name
        regex = true
        caseSensitive = true
        languages = condition.languages
    }

    var term: LLMRules.GlossaryRule {
        .init(id: id, enabled: enabled, expression: expression, translation: text,
              isRegex: regex, caseSensitive: caseSensitive, languages: languages)
    }

    var condition: LLMRules.ConditionRule {
        .init(id: id, enabled: enabled, name: name, pattern: expression, prompt: text, languages: languages)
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
                    if draft.kind == .term {
                        Picker("匹配方式", selection: $draft.regex) {
                            Text("普通文本").tag(false)
                            Text("正则").tag(true)
                        }
                        Toggle("区分大小写", isOn: $draft.caseSensitive)
                    } else {
                        TextField("名称", text: $draft.name)
                    }
                    TextField(draft.regex ? "正则表达式" : "原文词条", text: $draft.expression)
                    if draft.kind == .term {
                        TextField("目标译文", text: $draft.text)
                    } else {
                        TextField("追加提示", text: $draft.text, axis: .vertical).lineLimit(2...4)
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
        .frame(width: 480, height: 480)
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
