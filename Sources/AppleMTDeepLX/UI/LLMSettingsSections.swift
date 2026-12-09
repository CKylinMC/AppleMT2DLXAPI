import SwiftUI

struct LLMSettingsSections: View {
    @Bindable var controller: LLMController
    let handler: DeepLXHandler

    @State private var confirmDelete = false
    @State private var showRules = false
    @State private var showTest = false

    var body: some View {
        model
        Section("语言和规则") {
            LabeledContent("默认输出", value: controller.systemTarget.map {
                "系统语言（\(LanguageCodes.displayName(for: $0.code) == $0.code ? $0.name : LanguageCodes.displayName(for: $0.code))）"
            } ?? "请在客户端指定目标语")
            Toggle("向模型传递显式源语言", isOn: $controller.passExplicitSource)
            LabeledContent("已保存规则") {
                Text("\(controller.rules.glossary.count) 条术语 · \(controller.rules.conditions.count) 条条件提示")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("编辑规则…") { showRules = true }
                Button("测试翻译…") { showTest = true }
            }
            if let error = controller.ruleLoadIssue {
                Text(error).font(.footnote).foregroundStyle(.red)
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
        .sheet(isPresented: $showRules) {
            LLMRulesEditor(rules: controller.rules, save: controller.saveRules)
        }
        .sheet(isPresented: $showTest) {
            LLMTestView(controller: controller, handler: handler)
        }
    }

    private var model: some View {
        Section("本地模型") {
            LabeledContent("模型", value: "Hy-MT3 1.8B · MLX 4-bit")
            switch controller.phase {
            case .inactive, .checking:
                status("正在检查本地模型…")
            case .downloading(let received, let total):
                ProgressView(value: Double(received), total: Double(total)) {
                    Text("正在下载模型")
                } currentValueLabel: {
                    Text("\(bytes(received)) / \(bytes(total))")
                        .monospacedDigit()
                }
            case .verifying:
                status("正在校验模型文件…")
            case .testing:
                status("正在测试模型…")
            case .ready:
                LabeledContent("状态", value: "模型已就绪")
            case .paused:
                LabeledContent("状态", value: "准备已暂停")
            case .failed(let message):
                Text(message).foregroundStyle(.red).font(.callout)
            case .removing:
                status("正在结束已有翻译并删除模型…")
            case .removed:
                LabeledContent("状态", value: "模型已删除")
            }
            HStack {
                if controller.phase.isPreparing {
                    Button("暂停") { controller.pause() }
                    Button("取消") { controller.select(.apple) }
                } else {
                    switch controller.phase {
                    case .paused: Button("继续准备") { controller.resume() }
                    case .failed: Button("重试") { controller.resume() }
                    case .removed: Button("下载模型") { controller.resume() }
                    default: EmptyView()
                    }
                }
                if !controller.phase.isPreparing && controller.phase != .removed && controller.phase != .removing {
                    Button("删除模型…", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Link("模型来源", destination: LLMModelStore.source.appending(path: "tree/\(LLMModelStore.revision)"))
            }
            Text("下载约 1 GB。推理使用额外的统一内存，译文处理全程在此 Mac 完成。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .confirmationDialog("删除已下载的模型？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除模型", role: .destructive) { controller.deleteModel() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("新请求会使用 AppleMT，已有翻译完成后释放模型空间。术语和提示词仍会保留。")
        }
    }

    private func status(_ title: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(title)
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

struct LLMTestView: View {
    let controller: LLMController
    let handler: DeepLXHandler

    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var target = ""
    @State private var text = ""
    @State private var result: DeepLXHandler.TestOutput?
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("测试翻译").font(.title2.bold())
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
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if let result {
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
                if let task {
                    ProgressView().controlSize(.small)
                    Button("取消测试") { task.cancel() }
                } else {
                    Button("翻译", action: run).keyboardShortcut(.defaultAction)
                        .disabled(text.isEmpty)
                }
            }
            .padding(18)
        }
        .frame(width: 600, height: 530)
        .onDisappear { task?.cancel() }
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
        error = nil
        result = nil
        task = Task {
            defer { task = nil }
            do {
                let value = try await handler.testTranslation(text: input, source: source, target: target)
                if !Task.isCancelled { result = value }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct DiagnosticDisclosure: View {
    let paragraph: LLMParagraphDiagnostic

    var body: some View {
        DisclosureGroup("第 \(paragraph.id + 1) 段 · \(paragraph.route.rawValue) · \(paragraph.source.origin.rawValue)") {
            Text(paragraph.original).textSelection(.enabled)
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
