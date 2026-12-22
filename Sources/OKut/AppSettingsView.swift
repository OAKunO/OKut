import AppKit
import SwiftUI

struct AppSettingsView: View {
    @Environment(EditorShortcuts.self) private var shortcuts
    @AppStorage(DraftHomePreferences.returnAfterClosingKey)
    private var returnAfterClosingDraft = DraftHomePreferences.defaultReturnAfterClosing
    @State private var recording: EditorCommand?
    @State private var keyMonitor: Any?
    @State private var notice: String?
    @State private var modelTab = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("设置类别", selection: $modelTab) {
                Text("通用").tag(false)
                Text("模型配置").tag(true)
            }.pickerStyle(.segmented)
            ScrollView {
                if modelTab { ChatModelSettingsView().frame(maxWidth: .infinity, alignment: .leading) }
                else { general }
            }
        }
        .padding(18).frame(width: 460, height: 505)
        .foregroundStyle(Style.ink).background(Style.white)
        .onChange(of: AppUpdates.shared.showGeneralSettings, initial: true) {
            if AppUpdates.shared.showGeneralSettings {
                modelTab = false
                AppUpdates.shared.showGeneralSettings = false
            }
        }
        .onChange(of: modelTab) { stopRecording() }
        .onDisappear { stopRecording() }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("关闭草稿后返回主页")
                    .accessibilityHidden(true)
                Spacer()
                Toggle("关闭草稿后返回主页", isOn: $returnAfterClosingDraft)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Style.gold)
            }
            Divider().overlay(Style.line)
            UpdateSettings()
            Divider().overlay(Style.line)
            speechSettings
            Divider().overlay(Style.line)
            HStack {
                Text("快捷键")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("恢复默认") {
                    stopRecording()
                    shortcuts.reset()
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(shortcuts.overrides.isEmpty)
            }
            VStack(spacing: 0) {
                ForEach(EditorCommand.allCases) { command in
                    if command != EditorCommand.allCases.first {
                        Rectangle().fill(Style.line.opacity(0.7)).frame(height: 1)
                    }
                    shortcutRow(command)
                }
            }
            .padding(.horizontal, 10)
            .background(Style.surface, in: RoundedRectangle(cornerRadius: 8))
            Text(notice ?? (recording == nil ? "点击右侧按键修改。" : "按下新快捷键，或按 Esc 取消。"))
                .font(.system(size: 11))
                .foregroundStyle(notice == nil ? Style.muted : Style.warning)
                .frame(minHeight: 15, alignment: .topLeading)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Style.ink)
        .background(Style.white)
        .onDisappear { stopRecording() }
    }

    private var speechSettings: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("口播识别").font(.system(size: 15, weight: .semibold))
            Text("在此 Mac 上使用 Whisper 识别所选音频，并生成可编辑字幕。")
                .font(.system(size: 11)).foregroundStyle(Style.muted)
        }
    }

    private func shortcutRow(_ command: EditorCommand) -> some View {
        let isRecording = recording == command
        return HStack {
            Text(command.title)
            Spacer()
            Button {
                if isRecording { stopRecording() } else { record(command) }
            } label: {
                Text(isRecording ? "等待输入…" : shortcuts[command].label)
                    .frame(minWidth: 62)
            }
            .buttonStyle(WarmButtonStyle(prominent: isRecording))
            .accessibilityLabel("设置\(command.title)快捷键")
            .accessibilityValue(isRecording ? "等待输入" : shortcuts[command].label)
        }
        .padding(.vertical, 3)
    }

    private func record(_ command: EditorCommand) {
        stopRecording()
        guard let window = NSApp.keyWindow else { return }
        recording = command
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            let handled = MainActor.assumeIsolated {
                guard window?.isKeyWindow == true else { return false }
                if event.keyCode == 53 {
                    stopRecording()
                } else if let proposed = EditorShortcut(event: event) {
                    if let conflict = shortcuts.assign(proposed, to: command) {
                        notice = conflict
                    } else {
                        stopRecording()
                    }
                } else {
                    notice = "请按字母、数字、方向键或带修饰键的组合。"
                }
                return true
            }
            return handled ? nil : event
        }
    }

    private func stopRecording() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recording = nil
        notice = nil
    }
}
