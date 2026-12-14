import Foundation
import Network
import os

/// 单条 HTTP 连接的处理循环：串行收发、keep-alive、读取及流式写入超时。
/// 所有可变状态仅在连接私有串行队列上访问。
final class HTTPConnection: @unchecked Sendable {
    typealias Send = @Sendable (Data, NWConnection.SendCompletion) -> Void

    /// 空闲连接超时（头部完成后）
    private static let idleTimeout: TimeInterval = 30
    /// 头部接收超时（防 slowloris 慢速攻击）
    private static let headerTimeout: TimeInterval = 5
    private static let maxReceiveChunk = 65_536

    private enum Phase { case reading, handling, writing }
    private enum ReadState { case open, eof, failed }

    private let logger = Logger(subsystem: "in.ckyl.applemtdeeplx", category: "HTTPConn")
    private let connection: NWConnection
    private let send: Send
    private let streamWriteTimeout: TimeInterval
    private let router: Router
    private let queue = DispatchQueue(label: "in.ckyl.applemtdeeplx.http.connection")
    private let parser = HTTPRequestParser()
    private let onClosed: @Sendable (HTTPConnection) -> Void
    private var watchdog: DispatchWorkItem?
    private var requestTask: Task<Void, Never>?
    private var headerComplete = false
    private var phase = Phase.reading
    private var receiving = false
    private var readState = ReadState.open
    private var monitoringDisconnect = false
    private var closed = false
    private var streaming = false
    private var pendingEvent: CheckedContinuation<Void, any Error>?

    init(
        connection: NWConnection,
        router: Router,
        streamWriteTimeout: TimeInterval = 30,
        send: Send? = nil,
        onClosed: @escaping @Sendable (HTTPConnection) -> Void
    ) {
        self.connection = connection
        self.send = send ?? { connection.send(content: $0, completion: $1) }
        self.streamWriteTimeout = streamWriteTimeout
        self.router = router
        self.onClosed = onClosed
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.handleState(state)
        }
        connection.start(queue: queue)
    }

    func close() {
        queue.async { self.teardown() }
    }

    private func handleState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            scheduleWatchdog(Self.headerTimeout)
            receive()
        case .failed, .cancelled:
            teardown()
        default:
            break
        }
    }

    private func scheduleWatchdog(_ interval: TimeInterval) {
        watchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleTimeout()
        }
        watchdog = item
        queue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func handleTimeout() {
        guard !closed else { return }
        // SSE 响应已开始，超时只能关闭连接，并唤醒等待 contentProcessed 的发送者。
        if streaming { teardown(); return }
        let response = HTTPResponse.json(
            status: 408,
            Data("{\"code\":408,\"message\":\"request timeout\"}".utf8))
        write(response: response, keepAlive: false)
    }

    private func receive() {
        guard !closed, !receiving, readState == .open else { return }
        let limit: Int
        switch phase {
        case .reading: limit = Self.maxReceiveChunk
        case .handling where monitoringDisconnect:
            limit = min(Self.maxReceiveChunk, parser.remainingCapacity)
        default: return
        }
        guard limit > 0 else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            self.receiving = false
            if error != nil {
                self.readState = .failed
            } else if isComplete {
                self.readState = .eof
            }

            // FIN 只结束读取。仍需回送已完整接收的请求，包含这次回调随 EOF 到达的字节。
            if self.monitoringDisconnect, self.readState == .failed {
                self.teardown()
                return
            }
            if self.phase != .reading {
                if let data { self.parser.bufferPending(data) }
                self.receive()
                return
            }

            if let data, !data.isEmpty {
                switch self.parser.append(data) {
                case .request(let request, let keepAlive):
                    self.headerComplete = true
                    self.watchdog?.cancel()
                    self.handleRequest(request, keepAlive: keepAlive)
                    return
                case .needMore:
                    self.scheduleWatchdog(self.headerComplete ? Self.idleTimeout : Self.headerTimeout)
                case .failure(let response):
                    self.write(response: response, keepAlive: false)
                    return
                }
            }

            if self.readState != .open {
                self.teardown()
                return
            }
            self.receive()
        }
    }

    /// 响应写完后继续处理管道化请求或等待新数据。
    private func continueReading() {
        guard !closed else { return }
        phase = .reading
        switch parser.append(Data()) {
        case .request(let request, let keepAlive):
            handleRequest(request, keepAlive: keepAlive)
        case .failure(let response):
            write(response: response, keepAlive: false)
        case .needMore:
            if readState == .open { receive() } else { teardown() }
        }
    }

    private func handleRequest(_ request: HTTPRequest, keepAlive: Bool) {
        phase = .handling
        requestTask = Task { [router, weak self] in
            let response = await router.handle(request, stream: { [weak self] data in
                guard let self else { throw CancellationError() }
                try await self.writeEvent(data, keepAlive: keepAlive)
            }) { [weak self] in
                guard let self else { throw TranslationEngineError.timeout }
                try await self.startDisconnectMonitoring()
            }
            guard let self else { return }
            self.queue.async {
                self.requestTask = nil
                self.write(response: response, keepAlive: keepAlive)
            }
        }
    }

    /// 仅在 LLMMT 完成鉴权和校验后开启。HTTP Connection: close 仍正常写完响应。
    private func startDisconnectMonitoring() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
            queue.async {
                guard !self.closed, self.readState != .failed else {
                    self.teardown()
                    ready.resume(throwing: TranslationEngineError.timeout)
                    return
                }
                self.watchdog?.cancel()
                self.monitoringDisconnect = true
                self.receive()
                ready.resume()
            }
        }
    }

    /// 在首个有效增量到达前仍可返回普通 JSON 错误（排队超时、模型加载失败等）。
    private func writeEvent(_ event: Data, keepAlive: Bool) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, any Error>) in
                queue.async { self.sendEvent(event, keepAlive: keepAlive, written: written) }
            }
        } onCancel: {
            self.close()
        }
    }

    private func sendEvent(_ event: Data, keepAlive: Bool, written: CheckedContinuation<Void, any Error>) {
        guard !closed, phase == .handling else {
            written.resume(throwing: CancellationError())
            return
        }
        pendingEvent = written
        var data = Data()
        if !streaming {
            streaming = true
            let mode = keepAlive ? "keep-alive" : "close"
            data.append(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\nConnection: \(mode)\r\n\r\n".utf8))
        }
        data.append(Self.chunk(event))
        writePayload(data) { connection in
            connection.pendingEvent?.resume()
            connection.pendingEvent = nil
        }
    }

    private static func chunk(_ event: Data) -> Data {
        Data("\(String(event.count, radix: 16))\r\n".utf8) + event + Data("\r\n".utf8)
    }

    private func write(response: HTTPResponse, keepAlive: Bool) {
        guard !closed else { return }
        // 队列可先返回超时。若客户端仍堵在上一帧，直接结束连接并唤醒发送者。
        guard pendingEvent == nil else { teardown(); return }
        let payload: Data
        if streaming {
            let error = response.status == 200 ? Data() :
                Self.chunk(Data("data: ".utf8) + response.body + Data("\n\ndata: [DONE]\n\n".utf8))
            payload = error + Data("0\r\n\r\n".utf8)
        } else {
            payload = response.serialized(keepAlive: keepAlive)
        }
        phase = .writing
        monitoringDisconnect = false
        writePayload(payload) { connection in
            connection.streaming = false
            guard keepAlive else { connection.teardown(); return }
            connection.scheduleWatchdog(Self.idleTimeout)
            connection.continueReading()
        }
    }

    /// 每次写入独立计时，覆盖最后的 HTTP 零长度分块，生成下一段期间不计时。
    private func writePayload(_ data: Data, onSuccess: @escaping @Sendable (HTTPConnection) -> Void) {
        if streaming { scheduleWatchdog(streamWriteTimeout) }
        send(data, .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if self.streaming { self.watchdog?.cancel() }
            guard error == nil else { self.teardown(); return }
            onSuccess(self)
        })
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        watchdog?.cancel()
        watchdog = nil
        pendingEvent?.resume(throwing: CancellationError())
        pendingEvent = nil
        requestTask?.cancel()
        requestTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClosed(self)
    }
}
