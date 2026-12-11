import Foundation

/// Talks to the Lighthouse Waiting Room.
/// The shared password is only ever sent to /auth. Chats use the short-lived
/// pass it returns, renewed automatically before it expires or when refused.
actor WaitingRoomClient {
    struct Config: Equatable {
        var baseURL: URL
        var password: String
        var nodeID: String
    }

    enum ClientError: LocalizedError {
        case server(Int, String)
        case unreadableReply

        var errorDescription: String? {
            switch self {
            case .server(401, let detail):
                return "The Waiting Room refused the password (\(detail)). Check it in Settings."
            case .server(503, let detail):
                return "No model answered: \(detail)"
            case .server(let code, let detail):
                return "The Waiting Room answered \(code): \(detail)"
            case .unreadableReply:
                return "The Waiting Room sent a reply this app could not read."
            }
        }
    }

    private var config: Config?
    private var pass: String?
    private var passExpires = Date.distantPast
    private let session: URLSession

    init() {
        let settings = URLSessionConfiguration.ephemeral   // no cookies, no cache
        settings.timeoutIntervalForRequest = 150           // local models can be slow
        session = URLSession(configuration: settings)
    }

    func update(_ newConfig: Config) {
        if newConfig != config {
            config = newConfig
            pass = nil
        }
    }

    // MARK: - Public calls

    func health(at baseURL: URL) async throws -> HealthReport {
        let request = URLRequest(url: baseURL.appendingPathComponent("health"))
        return try await send(request, as: HealthReport.self)
    }

    /// Proves the password works by getting a fresh pass.
    func signIn() async throws {
        pass = nil
        _ = try await validPass()
    }

    func chat(prompt: String, history: [ChatTurn]) async throws -> ChatReply {
        do {
            return try await sendChat(prompt: prompt, history: history)
        } catch ClientError.server(401, _) {
            pass = nil                                      // pass expired or server restarted
            return try await sendChat(prompt: prompt, history: history)
        }
    }

    // MARK: - Internals

    private func sendChat(prompt: String, history: [ChatTurn]) async throws -> ChatReply {
        guard let config else { throw ClientError.server(0, "not configured") }
        let token = try await validPass()
        var request = URLRequest(url: config.baseURL.appendingPathComponent("chat"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = ChatRequest(
            prompt: prompt,
            messages: history.map { .init(role: $0.role.rawValue, content: $0.text) }
        )
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request, as: ChatReply.self)
    }

    private func validPass() async throws -> String {
        if let pass, Date() < passExpires.addingTimeInterval(-30) {
            return pass
        }
        guard let config else { throw ClientError.server(0, "not configured") }
        var request = URLRequest(url: config.baseURL.appendingPathComponent("auth"))
        request.httpMethod = "POST"
        request.setValue(config.password, forHTTPHeaderField: "X-Spring-Token")
        request.setValue("*", forHTTPHeaderField: "X-AI-Model")
        request.setValue(config.nodeID, forHTTPHeaderField: "X-Node-ID")
        let reply = try await send(request, as: AuthReply.self)
        pass = reply.jwt
        passExpires = Date().addingTimeInterval(TimeInterval(reply.ttlMin * 60))
        return reply.jwt
    }

    private func send<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let detail = (try? JSONDecoder().decode(ServerErrorBody.self, from: data))?.detail
                ?? HTTPURLResponse.localizedString(forStatusCode: code)
            throw ClientError.server(code, detail)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ClientError.unreadableReply
        }
    }
}
