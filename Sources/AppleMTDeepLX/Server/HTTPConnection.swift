import Foundation
import Network
import os

/// 单条 HTTP 连接的处理循环：串行收发、keep-alive、双超时防 slowloris。
/// 所有可变状态仅在连接私有串行队列上访问。
final class HTTPConnection: @unchecked Sendable {
    /// 空闲连接超时（头部完成后）
    private static let idleTimeout: TimeInterval = 30
    /// 头部接收超时（防 slowloris 慢速攻击）
    private static let headerTimeout: TimeInterval = 5
    private static let maxReceiveChunk = 65_536

    private enum Phase { case reading, handling, writing }

    private let logger = Logger(subsystem: "in.ckyl.applemtdeeplx", category: "HTTPConn")
    private let connection: NWConnection
    private let router: Router
    private let queue = DispatchQueue(label: "in.ckyl.applemtdeeplx.http.connection")
    private let parser = HTTPRequestParser()
    private let onClosed: @Sendable (HTTPConnection) -> Void
    private var watchdog: DispatchWorkItem?
    private var requestTask: Task<Void, Never>?
    private var headerComplete = false
    private var phase = Phase.reading
    private var receiving = false
    private var readEnded = false
    private var monitoringDisconnect = false
    private var closed = false

    init(
        connection: NWConnection,
        router: Router,
        onClosed: @escaping @Sendable (HTTPConnection) -> Void
    ) {
        self.connection = connection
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
        let response = HTTPResponse.json(
            status: 408,
            Data("{\"code\":408,\"message\":\"request timeout\"}".utf8))
        write(response: response, keepAlive: false)
    }

    private func receive() {
        guard !closed, !receiving, !readEnded else { return }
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
            self.readEnded = isComplete || error != nil

            if self.monitoringDisconnect, self.readEnded {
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

            if self.readEnded {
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
            if readEnded { teardown() } else { receive() }
        }
    }

    private func handleRequest(_ request: HTTPRequest, keepAlive: Bool) {
        phase = .handling
        requestTask = Task { [router, weak self] in
            let response = await router.handle(request) { [weak self] in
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
                guard !self.closed, !self.readEnded else {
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

    private func write(response: HTTPResponse, keepAlive: Bool) {
        guard !closed else { return }
        phase = .writing
        monitoringDisconnect = false
        let payload = response.serialized(keepAlive: keepAlive)
        connection.send(content: payload, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil || !keepAlive {
                self.teardown()
            } else {
                self.scheduleWatchdog(Self.idleTimeout)
                self.continueReading()
            }
        })
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        watchdog?.cancel()
        watchdog = nil
        requestTask?.cancel()
        requestTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClosed(self)
    }
}
