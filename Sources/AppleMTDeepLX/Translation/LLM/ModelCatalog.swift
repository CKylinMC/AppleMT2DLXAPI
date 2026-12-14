import Foundation

/// 仓库名用于客户端寻址；磁盘和推理队列始终使用已解析的 revision。
struct LocalModel: Codable, Identifiable, Equatable, Sendable {
    static let builtin = LocalModel(id: "PageEcho/Hy-MT3-1.8B-MLX-4bit",
                                    revision: LLMModelStore.revision, assets: LLMModelStore.manifest,
                                    architecture: "hunyuan_v1_dense", summary: "内置推荐 · 轻量多语言翻译",
                                    license: "Apache-2.0", languages: ["多语言"])
    static let recommended = [builtin.id, "mlx-community/Hy-MT2-7B-4bit", "mlx-community/Qwen2.5-1.5B-Instruct-4bit"]
    let id: String
    let revision: String
    let assets: [LLMModelStore.Asset]
    let architecture: String
    var summary = ""
    var license: String?
    var languages: [String] = []
    var verified = false
    var translates = false
    var generic: Bool { !architecture.hasPrefix("hunyuan") }
    var name: String { id.split(separator: "/").last.map(String.init) ?? id }
    var size: Int64 { assets.reduce(0) { $0 + $1.bytes } }
    var source: URL { URL(string: "https://huggingface.co")!.appending(path: id) }

    func store(in base: LLMModelStore) -> LLMModelStore {
        if id == Self.builtin.id { return base }
        return LLMModelStore(root: base.root.appending(path: id), assets: assets,
                             downloadBase: source.appending(path: "resolve/\(revision)"), version: revision)
    }
}

enum ModelHub {
    struct Problem: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
        init(_ reason: String) { self.reason = reason }
    }

    struct Filter: Equatable {
        enum Use: String, CaseIterable { case translation = "翻译", chat = "通用对话", all = "全部文本" }
        enum Sort: String, CaseIterable { case relevance = "相关性", downloads = "下载量", latest = "最近更新" }
        var query = ""
        var use = Use.translation
        var sort = Sort.relevance
        var compatible = true
        var mlx = true
        var bits = 0
        var maxGB = 0
        var maxB = 0

        func accepts(_ id: String) -> Bool {
            let name = id.lowercased()
            if bits > 0 && !name.contains("\(bits)bit") && !name.contains("\(bits)-bit") { return false }
            if maxB > 0 {
                guard let range = name.range(of: #"[0-9]+(?:\.[0-9]+)?b\b"#, options: .regularExpression),
                      let size = Double(name[range].dropLast()), size <= Double(maxB) else { return false }
            }
            return true
        }
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$"#,
                 options: .regularExpression) != nil && !id.contains("..")
    }

    private static let hub = URL(string: "https://huggingface.co")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    enum Metadata: String, Sendable {
        case search = "搜索结果"
        case repository = "仓库文件清单"
        case config = "config.json"
        case tokenizer = "tokenizer_config.json"
        case index = "model.safetensors.index.json"
        case card = "README.md"

        var limit: Int {
            switch self {
            case .search: 2 * 1024 * 1024
            case .repository, .tokenizer: 4 * 1024 * 1024
            case .config: 1024 * 1024
            case .index: 8 * 1024 * 1024
            case .card: 32 * 1024
            }
        }

        func checkSize(_ bytes: Int64?) throws {
            if self != .card, let bytes, bytes > limit { throw MetadataTooLarge(resource: self) }
        }
    }

    struct MetadataTooLarge: LocalizedError {
        let resource: Metadata
        var errorDescription: String? {
            "\(resource.rawValue) 超过 \(resource.limit / (1024 * 1024)) MiB 读取上限。"
        }
    }

    static func data(_ url: URL, resource: Metadata, session: URLSession = session) async throws -> Data {
        try Task.checkCancellation()
        let limit = resource.limit
        var request = URLRequest(url: url)
        if resource == .card { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 || (resource == .card && status == 206) else {
            throw Problem("无法读取公开模型或文件：\(url.lastPathComponent)")
        }
        try resource.checkSize(response.expectedContentLength)
        // 响应可能分块、压缩或忽略 Range，以实际收到的解码字节为准。
        return try await withTaskCancellationHandler {
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw MetadataTooLarge(resource: resource) }
                data.append(byte)
                if resource == .card && data.count == limit { break }
            }
            try Task.checkCancellation()
            return data
        } onCancel: {
            bytes.task.cancel()
        }
    }

    static func search(_ filter: Filter) async throws -> [String] {
        let text = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if validID(text) { return [text] }
        var query = [URLQueryItem(name: "search", value: text), .init(name: "limit", value: "30"),
                     .init(name: "gated", value: "false")]
        if filter.mlx { query.append(.init(name: "filter", value: "mlx")) }
        if filter.use != .all {
            query.append(.init(name: "pipeline_tag", value: filter.use == .translation ? "translation" : "text-generation"))
        }
        if filter.sort != .relevance {
            query.append(.init(name: "sort", value: filter.sort == .downloads ? "downloads" : "lastModified"))
            query.append(.init(name: "direction", value: "-1"))
        }
        struct Item: Decodable { let id: String }
        let result = try await data(hub.appending(path: "api/models").appending(queryItems: query), resource: .search)
        return try JSONDecoder().decode([Item].self, from: result).map(\.id).filter(filter.accepts)
    }

    struct Info: Decodable {
        struct File: Decodable {
            struct LFS: Decodable { let sha256: String }
            let rfilename: String
            let size: Int64?
            let lfs: LFS?
        }
        let sha: String
        let tags: [String]
        let siblings: [File]
        let pipeline_tag: String?
        let gated: Bool?
        let config: Config?
        struct Config: Decodable { let model_type: String? }
    }

    static func inspect(_ id: String) async throws -> LocalModel {
        if id == LocalModel.builtin.id { return .builtin }
        guard validID(id) else { throw Problem("请输入组织名/模型名。") }
        let url = hub.appending(path: "api/models/\(id)").appending(queryItems: [.init(name: "blobs", value: "true")])
        let info = try JSONDecoder().decode(Info.self, from: await data(url, resource: .repository))
        guard info.gated != true, info.tags.contains("mlx"),
              info.sha.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil,
              ["translation", "text-generation", nil].contains(info.pipeline_tag) else {
            throw Problem("需要公开免授权的 MLX 文本模型。")
        }
        let base = hub.appending(path: "\(id)/resolve/\(info.sha)")
        let files = Set(info.siblings.map(\.rfilename))
        guard files.isSuperset(of: ["config.json", "tokenizer.json", "tokenizer_config.json"]) else {
            throw Problem("缺少模型配置或分词器。")
        }
        for resource in [Metadata.config, .tokenizer, .index] {
            try resource.checkSize(info.siblings.first { $0.rfilename == resource.rawValue }?.size)
        }
        let config = try await data(base.appending(path: Metadata.config.rawValue), resource: .config)
        let parsed = try JSONDecoder().decode(Info.Config.self, from: config)
        guard let type = parsed.model_type, try await supports(config) else {
            throw Problem("当前 MLX 运行时未支持此架构：\(parsed.model_type ?? "未知")")
        }
        if !files.contains("chat_template.jinja") {
            let tokenizer = try await data(base.appending(path: Metadata.tokenizer.rawValue), resource: .tokenizer)
            guard let object = try JSONSerialization.jsonObject(with: tokenizer) as? [String: Any],
                  object["chat_template"] != nil else { throw Problem("缺少对话模板。") }
        }
        var weights: Set<String> = ["model.safetensors"]
        if files.contains("model.safetensors.index.json") {
            struct Index: Decodable { let weight_map: [String: String] }
            let index = try await data(base.appending(path: Metadata.index.rawValue), resource: .index)
            weights = Set(try JSONDecoder().decode(Index.self, from: index).weight_map.values)
        }
        guard !weights.isEmpty, weights.isSubset(of: files),
              weights.allSatisfy({ $0.range(of: #"^[\w.-]+\.safetensors$"#, options: .regularExpression) != nil })
        else { throw Problem("权重分片不完整或格式不受支持。") }
        let needed = weights.union(["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json",
                                    "chat_template.jinja", "added_tokens.json", "special_tokens_map.json",
                                    "model.safetensors.index.json", "vocab.json", "merges.txt", "LICENSE", "LICENSE.txt"])
        let assets = try info.siblings.filter { needed.contains($0.rfilename) }.map { file in
            guard let size = file.size, size > 0, !weights.contains(file.rfilename) || file.lfs != nil else {
                throw Problem("缺少文件大小或权重校验信息。")
            }
            return LLMModelStore.Asset(name: file.rfilename, bytes: size, sha256: file.lfs?.sha256)
        }
        return LocalModel(id: id, revision: info.sha, assets: assets, architecture: type,
                          summary: info.pipeline_tag == "translation" ? "翻译专用" : "文本生成",
                          license: info.tags.first { $0.hasPrefix("license:") }?.replacingOccurrences(of: "license:", with: ""),
                          languages: info.tags.filter { $0.count == 2 || $0 == "multilingual" })
    }

    static func card(_ model: LocalModel) async throws -> String {
        let content = try await data(model.source.appending(path: "resolve/\(model.revision)/README.md"), resource: .card)
        var text = String(decoding: content, as: UTF8.self)
        if text.hasPrefix("---"), let end = text.range(of: "\n---") { text.removeSubrange(..<end.upperBound) }
        // 摘要保留介绍段落；长表格和示例代码可从模型卡查看。
        var paragraphs = [String]()
        for part in text.components(separatedBy: "\n\n") {
            let body = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, !["#", "|", "<", "![", "[![", "~~~"].contains(where: body.hasPrefix) else { continue }
            if body.hasPrefix("```") { break }
            paragraphs.append(body.replacingOccurrences(of: "\n", with: " "))
            if paragraphs.count == 4 { break }
        }
        return paragraphs.joined(separator: "\n\n")
    }

    // MLX 仅链接进 arm64 辅助进程；检查架构时无需加载权重。
    private static func supports(_ config: Data) async throws -> Bool {
        try await Task.detached {
            let process = Process()
            let input = Pipe()
            process.executableURL = LLMWorkerClient.executableURL
            process.arguments = ["--check-config"]
            process.standardInput = input
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: config)
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }
}
