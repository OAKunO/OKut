import AppKit
import AVKit
import OKutCore
import SwiftUI

struct AIVideoSegmentDetail: View {
    let editor: Editor
    let segment: AIVideoSegment
    let name: String
    let back: () -> Void
    @State private var pending: [AIFrameBoundary: String] = [:]
    @State private var focus: AIFrameBoundary?
    @State private var fields = FrameNumberInput.Fields()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    Button {
                        if let focus { commit(focus) }
                        editor.aiFramePick = nil
                        back()
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 22, height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回片段列表")
                    .help("返回片段列表")
                    Text(name).font(.system(size: 13, weight: .semibold))
                }
                HStack(alignment: .top, spacing: 8) {
                    ForEach(AIFrameBoundary.allCases, id: \.self) { boundary in
                        field(boundary)
                    }
                }
                if editor.draft.selectedVideoFrameRange(editor.selectedClipIDs) != nil {
                    Button {
                        pending.removeAll()
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        editor.fillAIFramesFromSelection(for: segment.id)
                    } label: {
                        Label("一键填写", systemImage: "arrow.down.to.line")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(WarmButtonStyle())
                    .help("使用所选视频片段在时间线上的开始帧和结束帧")
                }
                if let issue = editor.aiFrameIssue {
                    Text(issue).foregroundStyle(Style.warning)
                } else if let pick = editor.aiFramePick {
                    Text("点击时间线选取\(pick.boundary == .start ? "开始帧" : "结束帧")，Esc 取消。")
                        .foregroundStyle(Style.secondary)
                }
                generation
            }
            .padding(10)
        }
        .font(.system(size: 11))
        .foregroundStyle(Style.ink)
        .onDisappear {
            for boundary in AIFrameBoundary.allCases { commit(boundary) }
            editor.aiFramePick = nil
            editor.aiFrameIssue = nil
        }
    }

    private var generation: some View {
        let running = editor.generatingAIVideos.contains(segment.id)
        return VStack(alignment: .leading, spacing: 8) {
            Text("提示词").fontWeight(.semibold)
            ScrollableTextInput(text: Binding(
                get: { segment.prompt ?? "" },
                set: { editor.changeAIPrompt($0, for: segment.id) }),
                placeholder: "描述想要的画面、风格或动作", label: "提示词", lines: 2...6)
                .padding(8)
                .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Style.line).allowsHitTesting(false) }
            HStack(spacing: 6) {
                Button { generate(.picture) } label: { Text("直接生成画面").frame(maxWidth: .infinity) }
                    .buttonStyle(WarmButtonStyle(prominent: true, horizontalPadding: 5))
                    .help("让 AI 根据口播从头绘制整幅视频，原片仅供参考")
                Button { generate(.greenScreen) } label: { Text("生成绿幕素材").frame(maxWidth: .infinity) }
                    .buttonStyle(WarmButtonStyle(horizontalPadding: 5))
            }
            .disabled(running || segment.startFrame == nil || segment.endFrame == nil)
            if let status = editor.aiVideoMessage(for: segment.id) {
                HStack {
                    if running { ProgressView().controlSize(.small) }
                    Text(status).foregroundStyle(Style.secondary).textSelection(.enabled)
                    if running {
                        Spacer()
                        Button("取消") { editor.cancelAIVideo(segment.id) }.buttonStyle(.plain)
                    }
                }
            }
            if let asset = editor.draft.aiMedia(for: segment.id), let url = asset.url,
               let clip = editor.draft.track(for: segment.id)?.placements.first(where: { $0.id == segment.id })?.clip {
                AIGeneratedPreview(url: url, clip: clip)
                    .aspectRatio(CGFloat(asset.canvas.width) / CGFloat(asset.canvas.height), contentMode: .fit)
                    .frame(maxHeight: 175)
                    .id("\(url.path)|\(clip.start)|\(clip.sourceDuration)")
            }
        }
    }

    private func generate(_ mode: AIVideoMode) {
        if let focus, !commit(focus) { return }
        editor.generateAIVideo(segment.id, mode: mode)
    }

    private func field(_ boundary: AIFrameBoundary) -> some View {
        let label = boundary == .start ? "开始帧" : "结束帧"
        let target = Editor.AIFramePick(segmentID: segment.id, boundary: boundary)
        let active = editor.aiFramePick == target
        let suggestion = focus == boundary && pending[boundary] == nil ? String(timelineFrame) : nil
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Text(label).fontWeight(.medium)
                if let suggestion, segment.frame(at: boundary) != nil {
                    Spacer(minLength: 0)
                    Text(verbatim: suggestion)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("当前时间线帧号，按回车或 Tab 填入")
                }
            }
            HStack(spacing: 2) {
                FrameNumberInput(fields: fields, boundary: boundary, label: label,
                                 text: pending[boundary] ?? segment.frame(at: boundary).map(String.init) ?? "",
                                 placeholder: suggestion ?? "未设置", confirm: { confirm(boundary) }) { text in
                    pending[boundary] = text
                    editor.aiFrameIssue = nil
                } focusChanged: { editing in
                    if editing {
                        focus = boundary
                        editor.aiFramePick = nil
                    } else {
                        commit(boundary)
                        if focus == boundary { focus = nil }
                    }
                }
                .frame(maxWidth: .infinity)
                Button {
                    if let focus { commit(focus) }
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    focus = nil
                    editor.aiFrameIssue = nil
                    if active {
                        editor.aiFramePick = nil
                    } else {
                        if editor.isPlaying { editor.togglePlayback() }
                        editor.showTimeline()
                        editor.aiFramePick = target
                    }
                } label: {
                    Image(systemName: "scope")
                        .foregroundStyle(active ? Style.gold : Style.secondary)
                        .frame(width: 22, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(editor.draft.duration == 0)
                .accessibilityLabel("从时间线选取" + label)
                .accessibilityAddTraits(active ? .isSelected : [])
                .help("从时间线选取" + label)
            }
            .padding(.leading, 6)
            .padding(.trailing, 2)
            .frame(height: 30)
            .background(active ? Style.softGold : Style.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(active ? Style.gold : Style.line).allowsHitTesting(false) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var timelineFrame: Int64 { editor.displayedTimelineFrame / editor.draft.frameGrid.frameTicks }

    @discardableResult
    private func confirm(_ boundary: AIFrameBoundary) -> Bool {
        if pending[boundary] == nil {
            return editor.setAIFrame(timelineFrame, at: boundary, for: segment.id)
        }
        return commit(boundary)
    }

    @discardableResult
    private func commit(_ boundary: AIFrameBoundary) -> Bool {
        guard let input = pending.removeValue(forKey: boundary) else { return true }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let frame = Int64(text)
        guard text.isEmpty || frame != nil else {
            editor.aiFrameIssue = "请输入从 0 开始的整数帧号。"
            return false
        }
        return editor.setAIFrame(frame, at: boundary, for: segment.id)
    }
}

private struct FrameNumberInput: NSViewRepresentable {
    final class Fields {
        weak var start: Field?
        weak var end: Field?
    }

    let fields: Fields
    let boundary: AIFrameBoundary
    let label: String
    let text: String
    let placeholder: String
    let confirm: () -> Bool
    let changed: (String) -> Void
    let focusChanged: (Bool) -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.textColor = NSColor(Style.ink)
        field.focusRingType = .none
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.lineBreakMode = .byClipping
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = field
        if boundary == .start { fields.start = field } else { fields.end = field }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.input = self
        field.setAccessibilityLabel(label)
        field.placeholderString = placeholder
        if field.stringValue != text { field.stringValue = text }
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        var input: FrameNumberInput?

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { input?.focusChanged(true) }
            return accepted
        }

        func controlTextDidChange(_ notification: Notification) {
            input?.changed(stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            input?.focusChanged(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                if input?.confirm() == true { window?.makeFirstResponder(nil) }
            case #selector(NSResponder.insertTab(_:)):
                if let input, input.confirm() {
                    if input.boundary == .start {
                        window?.makeFirstResponder(input.fields.end)
                    } else {
                        window?.selectNextKeyView(self)
                    }
                }
            case #selector(NSResponder.insertBacktab(_:)):
                guard let input, input.boundary == .end else { return false }
                window?.makeFirstResponder(input.fields.start)
            default: return false
            }
            return true
        }
    }
}

private struct AIGeneratedPreview: NSViewRepresentable {
    let url: URL
    let clip: Clip

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        let item = AVPlayerItem(url: url)
        item.reversePlaybackEndTime = EditTime.cm(clip.start)
        item.forwardPlaybackEndTime = EditTime.cm(clip.start + clip.sourceDuration)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.seek(to: EditTime.cm(clip.start), toleranceBefore: .zero, toleranceAfter: .zero)
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
