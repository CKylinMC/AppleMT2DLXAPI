import Foundation
import Translation

/// 设置页的回退试译使用独占会话，取消时不会影响 HTTP 批次。
struct AppleMTPreview: Sendable {
    struct Session: Sendable {
        let translate: @Sendable ([String]) async throws -> [TranslationResult]
        let cancel: @Sendable () -> Void
    }

    typealias OpenSession = @Sendable (Locale.Language, Locale.Language) async throws -> Session
    private let openSession: OpenSession

    init(openSession: OpenSession? = nil) {
        self.openSession = openSession ?? Self.systemSession
    }

    func translate(
        texts: [String], source: Locale.Language, target: Locale.Language, timeoutSeconds: Double
    ) async throws -> [TranslationResult] {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(timeoutSeconds)
        let (replies, reply) = AsyncThrowingStream<[TranslationResult], Error>.makeStream()
        let work = Task {
            do {
                try Task.checkCancellation()
                let session = try await openSession(source, target)
                let results = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    guard clock.now < deadline else { throw TranslationEngineError.timeout }
                    return try await session.translate(texts)
                } onCancel: {
                    session.cancel()
                }
                guard clock.now < deadline else { throw TranslationEngineError.timeout }
                reply.yield(results)
                reply.finish()
            } catch {
                reply.finish(throwing: error)
            }
        }
        let timer = Task {
            do { try await clock.sleep(until: deadline) } catch { return }
            reply.finish(throwing: TranslationEngineError.timeout)
        }
        // 超时或取消即结束等待；框架可以独立收尾，且专属会话不会再被复用。
        defer {
            work.cancel()
            timer.cancel()
        }

        do {
            var iterator = replies.makeAsyncIterator()
            guard let results = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return results
        } catch {
            try Task.checkCancellation()
            throw TranslationScheduler.mapEngineError(error)
        }
    }

    private static func systemSession(source: Locale.Language, target: Locale.Language) async throws -> Session {
        let pool = TranslationSessionPool()
        let session = try await pool.acquire(source: source, target: target, deadline: nil)
        return Session(translate: { texts in
            let requests = texts.map { TranslationSession.Request(sourceText: $0) }
            return try await session.translations(from: requests).map { response in
                TranslationResult(
                    text: response.targetText,
                    detectedSourceCode: LanguageCodes.deeplCode(for: response.sourceLanguage))
            }
        }, cancel: {
            session.cancel()
        })
    }
}
