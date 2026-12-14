import Foundation
import os

private struct ChatRequest: Decodable {
    struct Options: Decodable { var include_usage: Bool? }
    let model: String
    let messages: [ChatMessage]
    var stream: Bool?
    var stream_options: Options?
    var temperature: Float?
    var top_p: Float?
    var max_tokens: Int?
    var max_completion_tokens: Int?
    var source_lang: String?
    var target_lang: String?
    var n: Int?
    var maxTokens: Int { max_completion_tokens ?? max_tokens ?? 1024 }

    var valid: Bool {
        !messages.isEmpty && messages.allSatisfy {
            ["system", "developer", "user", "assistant"].contains($0.role)
        } && messages.contains { $0.role == "user" && !$0.content.isEmpty }
          && (0...2).contains(temperature ?? 0) && (0...1).contains(top_p ?? 1)
          && (1...4096).contains(maxTokens) && (n ?? 1) == 1
    }
}

private func json(_ object: [String: Any]) -> Data {
    // 仅编码本文件构造的 JSON 基元。
    (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
}

final class ChatStream: Sendable {
    typealias Sink = @Sendable (Data) -> Void
    private let id = "chatcmpl-" + UUID().uuidString
    private let created = Int(Date().timeIntervalSince1970)
    private let model: String
    private let sink: Sink?
    private struct State { var started = false; var body = Data(); var finished = false }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(model: String, sink: Sink?) {
        self.model = model
        self.sink = sink
    }

    private func envelope(_ choices: [[String: Any]], stream: Bool) -> [String: Any] {
        ["id": id, "object": stream ? "chat.completion.chunk" : "chat.completion",
         "created": created, "model": model, "choices": choices]
    }

    private func event(_ object: [String: Any]) -> Data {
        Data("data: ".utf8) + json(object) + Data("\n\n".utf8)
    }

    private func chunk(_ delta: [String: String], finish: Any = NSNull()) -> Data {
        event(envelope([["index": 0, "delta": delta, "finish_reason": finish]], stream: true))
    }

    private func emit(_ data: Data, to state: inout State) {
        if let sink { sink(data) } else { state.body.append(data) }
    }

    func send(_ text: String) {
        state.withLock { state in
            guard !state.finished else { return }
            if !state.started {
                emit(chunk(["role": "assistant", "content": ""]), to: &state)
                state.started = true
            }
            if !text.isEmpty { emit(chunk(["content": text]), to: &state) }
        }
    }

    func response(_ result: LLMTranslation, stream: Bool, includeUsage: Bool) -> HTTPResponse {
        let reason = result.truncated ? "length" : "stop"
        let usage = ["prompt_tokens": result.inputTokens, "completion_tokens": result.outputTokens,
                     "total_tokens": result.inputTokens + result.outputTokens]
        if !stream {
            let message = ["role": "assistant", "content": result.results.first?.text ?? ""]
            var object = envelope([["index": 0, "message": message, "finish_reason": reason]], stream: false)
            object["usage"] = usage
            return .json(status: 200, json(object))
        }
        send("")
        return state.withLock { state in
            state.finished = true
            emit(chunk([:], finish: reason), to: &state)
            if includeUsage {
                var object = envelope([], stream: true)
                object["usage"] = usage
                emit(event(object), to: &state)
            }
            emit(Data("data: [DONE]\n\n".utf8), to: &state)
            return HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], body: state.body)
        }
    }
}

extension DeepLXHandler {
    func chat(_ request: HTTPRequest, auth: AuthGuard, sink: ChatStream.Sink?,
              monitor: Router.StartDisconnectMonitoring?) async -> HTTPResponse {
        func failure(_ status: Int, _ message: String) -> HTTPResponse {
            let type = status == 429 ? "rate_limit_error" : status >= 500 ? "server_error" : "invalid_request_error"
            return .json(status: status, json(["error": ["message": message, "type": type, "code": status]]),
                         extraHeaders: status == 429 ? ["Retry-After": "1"] : [:])
        }
        let settings = await store.settings
        guard settings.chatEnabled, let llm, llm.available else { return failure(404, "not found") }
        guard !settings.chatAuth || auth.acceptsBearer(request, key: settings.chatKey) else {
            return failure(401, "Invalid or missing Bearer API key")
        }
        let list = request.path == "/v1/models"
        guard request.method == (list ? "GET" : "POST") else { return failure(405, "Method not allowed") }
        guard await llm.selected == .llm else { return failure(503, "Select LLMMT first") }
        let models = await llm.exposed
        if list {
            let entries: [[String: Any]] = models.flatMap { model in
                model.apiIDs.map { ["id": $0, "object": "model", "created": 0, "owned_by": "local"] }
            }
            return .json(status: 200, json(["object": "list", "data": entries]))
        }
        guard let dto = try? JSONDecoder().decode(ChatRequest.self, from: request.body), dto.valid else {
            return failure(400, "Expected text messages, a model and valid generation parameters")
        }
        guard let model = models.first(where: { $0.apiIDs.contains(dto.model) }) else {
            return await llm.models.contains(where: { $0.id == dto.model || $0.id + ":translate" == dto.model })
                ? failure(503, "Model is not ready") : failure(404, "Model not found")
        }
        guard var context = await llm.acquire(model: model) else { return failure(503, "Model is not ready") }
        defer { Task { @MainActor in llm.release(model.id) } }
        let response = ChatStream(model: dto.model, sink: sink)
        let streaming = dto.stream == true
        let delta: TextSink? = streaming ? response.send : nil
        do {
            let result: LLMTranslation
            if dto.model.hasSuffix(":translate") {
                guard let text = dto.messages.last(where: { $0.role == "user" })?.content, !text.isEmpty else {
                    return failure(400, "Missing translation text")
                }
                context.rules.extra = dto.messages.filter { ["system", "developer"].contains($0.role) }
                    .map(\.content).joined(separator: "\n")
                result = try await runLLM(texts: [text], sourceLang: dto.source_lang, targetLang: dto.target_lang,
                                          context: context, includeDiagnostics: false, monitor: monitor,
                                          allowCache: false, onPiece: delta).0
            } else {
                try await monitor?()
                result = try await rawChat(dto, context: context, delta: delta)
            }
            return response.response(result, stream: streaming, includeUsage: dto.stream_options?.include_usage == true)
        } catch let error as InvalidRequest { return failure(400, error.message) }
        catch let error as TranslationEngineError { return failure(error.httpStatus, error.userMessage) }
        catch { return failure(503, "Generation failed") }
    }

    private func rawChat(_ dto: ChatRequest, context: LLMRequestContext, delta: TextSink?) async throws -> LLMTranslation {
        // 部分本地模板仅支持首条 system 消息。
        let instructions = dto.messages.filter { ["system", "developer"].contains($0.role) }.map(\.content)
        var messages = dto.messages.filter { ["user", "assistant"].contains($0.role) }
        if !instructions.isEmpty {
            messages.insert(.init(role: "system", content: instructions.joined(separator: "\n")), at: 0)
        }
        let request = LLMWorkerRequest(prompt: "", maxTokens: dto.maxTokens, greedy: dto.temperature == 0,
                                       messages: messages, temperature: dto.temperature ?? 0.7, topP: dto.top_p ?? 1,
                                       stream: delta != nil, directory: context.directory, onDelta: delta)
        return try await context.queue.submit(timing: context.timing) { execution in
            let reply = try await context.queue.generate(request, execution)
            switch reply.stop {
            case .inputTooLong: throw InvalidRequest(message: "Input exceeds model context limit")
            case .failure: throw TranslationEngineError.engineFailure(message: "Model generation failed")
            case .end, .limit:
                return LLMTranslation(results: [.init(text: reply.text, detectedSourceCode: "")],
                                      inputTokens: reply.inputTokens ?? 0, outputTokens: reply.outputTokens ?? 0,
                                      truncated: reply.stop == .limit)
            }
        }
    }
}

extension LocalModel {
    var apiIDs: [String] { translates ? [id, id + ":translate"] : [id] }
}
