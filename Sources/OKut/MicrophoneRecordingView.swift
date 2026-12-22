import AVFoundation
import SwiftUI

struct MicrophoneRecordingButton: View {
    let editor: Editor

    var body: some View {
        @Bindable var recorder = editor.microphone
        Button {
            recorder.issue = nil
            recorder.isPresented = true
        } label: {
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Style.ink)
                .frame(width: 30, height: 30)
                .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Style.line) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("录音")
        .help("选择麦克风并录音")
        .sheet(isPresented: $recorder.isPresented) {
            MicrophoneRecordingSheet(recorder: recorder, start: editor.recordAudio(from:))
        }
    }
}

private struct MicrophoneRecordingSheet: View {
    let recorder: MicrophoneRecorder
    let start: (String) -> Void
    @AppStorage("microphone.preferredInput") private var preferredInput = ""
    @State private var inputs: [AVCaptureDevice] = []
    @State private var selectedID = ""
    @State private var permission = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var requestingAccess = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("录音", systemImage: "mic.fill").font(.headline)
            Picker("录音来源", selection: $selectedID) {
                if inputs.isEmpty { Text("未检测到麦克风").tag("") }
                ForEach(inputs, id: \.uniqueID) { input in
                    Text(input.localizedName).tag(input.uniqueID)
                }
            }
            .disabled(recorder.phase != .idle || inputs.isEmpty)

            if let issue = recorder.issue {
                Text(issue).foregroundStyle(Style.warning).textSelection(.enabled)
            }
            HStack {
                switch recorder.phase {
                case .idle:
                    Button("关闭") { recorder.isPresented = false }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    switch permission {
                    case .authorized:
                        Button("开始录音") {
                            preferredInput = selectedID
                            start(selectedID)
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(selectedID.isEmpty)
                    case .notDetermined:
                        Button("允许使用麦克风") {
                            requestingAccess = true
                            Task {
                                _ = await AVCaptureDevice.requestAccess(for: .audio)
                                refreshInputs()
                                requestingAccess = false
                            }
                        }
                        .disabled(requestingAccess)
                    default:
                        Button("打开麦克风权限设置") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                case .starting, .recording:
                    Circle().fill(.red).frame(width: 8, height: 8)
                    if case .recording(let since) = recorder.phase {
                        Text(since, style: .timer).monospacedDigit().accessibilityLabel("录音时长")
                    } else {
                        Text("正在启动…")
                    }
                    Spacer()
                    Button("停止并导入", action: recorder.stop).keyboardShortcut(.defaultAction)
                case .saving:
                    ProgressView().controlSize(.small)
                    Text("正在保存录音…")
                }
            }
        }
        .padding(22)
        .frame(width: 380, alignment: .leading)
        .background(Style.paper)
        .interactiveDismissDisabled(recorder.phase != .idle)
        .onAppear(perform: refreshInputs)
        .onChange(of: recorder.phase) { _, phase in
            if phase == .idle { refreshInputs() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refreshInputs() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refreshInputs() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshInputs() }
    }

    private func refreshInputs() {
        permission = AVCaptureDevice.authorizationStatus(for: .audio)
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                                          position: .unspecified)
        let available = discovery.devices
        if recorder.phase != .idle {
            if !available.contains(where: { $0.uniqueID == selectedID }) { recorder.stop() }
            return
        }
        inputs = available
        let candidates = [selectedID, preferredInput, AVCaptureDevice.default(for: .audio)?.uniqueID]
        selectedID = candidates.compactMap { $0 }.first { id in available.contains { $0.uniqueID == id } }
            ?? available.first?.uniqueID ?? ""
    }
}
