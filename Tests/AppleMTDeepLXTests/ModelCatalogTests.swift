import Foundation
import Testing

struct ModelCatalogTests {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataProtocol.self]
        configuration.timeoutIntervalForRequest = 3
        return URLSession(configuration: configuration)
    }

    @Test func repositoryMetadataLimitsApplyBeforeReadingFiles() throws {
        let limits: [(ModelHub.Metadata, Int)] = [
            (.search, 2), (.repository, 4), (.config, 1), (.tokenizer, 4), (.index, 8)
        ]
        for (resource, mb) in limits {
            let limit = Int64(mb * 1024 * 1024)
            try resource.checkSize(limit)
            #expect(throws: ModelHub.MetadataTooLarge.self) { try resource.checkSize(limit + 1) }
        }
    }

    @Test func rejectsOversizedHeadersAndActualData() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        for name in ["header", "chunked", "understated"] {
            let url = try #require(URL(string: "https://fixture.invalid/\(name)"))
            do {
                _ = try await ModelHub.data(url, resource: .config, session: session)
                Issue.record("Over-limit \(name) was accepted")
            } catch let error as ModelHub.MetadataTooLarge {
                #expect(error.resource == .config)
                #expect(error.localizedDescription.contains("1 MiB"))
            }
        }
        let valid = try await ModelHub.data(URL(string: "https://fixture.invalid/exact")!,
                                            resource: .config, session: session)
        #expect(valid.count == 1024 * 1024)
    }

    @Test func cardReadsOnlyPrefixEvenWhenServerIgnoresRange() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        for name in ["range", "full"] {
            let url = try #require(URL(string: "https://fixture.invalid/\(name)"))
            let data = try await ModelHub.data(url, resource: .card, session: session)
            #expect(data.count == 32 * 1024)
        }
    }

    @Test func cancellationStopsAStalledResponse() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let task = Task {
            try await ModelHub.data(URL(string: "https://fixture.invalid/stall")!, resource: .search, session: session)
        }
        for await _ in MetadataProtocol.started.stream { break }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled request succeeded")
        } catch is CancellationError {
        } catch let error as URLError {
            #expect(error.code == .cancelled)
        }
        #expect(await session.allTasks.isEmpty)
    }
}

/// 使用 URLProtocol 分批交付解码后的内容，模拟错误长度、忽略 Range 和等待后续数据。
private final class MetadataProtocol: URLProtocol, @unchecked Sendable {
    static let started = AsyncStream<Void>.makeStream()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let name = url.lastPathComponent
        // 显式声明 MIME，避免 URLSession 等待正文嗅探后才交付响应头。
        var headers = ["Content-Type": "application/json"]
        var status = 200
        switch name {
        case "header": headers["Content-Length"] = "1048577"
        case "understated": headers["Content-Length"] = "16"
        case "chunked": headers["Transfer-Encoding"] = "chunked"
        case "range", "full":
            guard request.value(forHTTPHeaderField: "Range") == "bytes=0-32767" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            status = name == "range" ? 206 : 200
            headers["Content-Length"] = name == "range" ? "32768" : "1048576"
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if name == "header" { return } // 单凭响应头即可拒绝
        if name == "stall" {
            client?.urlProtocol(self, didLoad: Data([123]))
            Self.started.continuation.yield()
            return
        }
        let block = Data(repeating: 65, count: 16_384)
        if name == "range" || name == "full" {
            client?.urlProtocol(self, didLoad: block)
            client?.urlProtocol(self, didLoad: block)
            return // 前缀达到上限后无需等待 EOF
        }
        for _ in 0..<64 { client?.urlProtocol(self, didLoad: block) }
        if name != "exact" { client?.urlProtocol(self, didLoad: Data([65])) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
