import Foundation

/// 每个标准输入/输出行各承载一个 JSON 帧；不经过 HTTP 或磁盘。
struct LLMWorkerRequest: Codable, Sendable {
    let prompt: String
    let maxTokens: Int
    let greedy: Bool
}

struct LLMWorkerReply: Codable, Sendable {
    enum Stop: String, Codable, Sendable {
        case end, limit, failure, inputTooLong
    }

    var text = ""
    var stop: Stop
    var outputTokens: Int?
    var tokensPerSecond: Double?
    var promptTokens: [Int]?
}
