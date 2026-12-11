import Foundation
import Observation

enum ServerStatus: Equatable {
    case unknown
    case checking
    case online(models: [String: Bool])
    case offline(String)
}

/// App state: the conversation, the connection settings and the server status.
/// Conversation history is saved as a file on this device only.
@MainActor
@Observable
final class ChatStore {
    static let defaultServer = "https://nvidiaaiui-desktop.tail0a0051.ts.net:8444"
    private static let passwordAccount = "spring-token"
    private static let maxStoredTurns = 200
    private static let turnsSentAsContext = 20

    private(set) var turns: [ChatTurn] = []
    private(set) var status: ServerStatus = .unknown
    private(set) var isSending = false
    private(set) var serverAddress: String
    private(set) var nodeID: String
    private(set) var hasPassword: Bool
    var errorMessage: String?

    private let client = WaitingRoomClient()
    private let historyFile: URL

    init() {
        let defaults = UserDefaults.standard
        serverAddress = defaults.string(forKey: "serverAddress") ?? Self.defaultServer
        nodeID = defaults.string(forKey: "nodeID") ?? Self.defaultNodeID
        hasPassword = KeychainStore.read(account: Self.passwordAccount) != nil

        let folder = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
        historyFile = folder.appendingPathComponent("patricia-chat-history.json")
        loadHistory()
    }

    static var defaultNodeID: String {
        #if os(iOS)
        return "patricia-app-iphone"
        #else
        return "patricia-app-mac"
        #endif
    }

    var isConfigured: Bool { serverURL != nil && hasPassword }

    private var serverURL: URL? {
        let text = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    // MARK: - Settings

    /// Saves settings. An empty password keeps the one already stored.
    /// Returns an error message, or nil when everything was saved.
    func saveSettings(address: String, password: String, nodeID newNodeID: String) -> String? {
        serverAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNode = newNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        nodeID = trimmedNode.isEmpty ? Self.defaultNodeID : trimmedNode
        UserDefaults.standard.set(serverAddress, forKey: "serverAddress")
        UserDefaults.standard.set(nodeID, forKey: "nodeID")

        let trimmedPassword = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPassword.isEmpty {
            guard KeychainStore.save(trimmedPassword, account: Self.passwordAccount) else {
                return "The password could not be saved in the Keychain."
            }
            hasPassword = true
        }
        if serverURL == nil {
            return "The server address must start with https:// (or http://)."
        }
        return nil
    }

    func forgetPassword() {
        KeychainStore.delete(account: Self.passwordAccount)
        hasPassword = false
    }

    // MARK: - Server

    func refreshHealth() async {
        guard let url = serverURL else {
            status = .offline("No valid server address")
            return
        }
        status = .checking
        do {
            let report = try await client.health(at: url)
            status = .online(models: report.models)
        } catch {
            status = .offline(error.localizedDescription)
        }
    }

    /// Checks the server answers and that the saved password is accepted.
    func testConnection() async -> String {
        await refreshHealth()
        guard case .online = status else {
            if case .offline(let reason) = status { return reason }
            return "No answer from the server."
        }
        guard let url = serverURL,
              let password = KeychainStore.read(account: Self.passwordAccount) else {
            return "Server is up. Add the shared password to sign in."
        }
        await client.update(.init(baseURL: url, password: password, nodeID: nodeID))
        do {
            try await client.signIn()
            return "Connected and signed in."
        } catch {
            return error.localizedDescription
        }
    }

    func send(_ text: String) async {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isSending else { return }
        guard let url = serverURL,
              let password = KeychainStore.read(account: Self.passwordAccount) else {
            errorMessage = "Add the server address and password in Settings first."
            return
        }

        let context = Array(turns.suffix(Self.turnsSentAsContext))
        turns.append(ChatTurn(role: .user, text: prompt))
        isSending = true
        errorMessage = nil

        await client.update(.init(baseURL: url, password: password, nodeID: nodeID))
        do {
            let reply = try await client.chat(prompt: prompt, history: context)
            turns.append(ChatTurn(role: .assistant, text: reply.response, modelUsed: reply.modelUsed))
        } catch {
            errorMessage = error.localizedDescription
        }
        isSending = false
        if turns.count > Self.maxStoredTurns {
            turns.removeFirst(turns.count - Self.maxStoredTurns)
        }
        saveHistory()
    }

    func clearConversation() {
        turns.removeAll()
        errorMessage = nil
        saveHistory()
    }

    // MARK: - Local history file

    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyFile),
              let saved = try? JSONDecoder().decode([ChatTurn].self, from: data) else { return }
        turns = saved
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(turns) else { return }
        try? data.write(to: historyFile, options: [.atomic, .completeFileProtection])
    }
}
