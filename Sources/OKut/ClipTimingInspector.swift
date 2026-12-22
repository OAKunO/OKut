import OKutCore
import SwiftUI

struct ClipSpeedInspector: View {
    let editor: Editor
    let clip: PlacedClip

    private static let presets = [1.0, 2.0, 5.0, 10.0]
    private var value: Double { clip.clip.speed?.value(at: editor.speedFrame(in: clip)) ?? 1 }
    private var audioClip: Clip? {
        if editor.selectedClipIsAudio || clip.clip.embeddedAudio == true { return clip.clip }
        guard editor.linkedSelectionEnabled else { return nil }
        let paired = editor.draft.alignedCounterparts(for: [clip.id])
        return editor.draft.audioTracks.lazy.flatMap(\.placements).first { paired.contains($0.id) }?.clip
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("播放速度")
                Spacer()
                ClipKeyButtons(title: "倍速", editor: editor, clip: clip,
                               keys: (clip.clip.speed?.rate.keys ?? []).compactMap { editor.speedKeyTime(in: clip, sourceTime: $0.time) }) {
                    editor.editSpeed(clip.id) { settings, time in
                        settings.rate.setKey(at: time, enabled: !settings.rate.keys.contains { $0.time == time })
                    }
                }
            }
            HStack(alignment: .top, spacing: 6) {
                EditorSlider(value: Binding(get: { value }, set: { set(($0 * 20).rounded() / 20) }),
                             range: ClipSpeed.range, label: "倍速滑块", presets: Self.presets)
                PictureNumberField(label: "倍速", value: value, range: ClipSpeed.range,
                                   suffix: "X", decimals: 2, arrowStep: ClipSpeed.arrowStep, canScrub: true, commit: set)
            }
            if let audioClip {
                Toggle("随倍速变调", isOn: Binding(get: { audioClip.changesPitch }, set: {
                    editor.setChangesPitch($0, for: clip.id)
                }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("关闭时保留原音高；开启后，加速会升调，减速会降调。")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Style.ink)
    }

    private func set(_ speed: Double) {
        editor.editSpeed(clip.id) { settings, time in
            settings.rate.edit(min(ClipSpeed.range.upperBound, max(ClipSpeed.range.lowerBound, speed)), at: time)
        }
    }
}

struct ClipAudioInspector: View {
    let editor: Editor
    let clip: PlacedClip

    private var settings: ClipAudio { clip.clip.audio ?? ClipAudio() }
    private var decibels: Double { ClipGain.decibels(linear: settings.volume.value(at: editor.videoFrame(in: clip))) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("音量")
                Spacer()
                ClipKeyButtons(title: "音量", editor: editor, clip: clip,
                               keys: settings.volume.keys.compactMap { editor.videoKeyTime(in: clip, localTime: $0.time) }) {
                    editor.editAudio(clip.id) { audio, time in
                        audio.volume.setKey(at: time, enabled: !audio.volume.keys.contains { $0.time == time })
                    }
                }
            }
            HStack(alignment: .top, spacing: 6) {
                EditorSlider(value: Binding(get: { ClipGain.position(for: decibels) }, set: { position in
                    let db = ClipGain.decibels(at: position)
                    setVolume((db * 10).rounded() / 10)
                }), range: 0...1, label: "音量滑块", presets: [ClipGain.unityPosition], presetLabel: { _ in "0 dB" },
                   valueDescription: ClipGain.label(decibels) + " dB")
                PictureNumberField(label: "音量", value: decibels, range: -.infinity...ClipGain.maximumDB, suffix: "dB",
                                   decimals: 1, canScrub: true, usesDecibels: true, commit: setVolume)
            }
            fadeRow("渐入", leading: true)
            fadeRow("渐出", leading: false)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Style.ink)
    }

    private func fadeRow(_ label: String, leading: Bool) -> some View {
        let duration = clip.clip.duration
        let seconds = EditTime.seconds(settings.fadeDuration(leading: leading, within: duration))
        let range = 0...max(0.001, EditTime.seconds(duration))
        let set: (Double) -> Void = { seconds in
            editor.editAudio(clip.id) { audio, _ in
                audio.setFade(leading: leading, length: Int64((seconds * Double(EditTime.scale)).rounded()), within: duration)
            }
        }
        return HStack(spacing: 6) {
            Text(label).fixedSize()
            EditorSlider(value: Binding(get: { seconds }, set: set), range: range, label: "\(label)滑块")
            PictureNumberField(label: label, value: seconds, range: range, suffix: "秒",
                               decimals: 2, canScrub: true, commit: set)
        }
    }

    private func setVolume(_ value: Double) {
        editor.editAudio(clip.id) { audio, time in
            audio.volume.edit(ClipGain.linear(decibels: value), at: time)
        }
    }
}

private struct ClipKeyButtons: View {
    let title: String
    let editor: Editor
    let clip: PlacedClip
    let keys: [Int64]
    let toggle: () -> Void

    var body: some View {
        let frame = clip.position + editor.videoFrame(in: clip)
        let onKey = keys.contains(frame)
        let previous = keys.filter { $0 < frame }.max()
        let next = keys.filter { $0 > frame }.min()
        HStack(spacing: 2) {
            button("chevron.left", "\(title) · 上一个关键帧") {
                if let previous { editor.scrubTimeline(to: previous) }
            }.disabled(previous == nil)
            button(onKey ? "diamond.fill" : "diamond", "\(title) · \(onKey ? "删除" : "添加")关键帧", action: toggle)
                .disabled(editor.videoKeyTime(in: clip, localTime: editor.videoFrame(in: clip)) == nil)
            button("chevron.right", "\(title) · 下一个关键帧") {
                if let next { editor.scrubTimeline(to: next) }
            }.disabled(next == nil)
        }
    }

    private func button(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(QuietButtonStyle())
            .accessibilityLabel(label)
            .help(label)
    }
}
