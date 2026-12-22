import Foundation

/// Immutable credentials and model for one submitted task. Kept in memory only.
package struct ChatModelRoute: Sendable {
    package let provider: String
    package let model: String
    private let key: String?
    private let baseURL: String?
    package var contextStartTurn: UUID?

    package init(provider: String, model: String, key: String? = nil, baseURL: String? = nil) {
        self.provider = provider
        self.model = model
        self.key = key
        self.baseURL = baseURL
    }

    func configure(_ process: Process) {
        var env = ProcessInfo.processInfo.environment
        env["OKUT_CHAT_PROVIDER"] = provider
        env["OKUT_CHAT_MODEL"] = model
        env["OKUT_PROVIDER_KEY"] = key
        env["OKUT_CHAT_BASE"] = baseURL
        env["OKUT_CHAT_START_TURN"] = contextStartTurn?.uuidString
        process.environment = env
    }
}
