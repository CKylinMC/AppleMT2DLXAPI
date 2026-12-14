import Foundation

/// O(1) 路由表：method + path 哈希查找。
final class Router: Sendable {
    typealias StartDisconnectMonitoring = @Sendable () async throws -> Void
    private typealias Handler = @Sendable (HTTPRequest, StartDisconnectMonitoring?) async -> HTTPResponse

    private struct RouteKey: Hashable {
        let method: String
        let path: String
    }

    private let table: [RouteKey: Handler]
    private let handler: DeepLXHandler
    private let authGuard: AuthGuard

    init(handler: DeepLXHandler, authGuard: AuthGuard) {
        self.handler = handler
        self.authGuard = authGuard
        self.table = [
            RouteKey(method: "POST", path: "/translate"): { request, monitor in
                await handler.handleFreeTranslate(request, authGuard: authGuard, method: "Free", monitor: monitor)
            },
            RouteKey(method: "POST", path: "/v1/translate"): { request, monitor in
                // DeepLX Pro 端点：请求格式与 free 一致，响应 method 回填 "Pro"
                await handler.handleFreeTranslate(request, authGuard: authGuard, method: "Pro", monitor: monitor)
            },
            RouteKey(method: "POST", path: "/v2/translate"): { request, monitor in
                await handler.handleV2Translate(request, authGuard: authGuard, monitor: monitor)
            },
            RouteKey(method: "GET", path: "/"): { _, _ in
                handler.rootInfo()
            },
        ]
    }

    func handle(_ request: HTTPRequest, stream: ChatStream.Sink? = nil,
                monitor: StartDisconnectMonitoring? = nil) async -> HTTPResponse {
        if request.path == "/v1/models" || request.path == "/v1/chat/completions" {
            return await handler.chat(request, auth: authGuard, sink: stream, monitor: monitor)
        }
        if let route = table[RouteKey(method: request.method, path: request.path)] {
            return await route(request, monitor)
        }
        // 已知路径但方法不符 → 405；其余 → 404
        let knownPath = table.keys.contains { $0.path == request.path }
        let status = knownPath ? 405 : 404
        return .jsonEncoded(
            status: status,
            DeepLXErrorResponse(code: status, message: "not found"))
    }
}
