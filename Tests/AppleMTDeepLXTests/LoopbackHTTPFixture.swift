import Foundation
import Network
import os

final class LoopbackHTTPServer: Sendable {
    private let listener: NWListener
    private let readyPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
    private let openConnections = OSAllocatedUnfairLock(initialState: [HTTPConnection]())

    var port: UInt16? { readyPort.withLock { $0 } }

    init(router: Router, streamWriteTimeout: TimeInterval = 30,
         blockWrite: (@Sendable (Data) -> Bool)? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let self {
                readyPort.withLock { $0 = listener.port?.rawValue }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            // 模拟指定写入迟迟没有 contentProcessed 回调，其余流量仍走真实 TCP。
            var send: HTTPConnection.Send?
            if let blockWrite {
                send = { data, completion in
                    if !blockWrite(data) { connection.send(content: data, completion: completion) }
                }
            }
            let http = HTTPConnection(connection: connection, router: router,
                                      streamWriteTimeout: streamWriteTimeout, send: send) { [weak self] closed in
                self?.openConnections.withLock { $0.removeAll { $0 === closed } }
            }
            openConnections.withLock { $0.append(http) }
            http.start()
        }
        listener.start(queue: DispatchQueue(label: "test.loopback.http"))
    }

    func stop() {
        listener.cancel()
        let connections = openConnections.withLock {
            let existing = $0
            $0.removeAll()
            return existing
        }
        for connection in connections { connection.close() }
    }
}

/// POSIX 测试客户端分别模拟只关闭写方向和发送 TCP reset。
final class LoopbackHTTPClient: Sendable {
    private let socket: OSAllocatedUnfairLock<Int32?>

    init(port: UInt16) throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Self.socketError() }
        do {
            var timeout = timeval(tv_sec: 4, tv_usec: 0)
            var noSIGPIPE: Int32 = 1
            guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw Self.socketError() }

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw Self.socketError() }
        } catch {
            Darwin.close(socket)
            throw error
        }
        self.socket = OSAllocatedUnfairLock(initialState: socket)
    }

    deinit {
        if let fd = socket.withLock({ $0 }) { Darwin.close(fd) }
    }

    func post(_ body: String, path: String = "/translate", close: Bool = false) throws {
        let request = "POST \(path) HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: \(close ? "close" : "keep-alive")\r\n\r\n" + body
        try send(request)
    }

    func send(_ request: String) throws {
        let fd = try descriptor()
        let bytes = Array(request.utf8)
        try bytes.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
                guard count > 0 else { throw Self.socketError() }
                offset += count
            }
        }
    }

    func endWrites() throws {
        let fd = try descriptor()
        guard shutdown(fd, SHUT_WR) == 0 else { throw Self.socketError() }
    }

    func reset() throws {
        try socket.withLock { descriptor in
            guard let fd = descriptor else { throw POSIXError(.EBADF) }
            var option = linger(l_onoff: 1, l_linger: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size)) == 0 else {
                throw Self.socketError()
            }
            descriptor = nil
            guard Darwin.close(fd) == 0 else { throw Self.socketError() }
        }
    }

    private func descriptor() throws -> Int32 {
        guard let fd = socket.withLock({ $0 }) else { throw POSIXError(.EBADF) }
        return fd
    }

    func response() async throws -> HTTPResponse? {
        try await withCheckedThrowingContinuation { reply in
            DispatchQueue.global().async {
                reply.resume(with: Result { try self.readResponse() })
            }
        }
    }

    func readUntilClose() async throws -> String {
        let fd = try descriptor()
        return try await Task.detached {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.recv(fd, &buffer, buffer.count, 0)
                guard count >= 0 else { throw Self.socketError() }
                if count == 0 { return String(decoding: data, as: UTF8.self) }
                data.append(contentsOf: buffer.prefix(count))
            }
        }.value
    }

    private func readResponse() throws -> HTTPResponse? {
        let fd = try descriptor()
        let delimiter = Array("\r\n\r\n".utf8)
        var head: [UInt8] = []
        while !head.suffix(4).elementsEqual(delimiter) {
            var byte: UInt8 = 0
            let count = Darwin.recv(fd, &byte, 1, 0)
            if count == 0, head.isEmpty { return nil }
            guard count > 0, head.count < 16_384 else { throw Self.socketError() }
            head.append(byte)
        }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        guard let statusText = lines.first?.split(separator: " ").dropFirst().first,
              let status = Int(statusText) else { throw CocoaError(.fileReadCorruptFile) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[String(pair[0])] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        guard let length = headers["Content-Length"].flatMap(Int.init), length >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var body = Data(count: length)
        var offset = 0
        while offset < length {
            let count = body.withUnsafeMutableBytes {
                Darwin.recv(fd, $0.baseAddress?.advanced(by: offset), length - offset, 0)
            }
            guard count > 0 else { throw Self.socketError() }
            offset += count
        }
        return HTTPResponse(status: status, headers: headers, body: body)
    }

    private static func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
