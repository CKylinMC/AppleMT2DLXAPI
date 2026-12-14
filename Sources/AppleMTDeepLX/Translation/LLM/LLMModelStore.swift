import CryptoKit
import Foundation
import os

struct LLMModelStore: Sendable {
    struct Asset: Codable, Equatable, Sendable {
        let name: String
        let bytes: Int64
        let sha256: String?
    }

    enum Progress: Equatable, Sendable {
        case downloading(received: Int64, total: Int64)
        case verifying
    }

    enum Failure: LocalizedError {
        case diskSpace, badResponse, integrity(String)

        var errorDescription: String? {
            switch self {
            case .diskSpace: "磁盘空间不足。请至少预留剩余下载量及 64 MB，再重试。"
            case .badResponse: "模型服务器未返回完整资源。请检查网络后重试。"
            case .integrity(let asset): "模型文件校验失败：\(asset)。请重试下载。"
            }
        }
    }

    static let revision = "9a31fdceabdabf7f4d36a4f7e2f2cf01a4bfe881"
    static let source = URL(string: "https://huggingface.co/PageEcho/Hy-MT3-1.8B-MLX-4bit")!
    static let manifest: [Asset] = [
        .init(name: "config.json", bytes: 1688,
              sha256: "3f660a83f094be53064f62a9dadca6a32e65fc4259a74ab92a241c57522ce289"),
        .init(name: "generation_config.json", bytes: 221,
              sha256: "726f6353ca88628275c13ecab6e7f337c8573a9aa70776eae0bbd3eed6888035"),
        .init(name: "tokenizer_config.json", bytes: 359,
              sha256: "9c8fad86305966b62964ad3f4b56d00fb3234141028a31710ca312ba3e417cd9"),
        .init(name: "tokenizer.json", bytes: 5171623,
              sha256: "67765cfdad73b9430e40785513721c056e6a09f0842711bfce22c221e8ec36b4"),
        .init(name: "chat_template.jinja", bytes: 654,
              sha256: "b7491ec0e9c869dfce20f2176758099bf248d979dd05530ede99deb21698acee"),
        .init(name: "LICENSE.txt", bytes: 9673,
              sha256: "974b62424d5627567283a4808181293e3ea53894cea7e75341d8e9f5f1b874cc"),
        .init(name: "model.safetensors", bytes: 1007776125,
              sha256: "f97304e9768fff5052717965f787af81f3336beaabd01d731f20761f4cf6968b"),
    ]

    let root: URL
    let version: String
    private let assets: [Asset]
    private let downloadBase: URL

    init(
        root: URL = URL.applicationSupportDirectory.appending(path: "AppleMTDeepLX/Models", directoryHint: .isDirectory),
        assets: [Asset]? = nil,
        downloadBase: URL? = nil, version: String = Self.revision
    ) {
        self.root = root
        self.version = version
        self.assets = assets ?? Self.manifest
        self.downloadBase = downloadBase ?? Self.source.appending(path: "resolve/\(Self.revision)")
    }

    var installed: URL { root.appending(path: version, directoryHint: .isDirectory) }
    var staging: URL { root.appending(path: ".\(version).partial", directoryHint: .isDirectory) }

    var isInstalled: Bool {
        assets.allSatisfy { byteCount(installed.appending(path: $0.name)) == $0.bytes }
    }

    func prepare(progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        if isInstalled { return installed }
        try await stage(progress: progress)
        try install()
        return installed
    }

    func stage(progress: @escaping @Sendable (Progress) -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let total = assets.reduce(Int64(0)) { $0 + $1.bytes }
        let existing = assets.reduce(Int64(0)) { count, asset in
            let size = byteCount(staging.appending(path: asset.name))
            return count + (size <= asset.bytes ? size : 0)
        }
        if existing < total {
            let volume = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let available = volume.volumeAvailableCapacityForImportantUsage, available < total - existing + 64 * 1024 * 1024 {
                throw Failure.diskSpace
            }
        }

        var completed: Int64 = 0
        for asset in assets {
            try Task.checkCancellation()
            let destination = staging.appending(path: asset.name)
            let size = byteCount(destination)
            let offset = size <= asset.bytes ? size : 0
            if size != asset.bytes {
                let finished = completed
                let address = downloadBase.appending(path: asset.name)
                try await LLMAssetTransfer.download(
                    url: address, to: destination, offset: offset, size: asset.bytes
                ) { received in
                    progress(.downloading(received: finished + received, total: total))
                }
            }
            completed += asset.bytes
        }
        progress(.verifying)
        for asset in assets {
            let destination = staging.appending(path: asset.name)
            guard try verify(destination, asset: asset) else {
                try fm.removeItem(at: destination)
                throw Failure.integrity(asset.name)
            }
        }
        try Task.checkCancellation()
    }

    func install() throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        if fm.fileExists(atPath: installed.path) {
            _ = try fm.replaceItemAt(installed, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: installed)
        }
    }

    func removePartial() throws {
        if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
    }

    func remove() throws {
        let fm = FileManager.default
        for url in [installed, staging] where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    private func byteCount(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func verify(_ url: URL, asset: Asset) throws -> Bool {
        guard byteCount(url) == asset.bytes else { return false }
        guard let expected = asset.sha256 else { return true }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let batch = try file.read(upToCount: 1024 * 1024), !batch.isEmpty {
            try Task.checkCancellation()
            digest.update(data: batch)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }
}

/// 每个文件一个串行 URLSession delegate；取消也等到文件关闭才返回给准备流程。
private final class LLMAssetTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let offset: Int64
    private let size: Int64
    private let progress: @Sendable (Int64) -> Void
    private let completion: CheckedContinuation<Void, any Error>
    private var written: Int64 = 0
    private var lastUpdate: Int64 = 0
    private var failure: (any Error)?

    private init(
        file: FileHandle, offset: Int64, size: Int64,
        progress: @escaping @Sendable (Int64) -> Void,
        completion: CheckedContinuation<Void, any Error>
    ) {
        self.file = file
        self.offset = offset
        self.size = size
        self.progress = progress
        self.completion = completion
    }

    static func download(
        url: URL, to destination: URL, offset: Int64, size: Int64,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) {
            _ = fm.createFile(atPath: destination.path, contents: nil)
        }
        let file = try FileHandle(forWritingTo: destination)
        let cancellation = OSAllocatedUnfairLock(initialState: (cancelled: false, task: Optional<URLSessionTask>.none))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let receiver = LLMAssetTransfer(
                    file: file, offset: offset, size: size, progress: progress, completion: continuation)
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil
                config.httpShouldSetCookies = false
                config.timeoutIntervalForRequest = 30
                let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
                let task = session.dataTask(with: request)
                cancellation.withLock {
                    $0.task = task
                    if $0.cancelled { task.cancel() } else { task.resume() }
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            cancellation.withLock {
                $0.cancelled = true
                $0.task?.cancel()
            }
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                // 服务器忽略 Range 时，从头写入，避免把两个完整响应拼接起来。
                try file.truncate(atOffset: 0)
                written = 0
            case 206:
                let contentRange = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")
                guard contentRange == "bytes \(offset)-\(size - 1)/\(size)" else {
                    throw LLMModelStore.Failure.badResponse
                }
                try file.seek(toOffset: UInt64(offset))
                written = offset
            default: throw LLMModelStore.Failure.badResponse
            }
            lastUpdate = written
            progress(written)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            guard failure == nil else { return }
            guard written + Int64(data.count) <= size else { throw LLMModelStore.Failure.badResponse }
            try file.write(contentsOf: data)
            written += Int64(data.count)
            if written - lastUpdate >= 2 * 1024 * 1024 || written == size {
                lastUpdate = written
                progress(written)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        try? file.close()
        session.finishTasksAndInvalidate()
        if let error = failure ?? error {
            completion.resume(throwing: error)
        } else if written != size {
            completion.resume(throwing: LLMModelStore.Failure.badResponse)
        } else {
            completion.resume()
        }
    }
}
