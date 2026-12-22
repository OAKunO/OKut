import SwiftUI

struct ChatModelSettingsView: View {
    @AppStorage("video.allowFullAccess") private var fullAccess = false
    private let library = ChatModelLibrary.shared
    @State private var form: ChatModelProfile?
    @State private var notice: String?
    @State private var connecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("默认对话模型", selection: Binding(get: { library.choice(nil).id }, set: library.makeDefault)) {
                ForEach(library.choices) { p in Text(p.name).tag(p.id) }
            }
            Text("在视频对话输入 / 可以切换模型。每条任务从分析到制作都使用发送时选定的配置。")
                .font(.caption).foregroundStyle(Style.muted)
            Divider()
            Toggle("允许本机 Codex 制作 AI 视频时完全访问", isOn: $fullAccess)
                .toggleStyle(.switch).controlSize(.small).tint(Style.gold)
            Text("默认只写入工作区。开启后，生成命令可以读写工作区外的文件，仅对可信项目开启。")
                .font(.caption).foregroundStyle(Style.muted)
            Divider()
            ForEach(library.profiles) { profile in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: profile.name)
                        Text(verbatim: profile.provider == .deepseek ? profile.choices.map(\.model).joined(separator: " · ") : profile.model).font(.caption).foregroundStyle(Style.muted)
                    }
                    Spacer()
                    if profile.id == ChatModelProfile.local.id {
                        Button(connecting ? "正在连接…" : "连接本机 Codex") {
                            connecting = true
                            Task {
                                defer { connecting = false }
                                do { try await library.connectLocal(); notice = "已连接本机 Codex，已设为默认模型。" }
                                catch { notice = error.localizedDescription }
                            }
                        }.disabled(connecting)
                    } else {
                        Button("编辑") { begin(profile) }
                        Button {
                            library.remove(profile)
                            if form?.id == profile.id { form = nil }
                            notice = nil
                        } label: { Image(systemName: "trash") }
                        .accessibilityLabel("移除" + profile.name)
                    }
                }
            }
            Menu {
                ForEach(ChatProvider.allCases) { provider in
                    Button(provider.title) {
                        begin(ChatModelProfile(id: UUID(), name: provider.title, provider: provider, model: provider.defaultModel))
                    }
                }
            } label: { Label("添加模型配置", systemImage: "plus") }
            .fixedSize()
            if let profile = form {
                Divider()
                ModelProfileForm(profile: profile, isNew: !library.profiles.contains { $0.id == profile.id },
                                 cancel: { form = nil; notice = nil }) { updated, key in
                    try library.save(updated, key: key)
                    notice = "已保存「" + updated.name + "」。"
                    form = nil
                }.id(profile.id)
            }
            if let notice { Text(notice).font(.caption).foregroundStyle(Style.muted) }
        }
        .buttonStyle(.bordered)
        .textFieldStyle(.roundedBorder)
    }

    private func begin(_ profile: ChatModelProfile) { form = profile; notice = nil }
}

// Keep the text-field bindings alive while AppKit finishes editing on dismissal.
private struct ModelProfileForm: View {
    @State var profile: ChatModelProfile
    let isNew: Bool
    let cancel: () -> Void
    let save: (ChatModelProfile, String) throws -> Void
    @State private var key = ""
    @State private var issue: String?
    @State private var manualModel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("配置名称", text: $profile.name)
            if profile.provider == .custom {
                TextField("Responses API 基础地址", text: Binding(get: { profile.baseURL ?? "" }, set: { profile.baseURL = $0 }))
            }
            if profile.provider == .deepseek {
                Picker("首选模型", selection: deepSeekSelection) {
                    ForEach(DeepSeekPreset.allCases) { preset in Text(preset.title).tag(preset.id) }
                    Text("其他模型 ID").tag("")
                }
                if deepSeekSelection.wrappedValue.isEmpty { TextField("模型 ID", text: $profile.model) }
                Text("保存一次 API Key 后，在视频对话输入 / 即可切换 Flash 和 Pro。")
                    .font(.caption).foregroundStyle(Style.muted)
            } else { TextField("模型 ID", text: $profile.model) }
            if profile.provider != .local {
                SecureField(isNew || profile.apiKey?.isEmpty != false ? "API Key" : "更换 API Key（留空沿用）", text: $key)
                    .accessibilityLabel("API Key")
                Text("此测试版将 API Key 明文保存在本机模型配置中。").font(.caption).foregroundStyle(Style.muted)
            }
            HStack {
                Spacer()
                Button("取消", action: cancel)
                Button("保存配置") {
                    var updated = profile
                    updated.baseURL = updated.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.model = updated.model.trimmingCharacters(in: .whitespacesAndNewlines)
                    do { try save(updated, key.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    catch { issue = error.localizedDescription }
                }
                .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(Style.warning) }
        }
    }

    private var deepSeekSelection: Binding<String> {
        Binding(get: {
            let model = DeepSeekPreset.canonical(profile.model)
            return manualModel ? "" : DeepSeekPreset(rawValue: model)?.id ?? ""
        }, set: { model in
            manualModel = model.isEmpty
            profile.model = model
        })
    }
}
