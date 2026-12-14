import SwiftUI

struct ModelProgress: View {
    let controller: LLMController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let item = controller.operation, item.id != controller.defaultID {
                Text(item.name).font(.headline)
            }
            switch controller.phase {
            case .inactive, .checking: status("正在检查本地模型…")
            case .downloading(let received, let total):
                ProgressView(value: Double(received), total: Double(total)) {
                    Text("正在下载")
                } currentValueLabel: {
                    Text("\(bytes(received)) / \(bytes(total))").monospacedDigit()
                }
            case .verifying: status("正在校验文件…")
            case .testing: status("正在验证模型…")
            case .removing: status("正在释放并删除模型…")
            case .paused: Text("已暂停").foregroundStyle(.secondary)
            case .failed(let message): Text(message).foregroundStyle(.red)
            case .ready: Label("模型已就绪", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .removed: Text("尚未下载 · 当前由 AppleMT 提供翻译").foregroundStyle(.secondary)
            }
            HStack {
                if controller.phase.isPreparing && !controller.replacing {
                    Button("暂停", action: controller.pause)
                    Button("取消", action: controller.cancelDownload)
                } else if controller.phase == .paused {
                    Button("继续", action: controller.resume)
                    Button("取消", action: controller.cancelDownload)
                } else if case .failed = controller.phase {
                    Button("重试", action: controller.resume)
                }
            }
        }
    }

    private func status(_ title: String) -> some View {
        HStack { ProgressView().controlSize(.small); Text(title) }
    }

    private func bytes(_ size: Int64) -> String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}

struct ModelBrowser: View {
    let controller: LLMController
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ModelHub.Filter()
    @State private var filtersVisible = false
    @State private var selection: String?
    @State private var matches: [LocalModel] = []
    @State private var rejected: [String: String] = [:]
    @State private var loading = false
    @State private var problem: String?
    @State private var card = AttributedString()
    @State private var delete: LocalModel?
    @State private var refresh = 0
    private var browsing: Bool { filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var local: [LocalModel] {
        controller.models.filter { $0.id == controller.defaultID || controller.isInstalled($0) || controller.hasPartial($0) }
    }
    private var selected: LocalModel? {
        (local + matches).first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("模型浏览器").font(.title2.bold())
                Spacer()
                Text("已下载 \(controller.installed.count) 个").foregroundStyle(.secondary)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding()
            Divider()
            HSplitView {
                sidebar.frame(minWidth: 260, idealWidth: 300, maxWidth: 330)
                VStack(alignment: .leading, spacing: 0) {
                    if let item = selected {
                        details(item)
                    } else if let id = selection, let reason = rejected[id] {
                        ContentUnavailableView(id, systemImage: "exclamationmark.triangle", description: Text(reason))
                    } else {
                        ContentUnavailableView("选择一个模型", systemImage: "cpu", description: Text("可直接输入组织名/模型名查找。"))
                    }
                    if controller.operation != nil && controller.phase != .removed {
                        Divider()
                        ModelProgress(controller: controller).padding()
                    }
                }.frame(minWidth: 390, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(minWidth: 720, idealWidth: 920, minHeight: 460, idealHeight: 640)
        .onAppear { selection = controller.defaultID }
        .task(id: Search(filter: filter, refresh: refresh)) { await search() }
        .task(id: selected?.revision) {
            card = AttributedString()
            if let item = selected, let text = try? await ModelHub.card(item), !Task.isCancelled {
                card = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                    ?? AttributedString(text)
            }
        }
        .confirmationDialog("删除 \(delete?.name ?? "")？", isPresented: Binding(
            get: { delete != nil }, set: { if !$0 { delete = nil } }), presenting: delete
        ) { model in
            Button("删除本地文件", role: .destructive) { controller.deleteModel(model) }
            Button("取消", role: .cancel) {}
        } message: { model in
            Text(model.id == controller.defaultID ? "已有任务结束后删除模型并切回 AppleMT，保留规则。" : "已有任务结束后删除此模型及其下载进度。")
        }
    }

    private struct Search: Equatable { let filter: ModelHub.Filter; let refresh: Int }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                TextField("搜索或输入组织名/模型名", text: $filter.query)
                    .textFieldStyle(.roundedBorder).onSubmit { refresh += 1 }
                HStack {
                    Picker("用途", selection: $filter.use) {
                        ForEach(ModelHub.Filter.Use.allCases, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden()
                    Button { filtersVisible.toggle() } label: {
                        Label("筛选", systemImage: "line.3.horizontal.decrease.circle")
                    }.popover(isPresented: $filtersVisible) { filters }
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                    Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }.help("刷新")
                }
            }.padding(12)
            List {
                if browsing {
                    Section("本机") {
                        ForEach(local) { item in row(item) }
                    }
                }
                Section(browsing ? "推荐模型" : "搜索结果") {
                    ForEach(matches.filter { item in !browsing || !local.contains(where: { $0.id == item.id }) }) {
                        item in row(item)
                    }
                    if !filter.compatible || ModelHub.validID(filter.query) {
                        ForEach(rejected.keys.sorted(), id: \.self) { id in
                            Button { selection = id } label: { Label(id, systemImage: "exclamationmark.circle") }.buttonStyle(.plain)
                        }
                    }
                    if !loading && matches.isEmpty && !browsing {
                        Text("没有匹配的模型，试试调整筛选。").foregroundStyle(.secondary)
                    }
                }
            }.listStyle(.sidebar)
            if let problem { Text(problem).font(.callout).foregroundStyle(.secondary).padding() }
        }
    }

    private var filters: some View {
        Form {
            Toggle("仅搜索 MLX", isOn: $filter.mlx)
            Toggle("仅显示通过兼容预检的模型", isOn: $filter.compatible)
            Picker("量化", selection: $filter.bits) {
                Text("不限").tag(0)
                ForEach([2, 3, 4, 5, 6, 8], id: \.self) { Text("\($0)-bit") }
            }
            Picker("参数量上限", selection: $filter.maxB) {
                Text("不限").tag(0)
                ForEach([2, 4, 8, 14, 32], id: \.self) { Text("\($0)B") }
            }
            Picker("下载大小", selection: $filter.maxGB) {
                Text("不限").tag(0)
                ForEach([1, 2, 4, 8, 16], id: \.self) { Text("≤ \($0) GB") }
            }
            Picker("排序", selection: $filter.sort) {
                ForEach(ModelHub.Filter.Sort.allCases, id: \.self) { Text($0.rawValue) }
            }
            Text("参数和量化按仓库名称筛选。输入完整仓库名可直接检查兼容性。").font(.footnote).foregroundStyle(.secondary)
            Button("恢复默认筛选") { filter = .init(query: filter.query) }
        }.padding().frame(width: 300)
    }

    private func row(_ item: LocalModel) -> some View {
        Button { selection = item.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(2)
                HStack {
                    Text(item.id.components(separatedBy: "/")[0])
                    Spacer()
                    if item.id == controller.defaultID { Text("默认") }
                    else if controller.isInstalled(item) { Image(systemName: "checkmark.circle") }
                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(8).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .background(selection == item.id ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func details(_ item: LocalModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.name).font(.title2.bold()).textSelection(.enabled)
            Text(item.id).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                if controller.isInstalled(item) {
                    if item.id != controller.defaultID && (!item.verified || item.translates) {
                        Button("设为默认") { controller.use(item) }.buttonStyle(.borderedProminent)
                    }
                    Button("打开目录") { NSWorkspace.shared.open(controller.directory(item)) }
                    Button("重新下载") { controller.download(item) }
                } else {
                    Button(controller.hasPartial(item) ? "继续下载" : "下载模型") { controller.download(item) }
                        .buttonStyle(.borderedProminent)
                }
                if controller.isInstalled(item) || controller.hasPartial(item) {
                    Button("删除…", role: .destructive) { delete = item }
                }
            }.disabled(controller.busy)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Label(item.verified ? (item.translates ? "已验证 · 文本生成和翻译" : "已验证 · 文本生成") : "通过预检 · 待本机验证",
                          systemImage: item.verified ? "checkmark.seal.fill" : "info.circle")
                        .foregroundStyle(item.verified ? Color.green : Color.secondary)
                    Text("\(item.summary) · \(item.architecture) · \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))")
                    if !item.languages.isEmpty { Text("语言：\(item.languages.joined(separator: "、"))") }
                    if let license = item.license { Text("许可证：\(license)") }
                    Link("在 Hugging Face 查看模型卡 ↗", destination: item.source.appending(path: "tree/\(item.revision)"))
                    if !card.characters.isEmpty {
                        Divider()
                        Text(card).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(20).frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func search() async {
        let criteria = filter
        let direct = ModelHub.validID(criteria.query)
        if browsing { selection = controller.defaultID } else { selection = nil }
        matches = []
        rejected = [:]
        problem = nil
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(350))
            let ids = browsing ? LocalModel.recommended : try await ModelHub.search(criteria)
            for id in ids {
                try Task.checkCancellation()
                if browsing && (!criteria.accepts(id) || local.contains(where: { $0.id == id })) { continue }
                do {
                    let model: LocalModel
                    if let saved = local.first(where: { $0.id == id }) { model = saved }
                    else { model = try await ModelHub.inspect(id) }
                    try Task.checkCancellation()
                    if !direct {
                        if criteria.maxGB > 0 && model.size > Int64(criteria.maxGB) * 1_000_000_000 { continue }
                        if browsing && criteria.use != .all && (criteria.use == .chat) != model.generic { continue }
                    }
                    matches.append(model)
                    if !browsing && matches.count == 1 { selection = id }
                } catch {
                    try Task.checkCancellation()
                    rejected[id] = error.localizedDescription
                    if direct { selection = id }
                    if error is ModelHub.MetadataTooLarge, criteria.compatible, !direct {
                        problem = "已跳过 \(id)：\(error.localizedDescription)"
                    }
                    if error is URLError { problem = "网络不可用。仍可管理已下载模型。"; break }
                }
            }
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}
