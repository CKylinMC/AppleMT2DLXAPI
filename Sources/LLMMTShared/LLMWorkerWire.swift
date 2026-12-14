import Foundation

struct ChatMessage: Codable, Sendable {
    var role: String
    var content: String
}

extension ChatMessage {
    init(from decoder: Decoder) throws {
        struct Part: Decodable { let type: String; let text: String }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        role = try fields.decode(String.self, forKey: .role)
        if let value = try? fields.decode(String.self, forKey: .content) {
            content = value
        } else {
            let parts = try fields.decode([Part].self, forKey: .content)
            guard parts.allSatisfy({ $0.type == "text" }) else {
                throw DecodingError.dataCorruptedError(forKey: .content, in: fields, debugDescription: "Expected text parts")
            }
            content = parts.map(\.text).joined()
        }
    }
}

typealias TextSink = @Sendable (String) async throws -> Void

/// 每个标准输入/输出行各承载一个 JSON 帧；不经过 HTTP 或磁盘。
struct LLMWorkerRequest: Codable, Sendable {
    let prompt: String
    let maxTokens: Int
    let greedy: Bool
    var messages: [ChatMessage]?
    var temperature: Float?
    var topP: Float?
    var stream: Bool?

    // 仅供主进程调度，绝不接受客户端指定的路径。
    var directory: URL? = nil
    var onDelta: TextSink? = nil
    enum CodingKeys: CodingKey { case prompt, maxTokens, greedy, messages, temperature, topP, stream }
}

struct LLMWorkerReply: Codable, Sendable {
    enum Stop: String, Codable, Sendable {
        case end, limit, failure, inputTooLong
    }

    var text = ""
    var stop: Stop
    var delta: String?
    var inputTokens: Int?
    var outputTokens: Int?
    var tokensPerSecond: Double?
    var promptTokens: [Int]?
}
