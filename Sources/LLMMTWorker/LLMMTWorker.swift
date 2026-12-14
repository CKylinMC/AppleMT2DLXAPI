import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

@main
enum LLMMTWorker {
    static func main() async {
        guard CommandLine.arguments.count >= 2 else { return }
        if CommandLine.arguments[1] == "--check-config" {
            struct Config: Decodable { let model_type: String }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let config = try? JSONDecoder().decode(Config.self, from: data),
                  await LLMModelFactory.shared.typeRegistry.contains(config.model_type, configuration: data)
            else { exit(1) }
            return
        }
        let directory = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let reportTokenIDs = CommandLine.arguments.dropFirst(2).contains("--token-ids")
        let stdin = FileHandle.standardInput
        let stdout = FileHandle.standardOutput
        // The parent may cancel a request / leave while the worker is writing.
        signal(SIGPIPE, SIG_IGN)
        var model: ModelContainer?
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        while let line = readLine() {
            do {
                let request = try decoder.decode(LLMWorkerRequest.self, from: Data(line.utf8))
                let active: ModelContainer
                if let model {
                    active = model
                } else {
                    // 不让 Metal 的空闲缓存挤占服务峰值；整个进程退出时一并释放权重。
                    Memory.cacheLimit = 384 * 1024 * 1024
                    active = try await LLMModelFactory.shared.loadContainer(
                        from: directory, using: LocalTokenizerLoader())
                    model = active
                }
                let reply = try await active.perform(values: request) { context, request in
                    let messages = request.messages ?? [ChatMessage(role: "user", content: request.prompt)]
                    let ids = try context.tokenizer.applyChatTemplate(
                        messages: messages.map { ["role": $0.role, "content": $0.content] })
                    guard ids.count <= 4096 else { return LLMWorkerReply(stop: .inputTooLong) }
                    let eos = context.tokenizer.eosTokenId
                    let stream = try generateTokens(
                        input: LMInput(tokens: MLXArray(ids)),
                        parameters: GenerateParameters(
                            maxTokens: request.maxTokens, temperature: request.temperature ?? (request.greedy ? 0 : 0.7),
                            topP: request.topP ?? 0.6, topK: request.messages == nil ? 20 : 0,
                            repetitionPenalty: request.greedy || request.messages != nil ? nil : 1.05),
                        context: context, includeStopToken: true)
                    var output: [Int] = []
                    var info: GenerateCompletionInfo?
                    var decoder = context.tokenizer.makeStreamingDetokenizer()
                    let streaming = request.stream == true
                    func send(_ text: String?) throws {
                        guard let text, !text.isEmpty else { return }
                        let frame = LLMWorkerReply(stop: .end, delta: text)
                        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(frame) + Data([10]))
                    }
                    for await event in stream {
                        if let token = event.token {
                            // 延后一枚，确保末尾的模型专用结束符不会进入增量输出。
                            if streaming, let previous = output.last {
                                decoder.append(token: previous)
                                try send(decoder.next())
                            }
                            output.append(token)
                        }
                        if let result = event.info { info = result }
                    }
                    let reason: LLMWorkerReply.Stop = switch info?.stopReason {
                    case .stop where !output.isEmpty && (output.last == eos || output.last != context.tokenizer.unknownTokenId): .end
                    case .length: .limit
                    default: .failure
                    }
                    if reason == .end { output.removeLast() }
                    if streaming {
                        if reason == .limit, let last = output.last { decoder.append(token: last) }
                        try send(decoder.finish())
                    }
                    let speed = info.map { Double(output.count) / $0.generateTime }
                    return LLMWorkerReply(
                        text: context.tokenizer.decode(tokenIds: output, skipSpecialTokens: true),
                        stop: reason, inputTokens: ids.count, outputTokens: output.count,
                        tokensPerSecond: speed?.isFinite == true ? speed : nil,
                        promptTokens: reportTokenIDs ? ids : nil)
                }
                try stdout.write(contentsOf: encoder.encode(reply) + Data([10]))
            } catch {
                // 仅返回固定错误；库错误可能包含传入的数据。
                guard let frame = try? encoder.encode(LLMWorkerReply(stop: .failure)),
                      (try? stdout.write(contentsOf: frame + Data([10]))) != nil else { break }
            }
        }
        try? stdin.close()
    }
}

private struct LocalTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        try LocalTokenizer(tokenizer: await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct LocalTokenizer: MLXLMCommon.Tokenizer {
    let tokenizer: any Tokenizers.Tokenizer

    var bosToken: String? { tokenizer.bosToken }
    var eosToken: String? { tokenizer.eosToken }
    var unknownToken: String? { tokenizer.unknownToken }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        tokenizer.encode(text: text, addSpecialTokens: addSpecialTokens)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenizer.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try tokenizer.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
