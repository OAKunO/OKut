import AVFoundation
import AppKit
import QuartzCore
import SwiftUI

enum PreviewMode: Equatable {
    case editor, window, fullScreen
}

struct PreviewView: View {
    @Environment(EditorShortcuts.self) private var shortcuts
    @State private var resumePlayback = false
    let editor: Editor
    let mode: PreviewMode
    let changeMode: (PreviewMode) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if mode == .editor {
                PanelTitle(title: "预览", icon: "play.rectangle") {
                    if editor.previewMedia != nil {
                        ViewThatFits(in: .horizontal) {
                            Text("源素材").modeLabel()
                            EmptyView()
                        }
                        Button("返回时间线", action: editor.showTimeline)
                            .buttonStyle(QuietButtonStyle())
                    } else {
                        Text("时间线").modeLabel()
                    }
                }
                Rectangle().fill(Style.line).frame(height: 1)
            }
            stage
            Rectangle().fill(Style.line).frame(height: 1)
            VStack(spacing: 0) {
                if mode != .editor {
                    progress
                        .padding(.horizontal, 16)
                        .padding(.top, 9)
                }
                transport
            }
        }
        .background(Style.white)
    }

    private var stage: some View {
        GeometryReader { geometry in
            ZStack {
                if mode == .editor {
                    Style.white
                    DotGrid().opacity(0.39)
                } else {
                    Color.black
                }
                if editor.previewDuration > 0 {
                    let canvas = editor.previewCanvas
                    let inset = CGSize(width: max(1, geometry.size.width - (mode == .editor ? 30 : 0)),
                                       height: max(1, geometry.size.height - (mode == .editor ? 24 : 0)))
                    let factor = min(inset.width / Double(canvas.width), inset.height / Double(canvas.height))
                    let width = Double(canvas.width) * factor
                    let height = Double(canvas.height) * factor
                    if let error = editor.previewIssue {
                        VStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 20))
                                .foregroundStyle(Style.warning)
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundStyle(mode == .editor ? Style.secondary : Color.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                        }
                        .padding(18)
                    } else {
                        PlayerSurface(player: editor.displayPlayer, isPlaying: editor.isPlaying, updatePlayback: editor.updatePlaybackTime)
                            .frame(width: width, height: height)
                            .clipShape(RoundedRectangle(cornerRadius: mode == .editor ? 5 : 0))
                            .shadow(color: mode == .editor ? Style.ink.opacity(0.15) : .clear, radius: 9, x: 0, y: 3)
                            .overlay {
                                if editor.previewMedia == nil, editor.previewReady {
                                    PreviewOverlay(editor: editor, canvas: CGSize(width: canvas.width, height: canvas.height),
                                                   fit: factor)
                                }
                            }
                        if editor.isPreparing && editor.displayPlayer == nil {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                    }
                } else {
                    VStack(spacing: 11) {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: 33, weight: .ultraLight))
                            .foregroundStyle(Style.gold)
                            .frame(width: 68, height: 57)
                            .background(Style.paper.opacity(0.88), in: RoundedRectangle(cornerRadius: 13))
                            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Style.line, lineWidth: 1) }
                        Text("预览画面")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(mode == .editor ? Style.ink : .white)
                        Text("选择素材，或播放时间线上的片段")
                            .font(.system(size: 11))
                            .foregroundStyle(mode == .editor ? Style.secondary : Color.white.opacity(0.72))
                    }
                    .padding(18)
                    .multilineTextAlignment(.center)
                }
            }
        }
        .clipped()
    }

    private var progress: some View {
        let position = Binding(get: { Double(editor.previewTime) }, set: { editor.seekPreview(to: Int64($0.rounded())) })
        return EditorSlider(value: position, range: 0...max(1, Double(editor.previewEnd)), label: "预览进度",
                            valueDescription: Style.timecode(editor.previewTime, canvas: editor.previewCanvas)) { editing in
            if editing {
                resumePlayback = editor.isPlaying
                if resumePlayback { editor.togglePlayback() }
            } else {
                if resumePlayback, !editor.isPlaying, editor.previewTime < editor.previewEnd { editor.togglePlayback() }
                resumePlayback = false
            }
        }
        .disabled(!editor.previewReady)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: "\(editor.previewFrameNumber) 帧")
                        .fontWeight(.semibold)
                        .foregroundStyle(Style.ink)
                    Text(verbatim: "\(editor.previewCanvas.frameRateLabel) fps")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Style.secondary)
                }
                .fixedSize()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Text(Style.timecode(editor.previewTime, canvas: editor.previewCanvas))
                        Text("/").foregroundStyle(Style.handle)
                        Text(Style.timecode(editor.previewEnd, canvas: editor.previewCanvas))
                    }
                    Text(Style.timecode(editor.previewTime, canvas: editor.previewCanvas))
                }
                .foregroundStyle(Style.muted)
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 9) {
                Button { editor.step(-1) } label: { Image(systemName: "backward.end") }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(!EditorCommand.previousFrame.isEnabled(in: editor))
                    .help("上一帧  \(shortcuts[.previousFrame].label)")
                    .accessibilityLabel("上一帧")
                Button(action: editor.togglePlayback) {
                    Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 34, height: 32)
                        .foregroundStyle(Style.ink)
                        .background(editor.previewReady ? Style.warm : Style.cream, in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(!editor.previewReady)
                .help("\(editor.isPlaying ? "暂停" : "播放")  \(shortcuts[.playback].label)")
                .accessibilityLabel(editor.isPlaying ? "暂停" : "播放")
                Button { editor.step(1) } label: { Image(systemName: "forward.end") }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(!EditorCommand.nextFrame.isEnabled(in: editor))
                    .help("下一帧  \(shortcuts[.nextFrame].label)")
                    .accessibilityLabel("下一帧")
            }
            .fixedSize(horizontal: true, vertical: false)
            modeButtons
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }

    private var modeButtons: some View {
        HStack(spacing: 2) {
            switch mode {
            case .editor:
                modeButton("放大预览", icon: "arrow.up.left.and.arrow.down.right", target: .window)
            case .window:
                modeButton("返回基础布局", icon: "rectangle.split.3x3", target: .editor)
                modeButton("全屏预览", icon: "arrow.up.left.and.arrow.down.right", target: .fullScreen)
            case .fullScreen:
                modeButton("退出全屏并返回基础布局", icon: "rectangle.split.3x3", target: .editor)
                modeButton("退出全屏并保留窗口预览", icon: "arrow.down.right.and.arrow.up.left", target: .window)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func modeButton(_ title: String, icon: String, target: PreviewMode) -> some View {
        Button { changeMode(target) } label: {
            Image(systemName: icon)
                .frame(width: 20, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(QuietButtonStyle())
        .help(title)
        .accessibilityLabel(title)
    }
}

private extension Text {
    func modeLabel() -> some View {
        self.font(.system(size: 10, weight: .medium))
            .foregroundStyle(Style.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Style.cream, in: Capsule())
    }
}

private struct DotGrid: View {
    var body: some View {
        SwiftUI.Canvas { context, size in
            var dots = Path()
            for x in stride(from: 11.0, to: size.width, by: 14) {
                for y in stride(from: 10.0, to: size.height, by: 14) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.1, height: 1.1))
                }
            }
            context.fill(dots, with: .color(Style.handle))
        }
        .accessibilityHidden(true)
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer?
    let isPlaying: Bool
    let updatePlayback: () -> Void

    func makeNSView(context: Context) -> PlayerHost { PlayerHost() }

    func updateNSView(_ view: PlayerHost, context: Context) {
        view.show(player)
        view.updatePlayback = updatePlayback
        view.setPlaying(isPlaying)
    }

    static func dismantleNSView(_ view: PlayerHost, coordinator: ()) {
        view.setPlaying(false)
        view.show(nil)
    }

    final class PlayerHost: NSView {
        private var visible: AVPlayerLayer?
        private var pending: AVPlayerLayer?
        private var readiness: NSKeyValueObservation?

        override func makeBackingLayer() -> CALayer {
            let backing = CALayer()
            backing.backgroundColor = NSColor.black.cgColor
            return backing
        }

        func show(_ player: AVPlayer?) {
            wantsLayer = true
            if let player, pending?.player === player { return }
            readiness = nil
            pending?.removeFromSuperlayer()
            pending = nil
            guard let player, let layer else {
                visible?.removeFromSuperlayer()
                visible = nil
                return
            }
            guard visible?.player !== player else { return }
            let next = AVPlayerLayer(player: player)
            next.videoGravity = .resizeAspect
            next.frame = layer.bounds
            next.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            pending = next
            // Decode behind the last good frame. Even a completed seek can precede layer readiness.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.insertSublayer(next, at: 0)
            CATransaction.commit()
            readiness = next.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] candidate, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.pending === candidate, candidate.isReadyForDisplay else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.visible?.removeFromSuperlayer()
                    self.visible = candidate
                    self.pending = nil
                    self.readiness = nil
                    CATransaction.commit()
                }
            }
        }

        var updatePlayback: (() -> Void)?
        private var refresh: CADisplayLink?
        private var playing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            resetDisplayLink()
        }

        func setPlaying(_ next: Bool) {
            guard playing != next else { return }
            playing = next
            resetDisplayLink()
        }

        private func resetDisplayLink() {
            refresh?.invalidate()
            refresh = nil
            guard playing, window != nil else { return }
            let link = displayLink(target: self, selector: #selector(displayFrame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            refresh = link
        }

        @objc private func displayFrame(_ link: CADisplayLink) { updatePlayback?() }
    }
}
