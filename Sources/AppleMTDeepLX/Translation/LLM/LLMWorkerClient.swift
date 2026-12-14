import Foundation

/// LLMMT 的独立推理进程。取消请求时等到进程退出，单并发槽位才可供下一笔使用。
actor LLMWorkerClient {
    static var executableURL: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/LLMMTWorker.app/Contents/MacOS/LLMMTWorker")
    }

    private struct Child {
        let id: UUID
        let process: Process
        let input: FileHandle
        var closing = false
    }

    private struct Pending {
        let id: UUID
        let onDelta: TextSink?
        let reply: CheckedContinuation<LLMWorkerReply, any Error>
        var data = Data()
        var error: (any Error)?
    }

    private let executable: URL
    private var model: URL
    private var child: Child?
    private var pending: Pending?
    private var sendingDelta: Task<Void, Error>?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    init(executable: URL, model: URL) {
        self.executable = executable
        self.model = model
    }

    func generate(_ request: LLMWorkerRequest, _ execution: LLMQueue.Execution) async throws -> LLMWorkerReply {
        if let directory = request.directory, directory != model {
            await unload()
            model = directory
        }
        if child?.closing == true { await waitForExit() }
        try execution.check()
        guard pending == nil else { throw Self.workerError }
        if request.prompt.utf8.count + (request.messages ?? []).reduce(0, { $0 + $1.content.utf8.count }) > 24_576 { return LLMWorkerReply(stop: .inputTooLong) }
        let child = try child ?? launch()
        let requestID = UUID()
        let data = try JSONEncoder().encode(request) + Data([10])
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = Pending(id: requestID, onDelta: request.onDelta, reply: continuation)
                Task.detached { [input = child.input] in
                    do {
                        try execution.check()
                        try input.write(contentsOf: data)
                    } catch {
                        await self.cancel(id: requestID, error: error as? TranslationEngineError ?? Self.workerError)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancel(id: requestID, error: CancellationError()) }
        }
    }

    func unload() async {
        stop()
        await waitForExit()
    }

    private func launch() throws -> Child {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let input = stdin.fileHandleForWriting
        let output = stdout.fileHandleForReading
        // 一个已结束的子进程可返回 EPIPE，避免 SIGPIPE 终止整个 HTTP 服务。
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Self.workerError }
        process.executableURL = executable
        process.arguments = [model.path]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw Self.workerError
        }
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        let id = UUID()
        let started = Child(id: id, process: process, input: input)
        child = started
        let (stream, outputEvents) = AsyncStream<Data>.makeStream()
        DispatchQueue.global(qos: .userInitiated).async {
            // 管道的一帧通常远小于 8 KiB。read(upToCount:) 可能一直等待更多字节，
            // 而子进程此时已开始等下一个请求。直接读取内核当前返回的字节。
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
                }
                if count > 0 {
                    outputEvents.yield(Data(buffer.prefix(count)))
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            try? output.close()
            process.waitUntilExit()
            outputEvents.finish()
        }
        Task {
            for await bytes in stream { await receive(bytes, childID: id) }
            didExit(id: id)
        }
        return started
    }

    private func receive(_ data: Data, childID: UUID) async {
        guard child?.id == childID, child?.closing == false, var frame = pending else { return }
        frame.data.append(data)
        guard frame.data.count <= 64 * 1024 else {
            cancel(id: frame.id, error: Self.workerError)
            return
        }
        while let newline = frame.data.firstIndex(of: 10) {
            guard let response = try? JSONDecoder().decode(
                LLMWorkerReply.self, from: frame.data.prefix(upTo: newline))
            else {
                cancel(id: frame.id, error: Self.workerError)
                return
            }
            if let delta = response.delta {
                if let send = frame.onDelta {
                    // 读取管道的任务跨请求存活；只取消当前发送，仍等子进程退出再释放槽位。
                    let write = Task { try await send(delta) }
                    sendingDelta = write
                    defer { sendingDelta = nil }
                    do { try await write.value } catch {
                        if child?.closing == false { cancel(id: frame.id, error: error) }
                        return
                    }
                    guard child?.closing == false else { return }
                }
                frame.data.removeSubrange(...newline)
            } else {
                pending = nil
                frame.reply.resume(returning: response)
                return
            }
        }
        pending = frame
    }

    private func cancel(id: UUID, error: any Error) {
        guard pending?.id == id else { return }
        pending?.error = error
        stop()
    }

    private func stop() {
        guard child?.closing == false else { return }
        child?.closing = true
        sendingDelta?.cancel()
        if let process = child?.process, process.isRunning { process.terminate() }
    }

    private func waitForExit() async {
        if child != nil {
            await withCheckedContinuation { exitWaiters.append($0) }
        }
    }

    private func didExit(id: UUID) {
        guard child?.id == id else { return }
        try? child?.input.close()
        child = nil
        if let frame = pending {
            pending = nil
            frame.reply.resume(throwing: frame.error ?? Self.workerError)
        }
        for waiter in exitWaiters { waiter.resume() }
        exitWaiters.removeAll()
    }

    private static let workerError = TranslationEngineError.engineFailure(message: "LLMMT worker is unavailable")
}
