import Foundation
import OKutCore

enum ChatProvider: String, Codable, CaseIterable, Identifiable {
    case local, openai, deepseek, custom
    var id: Self { self }
    var title: String {
        switch self { case .local: "本机 Codex"; case .openai: "GPT API"; case .deepseek: "DeepSeek API"; case .custom: "自定义 API" }
    }
    var defaultModel: String {
        switch self { case .local: "gpt-6.2-sol"; case .openai: "gpt-5.4"; case .deepseek: "deepseek-flash"; case .custom: "" }
    }
}

enum DeepSeekPreset: String, CaseIterable, Identifiable {
    case flash = "deepseek-flash"
    case pro = "deepseek-v4-pro"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .flash: "DeepSeek V4.1 Flash 1017"
        case .pro: "DeepSeek V4 Pro 0813"
        }
    }

    static func canonical(_ model: String) -> String {
        ["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"].contains(model) ? Self.flash.id : model
    }
}

struct ChatModelChoice: Identifiable {
    struct ID: Hashable {
        let profile: UUID
        let model: String
    }
    let profile: ChatModelProfile
    let model: String
    var id: ID { ID(profile: profile.id, model: model) }
    var name: String {
        guard profile.provider == .deepseek else { return profile.name }
        let title = DeepSeekPreset(rawValue: model)?.title ?? model
        return profile.name == profile.provider.title ? title : profile.name + " · " + title
    }
}

struct ChatModelProfile: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var provider: ChatProvider
    var model: String
    var baseURL: String? = nil
    var apiKey: String? = nil

    var preferredChoice: ChatModelChoice {
        ChatModelChoice(profile: self, model: provider == .deepseek ? DeepSeekPreset.canonical(model) : model)
    }

    var choices: [ChatModelChoice] {
        guard provider == .deepseek else { return [preferredChoice] }
        let known = DeepSeekPreset.allCases.map { ChatModelChoice(profile: self, model: $0.id) }
        return known.contains { $0.id == preferredChoice.id } ? known : known + [preferredChoice]
    }

    static let local = ChatModelProfile(id: UUID(uuidString: "AB18C795-B753-4000-8000-000000000001")!,
                                       name: ChatProvider.local.title, provider: .local, model: ChatProvider.local.defaultModel)
}

@MainActor @Observable
final class ChatModelLibrary {
    static let shared = ChatModelLibrary()
    private(set) var profiles: [ChatModelProfile]
    private var defaultID: UUID
    private var defaultModel: String?

    init() {
        let prefs = UserDefaults.standard
        let savedData = prefs.data(forKey: "chat.modelProfiles")
        var saved = savedData.flatMap { try? JSONDecoder().decode([ChatModelProfile].self, from: $0) } ?? []
        let bundled = Bundle.main.url(forResource: "BundledChatModel", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(ChatModelProfile.self, from: $0) }
        // Import once so subsequent edits, key rotation and profile removal remain authoritative.
        if let bundled, bundled.id != ChatModelProfile.local.id, bundled.provider != .local,
           let key = bundled.apiKey, !key.isEmpty,
           prefs.string(forKey: "chat.importedBundledModel") != bundled.id.uuidString {
            if let index = saved.firstIndex(where: { $0.id == bundled.id }) {
                if saved[index].provider == bundled.provider && saved[index].baseURL == bundled.baseURL &&
                    saved[index].apiKey?.isEmpty != false { saved[index].apiKey = key }
            } else { saved.append(bundled) }
            prefs.set(try? JSONEncoder().encode(saved), forKey: "chat.modelProfiles")
            prefs.set(bundled.id.uuidString, forKey: "chat.importedBundledModel")
        }
        profiles = [.local] + saved.filter { $0.id != ChatModelProfile.local.id }
        let initial = bundled?.preferredChoice ?? ChatModelProfile.local.preferredChoice
        defaultModel = prefs.string(forKey: "chat.defaultModelVariant") ?? initial.model
        defaultID = prefs.string(forKey: "chat.defaultModel").flatMap(UUID.init(uuidString:)) ?? initial.id.profile
    }

    var choices: [ChatModelChoice] { profiles.flatMap(\.choices) }

    func choice(_ id: ChatModelChoice.ID?) -> ChatModelChoice {
        if let id, let selected = choices.first(where: { $0.id == id }) { return selected }
        let profile = profiles.first { $0.id == defaultID } ?? .local
        return profile.choices.first { $0.model == defaultModel } ?? profile.preferredChoice
    }

    func makeDefault(_ id: ChatModelChoice.ID) {
        defaultID = id.profile
        defaultModel = id.model
        UserDefaults.standard.set(id.profile.uuidString, forKey: "chat.defaultModel")
        UserDefaults.standard.set(id.model, forKey: "chat.defaultModelVariant")
    }

    func route(_ choice: ChatModelChoice) throws -> ChatModelRoute {
        let profile = choice.profile
        let key = profile.provider == .local ? nil : profile.apiKey
        if profile.provider != .local, key?.isEmpty != false {
            throw AIVideoError.worker("请在设置的模型配置中填写一次 API Key，然后重新发送。")
        }
        return ChatModelRoute(provider: profile.provider.rawValue, model: choice.model, key: key, baseURL: profile.baseURL)
    }

    func save(_ input: ChatModelProfile, key: String) throws {
        var profile = input
        let previous = profiles.first { $0.id == profile.id }
        if profile.provider == .custom {
            guard let raw = profile.baseURL, let url = URLComponents(string: raw),
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.scheme == "https" ||
                     (url.scheme == "http" && ["localhost","127.0.0.1","[::1]","::1"].contains(host)) else {
                throw AIVideoError.worker("请填写有效的 HTTPS 基础地址，本机服务也支持 HTTP。")
            }
            if let previous, previous.baseURL != raw && key.isEmpty {
                throw AIVideoError.worker("更换服务地址时，请填写该服务的 API Key。")
            }
        }
        if profile.provider != .local {
            if key.isEmpty, previous?.provider != profile.provider || previous?.baseURL != profile.baseURL {
                throw AIVideoError.worker("请填写当前服务的 API Key。")
            }
            profile.apiKey = key.isEmpty ? previous?.apiKey : key
            guard profile.apiKey?.isEmpty == false else { throw AIVideoError.worker("请填写 API Key。") }
        } else { profile.apiKey = nil }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile }
        else { profiles.append(profile) }
        persist()
    }

    func remove(_ profile: ChatModelProfile) {
        guard profile.id != ChatModelProfile.local.id else { return }
        profiles.removeAll { $0.id == profile.id }
        if defaultID == profile.id { makeDefault(ChatModelProfile.local.preferredChoice.id) }
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(profiles.filter { $0.id != ChatModelProfile.local.id }), forKey: "chat.modelProfiles")
    }

    func connectLocal() async throws {
        try await Task.detached {
            guard let script = ModelResources.script("model_gateway") else { throw AIVideoError.worker("缺少模型连接组件。") }
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-IB", script.path, "--check-local"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw AIVideoError.worker(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
        }.value
        makeDefault(ChatModelProfile.local.preferredChoice.id)
    }
}
