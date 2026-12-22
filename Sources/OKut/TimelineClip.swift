import AppKit
import OKutCore
import SwiftUI

struct TimelineClip: View {
    let placement: PlacedClip
    let media: Media
    let isAudio: Bool
    let images: [CGImage]
    let samples: AudioWaveform?
    let width: Double
    let height: Double
    let visibleOrigin: Double
    let viewport: Double
    let isPlaying: Bool
    let frameCache: TimelineFrameCache
    let selected: Bool
    let keyframeOffsets: [Double]
    let select: () -> Void
    var joinsPreviewAt: TimelineClipEdge?
    var previewTileAnchor: Double?
    var aiStatus: AIVideoSegment.Status?
    @State private var hovering = false

    private static func trimHandleWidth(for width: Double) -> Double { min(10, width / 3) }

    static func trimEdge(at x: Double, width: Double) -> TimelineClipEdge? {
        guard (0...width).contains(x) else { return nil }
        let handle = trimHandleWidth(for: width)
        if x <= handle { return .leading }
        if x >= width - handle { return .trailing }
        return nil
    }

    private var isBoundaryPreview: Bool { previewTileAnchor != nil }
    private var contentWidth: Double { max(1, isBoundaryPreview || joinsPreviewAt == .trailing ? width : width - 2) }
    private var kind: Media.Kind { isAudio ? .audio : media.kind }
    private var videoTint: Style.VideoTint { isAudio ? .standard : Style.VideoTint(media) }
    private var isAIVideo: Bool { videoTint == .aiVideo }
    private var isSpeechCaption: Bool { kind == .text && placement.clip.textStyle?.isSpeechCaption == true }
    private var label: String { placement.clip.textStyle?.label ?? placement.clip.aiTitle ?? media.fileName }
    private var fill: Color { Style.timelineColors(for: kind.trackKind, videoTint: videoTint).fill }
    private var outline: Color {
        if videoTint == .compound { return selected ? Style.compoundAccent : Style.compoundStroke }
        if isAIVideo { return selected ? Style.aiVideoAccent : Style.aiVideoStroke }
        return selected ? Style.gold : (isAudio ? Style.audioStroke : Style.lineStrong)
    }

    var body: some View {
        artwork
            .onHover { hovering = $0 }
            .help("\(label) · \(accessibilityDetails)")
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { select() }
            .accessibilityLabel(Text("\(isSpeechCaption ? "口播字幕" : kind.title + "片段") \(placement.clip.textStyle?.label ?? placement.clip.aiTitle ?? media.name)"))
            .accessibilityValue(Text(accessibilityDetails))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var artwork: some View {
        // The edit target spans the full clip, but a mask on a long clip can span
        // tens of thousands of points. Keep the composited surface inside the buffered viewport.
        let left = max(0, min(contentWidth, floor(visibleOrigin) - 8))
        let right = max(left, min(contentWidth, ceil(visibleOrigin + viewport) + 8))
        let leading: Double = left == 0 && joinsPreviewAt != .leading ? 4 : 0
        let trailing: Double = right == contentWidth && joinsPreviewAt != .trailing ? 4 : 0
        let shape = UnevenRoundedRectangle(topLeadingRadius: leading, bottomLeadingRadius: leading,
                                           bottomTrailingRadius: trailing, topTrailingRadius: trailing)
        let bands = VStack(spacing: 0) {
            if isBoundaryPreview {
                headerFill.frame(height: 15)
            } else {
                header
            }
            if isAudio {
                waveform
                    .frame(height: 25)
            } else if kind == .aiPlaceholder {
                SwiftUI.Canvas { context, size in
                    var stripes = Path()
                    for x in stride(from: -size.height, through: size.width, by: 10) {
                        stripes.move(to: CGPoint(x: x, y: size.height))
                        stripes.addLine(to: CGPoint(x: x + size.height, y: 0))
                    }
                    context.stroke(stripes, with: .color(Style.aiVideoAccent.opacity(0.21)), lineWidth: 1)
                }
                .frame(width: max(1, right - left), height: 34)
                .offset(x: left)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if kind == .image && !isBoundaryPreview {
                Thumb(image: images.first, fallbackIcon: kind.icon)
                    .frame(width: min(60, contentWidth), height: 34)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if kind != .text {
                TimelineFrames(placement: placement, media: media, fallbacks: images, width: contentWidth,
                               visibleOrigin: visibleOrigin, viewport: viewport, isPlaying: isPlaying || kind.isStill, cache: frameCache,
                               tileAnchor: previewTileAnchor ?? 0, fill: videoTint == .standard ? Style.cream : fill)
                    .frame(height: 34)
                    .overlay {
                        if videoTint != .standard {
                            fill.opacity(0.13).allowsHitTesting(false)
                        }
                    }
            }
        }
        .frame(width: contentWidth, height: height, alignment: .topLeading)
        return Group {
            if left == 0 && right == contentWidth {
                bands
            } else {
                bands.offset(x: -left)
                    .frame(width: max(1, right - left), height: height, alignment: .leading)
            }
        }
        .background(fill)
        .clipShape(shape)
        .overlay {
            if joinsPreviewAt == nil && !isBoundaryPreview {
                shape.strokeBorder(outline, lineWidth: selected ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
        }
        .offset(x: left)
        .frame(width: width, height: height, alignment: .leading)
        .overlay(alignment: .leading) { if showsGrips && joinsPreviewAt != .leading { trimHandle } }
        .overlay(alignment: .trailing) { if showsGrips && joinsPreviewAt != .trailing { trimHandle } }
        .overlay(alignment: .topLeading) {
            if !keyframeOffsets.isEmpty { keyframeMarkers }
        }
        .contentShape(Rectangle())
    }

    private var showsGrips: Bool { !isBoundaryPreview && width >= 12 && (selected || hovering) }

    private var trimHandle: some View {
        Capsule()
            .fill(Style.trimGrip)
            .background { Capsule().stroke(.white.opacity(0.9), lineWidth: 1.5) }
            .opacity(selected ? 1 : 0.65)
            .frame(width: 2, height: 14)
            .frame(width: Self.trimHandleWidth(for: width), height: height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var accessibilityDetails: String {
        let duration = Style.duration(placement.clip.duration)
        let frames = keyframeOffsets.isEmpty ? nil : "\(keyframeOffsets.count) 个关键帧"
        return [duration, aiStatus?.title, frames].compactMap { $0 }.joined(separator: "，")
    }

    private var keyframeMarkers: some View {
        let radius = 4.0
        let inset = 5.0
        let left = max(-inset, visibleOrigin - inset)
        let right = min(width + inset, visibleOrigin + viewport + inset)
        return SwiftUI.Canvas { context, _ in
            var diamonds = Path()
            for offset in keyframeOffsets where offset >= left && offset <= right {
                let center = offset - left
                diamonds.move(to: CGPoint(x: center, y: inset - radius))
                diamonds.addLine(to: CGPoint(x: center + radius, y: inset))
                diamonds.addLine(to: CGPoint(x: center, y: inset + radius))
                diamonds.addLine(to: CGPoint(x: center - radius, y: inset))
                diamonds.closeSubpath()
            }
            let ink = videoTint == .standard ? Style.gold : Style.timelineColors(for: .video, videoTint: videoTint).accent
            context.fill(diamonds, with: .color(ink))
            context.stroke(diamonds, with: .color(Style.white), lineWidth: 1)
        }
        .frame(width: max(0, right - left), height: 2 * inset)
        .offset(x: left, y: -inset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var headerFill: Color {
        if videoTint == .compound { return Style.compoundHeader }
        if isAIVideo { return Style.aiVideoHeader }
        return isAudio ? Style.audioHeader : (kind == .text ? fill : Style.warm.opacity(0.56))
    }

    private var header: some View {
        TimelineClipHeader(label: label, duration: placement.clip.duration, kind: kind, isAudio: isAudio,
                           isSpeechCaption: isSpeechCaption, aiStatus: aiStatus, compactStatus: contentWidth < 30)
            .equatable()
            .padding(.horizontal, isAIVideo ? min(5, max(0, (contentWidth - 7) / 2)) : 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: kind == .text ? height : 15)
            .background(headerFill)
            .clipped()
    }

    private var waveform: some View {
        let left = max(0, floor(visibleOrigin) - 4)
        let right = min(contentWidth, ceil(visibleOrigin + viewport) + 4)
        return SwiftUI.Canvas { context, size in
            #if ZOOM_QA
            MainActor.assumeIsolated { PanReplay.shared.waveDraws += 1 }
            #endif
            guard right > left else { return }
            let path = Self.waveformPath(placement: placement, media: media, samples: samples,
                                         contentWidth: contentWidth, left: left, right: right,
                                         height: size.height)
            context.fill(path, with: .color(Style.audioWave))
        }
        .frame(width: max(1, right - left))
        .offset(x: left)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    static func waveformPath(placement: PlacedClip, media: Media, samples: AudioWaveform?, contentWidth: Double,
                             left: Double, right: Double, height: Double) -> Path {
        guard right > left, contentWidth > 0, media.duration > 0 else { return Path() }
        let mid = height / 2
        guard let samples else {
            return Path(CGRect(x: 0, y: mid - 0.35, width: right - left, height: 0.7))
        }
        let sourceLength = Double(media.duration)
        let clipStart = Double(placement.clip.start - media.start) / sourceLength
        let fractionPerPoint = Double(placement.clip.duration) / (sourceLength * contentWidth)
        let timing = placement.clip.speed == nil ? nil : placement.clip.timeMap
        let ticksPerPoint = Double(placement.clip.duration) / contentWidth
        let audio = placement.clip.audio
        func source(at point: Double) -> Double {
            guard let timing else { return clipStart + point * fractionPerPoint }
            return clipStart + Double(timing.sourceOffset(at: point * ticksPerPoint)) / sourceLength
        }
        var top = Path()
        var bottom: [CGPoint] = []
        for x in stride(from: floor(left), through: ceil(right), by: 1) {
            let peak = samples.amplitude(from: source(at: x), to: source(at: min(contentWidth, x + 1)))
            let localTime = Int64((min(x + 0.5, contentWidth) * ticksPerPoint).rounded())
            let gain = audio?.level(at: localTime) ?? 1
            let amplitude = max(0.35, min(1, peak * gain) * (mid - 2))
            let point = CGPoint(x: x - left, y: mid - amplitude)
            if bottom.isEmpty { top.move(to: point) } else { top.addLine(to: point) }
            bottom.append(CGPoint(x: x - left, y: mid + amplitude))
        }
        for point in bottom.reversed() { top.addLine(to: point) }
        top.closeSubpath()
        return top
    }
}

/// The layout proposal changes continuously while zooming. Text, status and the
/// fitting candidates normally stay the same and can keep their measured sizes.
private struct TimelineClipHeader: View, Equatable {
    let label: String
    let duration: Int64
    let kind: Media.Kind
    let isAudio: Bool
    let isSpeechCaption: Bool
    let aiStatus: AIVideoSegment.Status?
    let compactStatus: Bool

    var body: some View {
        Group {
            if let aiStatus, compactStatus {
                // Even the shortest three-character status badge exceeds this width.
                // This is the same final candidate as the adaptive header below.
                AIVideoStatusLabel(status: aiStatus, showsTitle: false)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if let aiStatus {
                ViewThatFits(in: .horizontal) {
                    aiHeadline(aiStatus, showsDuration: true)
                    aiHeadline(aiStatus, showsDuration: false)
                    statusBadge(aiStatus).frame(maxWidth: .infinity, alignment: .trailing)
                    AIVideoStatusLabel(status: aiStatus, showsTitle: false)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        clipLabel
                        durationLabel
                    }
                    clipLabel
                }
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(isAudio ? Style.audioInk : Style.ink)
    }

    private var durationLabel: some View {
        Text(Style.duration(duration))
            .monospacedDigit()
            .foregroundStyle(isAudio ? Style.audioInk : Style.secondary)
    }

    private func aiHeadline(_ status: AIVideoSegment.Status, showsDuration: Bool) -> some View {
        HStack(spacing: 5) {
            clipLabel
            if showsDuration { durationLabel }
            Spacer(minLength: 0)
            statusBadge(status)
        }
    }

    private func statusBadge(_ status: AIVideoSegment.Status) -> some View {
        AIVideoStatusLabel(status: status)
            .padding(.horizontal, 4)
            .frame(height: 13)
            .background(Style.white.opacity(0.85), in: Capsule())
    }

    private var clipLabel: some View {
        HStack(spacing: 4) {
            if kind == .text {
                Image(systemName: isSpeechCaption ? Style.speechCaptionIcon : kind.icon)
                    .foregroundStyle(isSpeechCaption ? Style.textAccent : Style.secondary)
                    .accessibilityHidden(true)
            }
            Text(label)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct TimelineFrames: View {
    let placement: PlacedClip
    let media: Media
    let fallbacks: [CGImage]
    let width: Double
    let visibleOrigin: Double
    let viewport: Double
    let isPlaying: Bool
    let cache: TimelineFrameCache
    let tileAnchor: Double
    let fill: Color

    @State private var revision = 0

    var body: some View {
        let tiles = TimelineFilmstrip.tiles(for: placement, width: width, left: visibleOrigin,
                                            right: visibleOrigin + viewport, anchor: tileAnchor)
        let left = tiles.first?.x ?? 0
        let right = tiles.last.map { $0.x + $0.width } ?? left
        let _ = revision
        let frames = cache.frames(for: media)
        let artwork = SwiftUI.Canvas { context, size in
            TimelineFilmstrip.draw(tiles, media: media, fallbacks: fallbacks, frames: frames,
                                   in: context, at: CGPoint(x: -left, y: 0), height: size.height, fill: fill)
        }
        return Group {
            if left == 0 && right == width {
                artwork
            } else {
                artwork.frame(width: max(1, right - left))
                    .offset(x: left)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .task(id: isPlaying ? [] : tiles.map(\.time), priority: .utility) {
            guard !isPlaying, !tiles.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            if await cache.load(media, times: tiles.map(\.time)) { revision &+= 1 }
        }
    }
}
