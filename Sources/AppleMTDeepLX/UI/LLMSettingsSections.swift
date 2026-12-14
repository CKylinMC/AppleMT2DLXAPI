import SwiftUI

struct LLMSettingsSections: View {
    @Bindable var controller: LLMController
    let handler: DeepLXHandler

    @Environment(SettingsWindowController.self) private var window
    @State private var showBrowser = false
    @State private var showTest = false

    var body: some View {
        model
        Section("语言和规则") {
            Picker("翻译风格", selection: Binding(get: { controller.rules.style.id }, set: controller.selectStyle)) {
                ForEach(controller.rules.allStyles) { Text($0.name).tag($0.id) }
            }.disabled(controller.ruleLoadIssue != nil)
            LabeledContent("默认输出", value: controller.systemTarget.map {
                "系统语言（\(LanguageCodes.displayName(for: $0.code) == $0.code ? $0.name : LanguageCodes.displayName(for: $0.code))）"
            } ?? "请在客户端指定目标语")
            Toggle("向模型传递显式源语言", isOn: $controller.passExplicitSource)
            LabeledContent("已保存规则") {
                Text("\(controller.rules.glossary.count) 条术语 · \(controller.rules.conditions.count) 条条件提示")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("风格与规则…") { window.showRules = true }
                Button("测试翻译…") { showTest = true }
            }
            if let error = controller.ruleLoadIssue {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        Section("翻译缓存") {
            Toggle("缓存 DeepLX 翻译结果", isOn: $controller.cacheEnabled)
            if controller.cacheEnabled {
                let cache = controller.cache
                LabeledContent("有效期", value: "2 小时 · 退出即清空")
                LabeledContent("已缓存", value: "\(cache.count) 条 · \(bytes(Int64(cache.bytes))) / 64 MiB")
                HStack {
                    Text("缓存命中率")
                    Spacer()
                    Text(cache.requests == 0 ? "—" : (Double(cache.hits) / Double(cache.requests)).formatted(.percent.precision(.fractionLength(1))))
                        .foregroundStyle(.secondary)
                    Button("清空缓存") { cache.clear() }
                }
            }
        }
        Section("翻译队列") {
            LabeledContent("队列容量", value: "1 个执行 · 最多 \(LLMQueue.defaultQueueLimit) 个等待")
            Stepper("排队超时：\(controller.queueTimeoutSeconds) 秒",
                    value: $controller.queueTimeoutSeconds, in: LLMController.timeoutRange)
            Stepper("执行超时：\(controller.executionTimeoutSeconds) 秒",
                    value: $controller.executionTimeoutSeconds, in: LLMController.timeoutRange)
            Text("执行时限从出队起算，含预处理、模型载入和重试。空闲 30 秒后卸载模型。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showBrowser) {
            ModelBrowser(controller: controller)
        }
        .sheet(isPresented: $showTest) {
            LLMTestView(controller: controller, handler: handler)
        }
    }

    private var model: some View {
        Section("本地模型") {
            let item = controller.current
            LabeledContent("默认模型") {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if item.id == LocalModel.builtin.id { Text("推荐").font(.caption).foregroundStyle(Color.accentColor) }
            }
            ModelProgress(controller: controller)
            HStack {
                if !controller.busy && !controller.isInstalled(item) && controller.phase != .paused {
                    Button("下载模型 · \(bytes(item.size))") { controller.download(item) }
                        .buttonStyle(.borderedProminent)
                }
                Button("浏览和管理模型…") { showBrowser = true }
                Spacer()
                if item.id != LocalModel.builtin.id {
                    Button("恢复内置模型") { controller.use(.builtin) }.disabled(controller.busy)
                }
            }
            Text("模型下载后可离线使用。准备期间由当前可用引擎继续服务。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

struct LLMTestView: View {
    let controller: LLMController
    let handler: DeepLXHandler
    var draft: LLMRules? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var target = ""
    @State private var text = ""
    @State private var testRun = TranslationTestRun()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(draft == nil ? "测试翻译" : "试译 · 未保存的规则").font(.title2.bold())
                Spacer()
                Text("当前服务：\(controller.actual.rawValue)").foregroundStyle(.secondary)
            }
            .padding(18)

            Form {
                Section("请求") {
                    HStack {
                        languagePicker("源语言", automatic: "自动检测", value: $source)
                        languagePicker("目标语言", automatic: "使用当前引擎默认", value: $target)
                    }
                    TextEditor(text: $text)
                        .frame(height: 90)
                        .accessibilityLabel("待译文本")
                }
                if let error = testRun.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if let result = testRun.result {
                    Section("结果 · \(result.engine.rawValue) → \(result.target)") {
                        Text(result.translation.results.first?.text ?? "")
                            .textSelection(.enabled)
                    }
                    if !result.translation.diagnostics.isEmpty {
                        Section("逐段诊断") {
                            ForEach(result.translation.diagnostics) { paragraph in
                                DiagnosticDisclosure(paragraph: paragraph)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if testRun.isRunning {
                    ProgressView().controlSize(.small)
                    Button("取消测试", action: testRun.cancel)
                } else {
                    Button("翻译", action: run).keyboardShortcut(.defaultAction)
                        .disabled(text.isEmpty)
                }
            }
            .padding(18)
        }
        .frame(width: 600, height: 530)
        .onDisappear(perform: testRun.cancel)
    }

    private func languagePicker(_ label: String, automatic: String, value: Binding<String>) -> some View {
        Picker(label, selection: value) {
            Text(automatic).tag("")
            ForEach(LanguageCodes.validTargetCodes, id: \.self) { code in
                Text(LanguageCodes.displayName(for: code) + " · " + code).tag(code)
            }
        }
    }

    private func run() {
        let input = text
        let source = source.isEmpty ? nil : source
        let target = target.isEmpty ? nil : target
        testRun.start { [handler, draft] in
            try await handler.testTranslation(text: input, source: source, target: target, draft: draft)
        }
    }
}

private struct DiagnosticDisclosure: View {
    let paragraph: LLMParagraphDiagnostic

    var body: some View {
        DisclosureGroup("第 \(paragraph.id + 1) 段 · \(paragraph.route.rawValue) · \(paragraph.source.origin.rawValue)") {
            Text(highlight(paragraph.original, ranges: paragraph.hints.flatMap(\.ranges))).textSelection(.enabled)
            if paragraph.skippedMatching {
                Text("本段超过 \(LLMRules.maxMatchLength) 个 UTF-16 单元，未匹配术语和条件规则。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(paragraph.hints) { hint in
                VStack(alignment: .leading, spacing: 3) {
                    Text(hint.label + (hint.included ? "" : "（提示预算已满，已省略）")).fontWeight(.medium)
                    Text(hint.content).foregroundStyle(.secondary).textSelection(.enabled)
                    if !hint.ranges.isEmpty {
                        Text(matches(hint)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if let prompt = paragraph.prompt {
                DisclosureGroup("实际模型提示") {
                    Text(prompt).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }

    private func matches(_ hint: LLMParagraphDiagnostic.Hint) -> String {
        let ranges = hint.ranges.map { "\($0.location)..<\($0.location + $0.length)" }
        return "命中范围（UTF-16）：" + ranges.joined(separator: "、")
    }
}

func highlight(_ text: String, ranges: [NSRange]) -> AttributedString {
    var result = AttributedString(text)
    for range in ranges {
        if let sourceRange = Range(range, in: text), let span = Range(sourceRange, in: result) {
            result[span].backgroundColor = Color.accentColor.opacity(0.22)
        }
    }
    return result
}
