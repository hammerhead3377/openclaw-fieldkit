import Foundation

/// One message in the conversation, kept on this device only.
struct ChatTurn: Identifiable, Codable, Equatable {
    enum Role: String, Codable { case user, assistant }

    let id: UUID
    let role: Role
    let text: String
    let modelUsed: String?
    let date: Date

    init(role: Role, text: String, modelUsed: String? = nil) {
        self.id = UUID()
        self.role = role
        self.text = text
        self.modelUsed = modelUsed
        self.date = Date()
    }
}

// MARK: - Waiting Room wire format (see waiting-room/main.py)

struct HealthReport: Decodable {
    let status: String
    let models: [String: Bool]
}

struct AuthReply: Decodable {
    let jwt: String
    let ttlMin: Int

    enum CodingKeys: String, CodingKey {
        case jwt
        case ttlMin = "ttl_min"
    }
}

struct ChatRequest: Encodable {
    struct Turn: Encodable {
        let role: String
        let content: String
    }

    let prompt: String
    let messages: [Turn]
}

struct ChatReply: Decodable {
    let response: String
    let modelUsed: String

    enum CodingKeys: String, CodingKey {
        case response
        case modelUsed = "model_used"
    }
}

struct ServerErrorBody: Decodable {
    let detail: String
}
