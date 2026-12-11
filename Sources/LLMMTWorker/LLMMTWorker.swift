import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

@main
enum LLMMTWorker {
    static func main() async {
        guard CommandLine.arguments.count >= 2 else { return }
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
                    let ids = try context.tokenizer.applyChatTemplate(
                        messages: [["role": "user", "content": request.prompt]])
                    guard ids.count <= 4096 else { return LLMWorkerReply(stop: .inputTooLong) }
                    let eos = context.tokenizer.eosTokenId
                    let stream = try generateTokens(
                        input: LMInput(tokens: MLXArray(ids)),
                        parameters: GenerateParameters(
                            maxTokens: request.maxTokens, temperature: request.greedy ? 0 : 0.7,
                            topP: 0.6, topK: 20, repetitionPenalty: request.greedy ? nil : 1.05),
                        context: context, includeStopToken: true)
                    var output: [Int] = []
                    var info: GenerateCompletionInfo?
                    for await event in stream {
                        if let token = event.token { output.append(token) }
                        if let result = event.info { info = result }
                    }
                    let reason: LLMWorkerReply.Stop = switch info?.stopReason {
                    case .stop where output.last == eos && eos != nil: .end
                    case .length: .limit
                    default: .failure
                    }
                    if reason == .end { output.removeLast() }
                    let speed = info.map { Double(output.count) / $0.generateTime }
                    return LLMWorkerReply(
                        text: context.tokenizer.decode(tokenIds: output, skipSpecialTokens: true),
                        stop: reason, outputTokens: output.count,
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
