import Foundation
import Observation

@MainActor
@Observable
final class TranslationTestRun {
    private(set) var result: DeepLXHandler.TestOutput?
    private(set) var error: String?
    var isRunning: Bool { pending != nil }

    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var pending: Pending?

    @discardableResult
    func start(_ translate: @escaping @Sendable () async throws -> DeepLXHandler.TestOutput) -> Task<Void, Never> {
        cancel()
        result = nil
        error = nil
        let id = UUID()
        let task = Task { [weak self] in
            do {
                let value = try await translate()
                guard let self, pending?.id == id else { return }
                result = value
            } catch {
                guard let self, pending?.id == id else { return }
                self.error = error.localizedDescription
            }
            self?.pending = nil
        }
        pending = Pending(id: id, task: task)
        return task
    }

    func cancel() {
        let task = pending?.task
        pending = nil
        task?.cancel()
    }
}
