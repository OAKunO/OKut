import SwiftUI
import OKutCore

/// A single viewport-sized drawing surface. Time coordinates and selection still refer to individual clips.
struct TimelineCaptionStrip: View {
    @Environment(\.displayScale) private var displayScale
    let clips: ArraySlice<PlacedClip>
    let layout: TimelineLayout
    let origin: CGFloat
    let selected: Set<UUID>
    let movingIDs: Set<UUID>
    let joinedClips: Set<UUID>
    let joinedEdge: TimelineClipEdge?
    let keyframes: (PlacedClip) -> [Int64]
    let select: (PlacedClip) -> Void
    @State private var hovered: UUID?

    var body: some View {
        SwiftUI.Canvas { context, size in
            #if ZOOM_QA
            MainActor.assumeIsolated { PanReplay.shared.captionDraws += 1 }
            #endif
            var ordinary = Path(), highlighted = Path(), moving = Path(), movingSelected = Path()
            var slivers = Path(), selectedSlivers = Path(), draggedSlivers = Path()
            var joined = Path()
            for clip in clips {
                let width = layout.clipWidth(clip)
                let x = layout.x(for: clip.position) - origin
                if let joinedEdge, joinedClips.contains(clip.id) {
                    let leading: Double = joinedEdge == .leading ? 0 : 4
                    let trailing: Double = joinedEdge == .trailing ? 0 : 4
                    let rect = CGRect(x: x, y: 0, width: max(1, width - (trailing == 0 ? 0 : 2)), height: size.height)
                    joined.addPath(UnevenRoundedRectangle(topLeadingRadius: leading, bottomLeadingRadius: leading,
                                                          bottomTrailingRadius: trailing, topTrailingRadius: trailing).path(in: rect))
                    continue
                }
                if width < 6 {
                    let gap = min(0.75, width * 0.15)
                    let rect = CGRect(x: x, y: 1, width: max(0.65, width - gap), height: size.height - 2)
                    if movingIDs.contains(clip.id) { draggedSlivers.addRect(rect) }
                    else if selected.contains(clip.id) { selectedSlivers.addRect(rect) }
                    else { slivers.addRect(rect) }
                    continue
                }
                let rect = CGRect(x: x, y: 0.7, width: max(1, width - 2), height: size.height - 1.4)
                let shape = width < 8 ? Path(rect) : Path(roundedRect: rect, cornerRadius: 4)
                let marked = selected.contains(clip.id)
                switch (marked, movingIDs.contains(clip.id)) {
                case (false, false): ordinary.addPath(shape)
                case (true, false): highlighted.addPath(shape)
                case (false, true): moving.addPath(shape)
                case (true, true): movingSelected.addPath(shape)
                }
            }
            func paint(_ path: Path, selected: Bool, opacity: Double = 1) {
                guard !path.isEmpty else { return }
                var layer = context
                layer.opacity = opacity
                layer.fill(path, with: .color(Style.textFill))
                layer.stroke(path, with: .color(selected ? Style.gold : Style.lineStrong), lineWidth: selected ? 1.5 : 0.8)
            }
            context.fill(slivers, with: .color(Style.textAccent.opacity(0.55)))
            context.fill(draggedSlivers, with: .color(Style.textAccent.opacity(0.28)))
            context.fill(selectedSlivers, with: .color(Style.gold))
            paint(ordinary, selected: false)
            paint(highlighted, selected: true)
            paint(moving, selected: false, opacity: Style.timelineDragOpacity)
            paint(movingSelected, selected: true, opacity: Style.timelineDragOpacity)
            context.fill(joined, with: .color(Style.textFill))

            var textIcon: GraphicsContext.ResolvedImage?
            var microphone: GraphicsContext.ResolvedImage?
            for clip in clips {
                let width = layout.clipWidth(clip)
                let marked = selected.contains(clip.id)
                let isSpeechCaption = clip.clip.textStyle?.isSpeechCaption == true
                let showsMicrophone = isSpeechCaption && width >= 16
                guard marked || width >= 32 || showsMicrophone || (width >= 12 && hovered == clip.id) else { continue }
                let x = layout.x(for: clip.position) - origin
                var detail = context
                if movingIDs.contains(clip.id) { detail.opacity = Style.timelineDragOpacity }
                if showsMicrophone {
                    var icon = microphone ?? context.resolve(Image(systemName: Style.speechCaptionIcon))
                    icon.shading = .color(Style.textAccent)
                    microphone = icon
                    detail.draw(icon, in: CGRect(x: x + (width >= 32 ? 5 : (width - 12) / 2),
                                                 y: size.height / 2 - 4.5, width: 10, height: 9))
                }
                if width >= 32 {
                    // Skip measuring titles when there is only room for the clip's silhouette.
                    let left = x + 5, right = x + width - 7, middle = size.height / 2
                    var labelContext = detail
                    labelContext.clip(to: Path(CGRect(x: left, y: 0, width: right - left, height: size.height)))
                    if !isSpeechCaption {
                        let icon = textIcon ?? context.resolve(Image(systemName: Media.Kind.text.icon))
                        textIcon = icon
                        labelContext.draw(icon, in: CGRect(x: left, y: middle - 4.5, width: 10, height: 9))
                    }
                    let title = TimelineLabels.shared.label(clip.clip.textStyle?.label ?? "文本", face: .title, scale: displayScale)
                    let titleX = left + 14
                    title?.draw(in: labelContext, x: titleX, midY: middle)
                    if width > 92, let title {
                        let end = titleX + title.width + 7
                        if let duration = TimelineLabels.shared.label(Style.duration(clip.clip.duration),
                                                                     face: .duration, scale: displayScale),
                           end + duration.width <= right {
                            duration.draw(in: labelContext, x: end, midY: middle)
                        }
                    }
                }
                if width >= 12, marked || hovered == clip.id {
                    var grip = detail
                    grip.opacity *= marked ? 1 : 0.65
                    let joined = joinedClips.contains(clip.id) ? joinedEdge : nil
                    let grips = [(TimelineClipEdge.leading, x + 4), (.trailing, x + width - 6)]
                    for (side, edge) in grips where side != joined {
                        let shape = Path(roundedRect: CGRect(x: edge, y: (size.height - 14) / 2, width: 2, height: 14), cornerRadius: 1)
                        grip.stroke(shape, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
                        grip.fill(shape, with: .color(Style.trimGrip))
                    }
                }
                if marked {
                    for time in keyframes(clip) {
                        let center = layout.x(for: time) - origin
                        var diamond = Path()
                        diamond.move(to: CGPoint(x: center - 4, y: 4))
                        diamond.addLine(to: CGPoint(x: center, y: 0))
                        diamond.addLine(to: CGPoint(x: center + 4, y: 4))
                        diamond.addLine(to: CGPoint(x: center, y: 8))
                        diamond.closeSubpath()
                        detail.fill(diamond, with: .color(Style.gold))
                        detail.stroke(diamond, with: .color(Style.white), lineWidth: 1)
                    }
                }
            }
        }
        .onContinuousHover { phase in
            let id: UUID?
            switch phase {
            case .active(let point):
                id = layout.clip(at: origin + point.x, in: clips)?.id
            case .ended: id = nil
            }
            if hovered != id { hovered = id }
        }
        .help(hovered.flatMap { id in clips.first { $0.id == id } }.map {
            "\($0.clip.textStyle?.label ?? "文本") · \(Style.duration($0.clip.duration))"
        } ?? "")
        .accessibilityRepresentation {
            ZStack(alignment: .leading) {
                ForEach(clips) { clip in
                    let kind = clip.clip.textStyle?.isSpeechCaption == true ? "口播字幕" : "文本片段"
                    Button { select(clip) } label: { Text("\(kind) \(clip.clip.textStyle?.label ?? "文本")") }
                        .accessibilityValue(Style.duration(clip.clip.duration))
                        .accessibilityAddTraits(selected.contains(clip.id) ? .isSelected : [])
                        .frame(width: layout.clipWidth(clip))
                        .offset(x: layout.x(for: clip.position) - origin)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}
