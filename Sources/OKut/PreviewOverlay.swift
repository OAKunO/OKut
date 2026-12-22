import OKutCore
import SwiftUI
import simd

struct PreviewOverlay: View {
    let editor: Editor
    let canvas: CGSize
    let fit: Double

    @State private var drag: Drag?
    @GestureState private var dragging = false
    @State private var hoverPoint: CGPoint?
    @State private var hits: [UUID: LoadedHit] = [:]

    @State private var textBounds = PreviewTextBounds()

    private struct HitRequest: Equatable {
        let id: UUID
        let media: Media
        let time: Int64
        let chroma: ChromaKeySettings?
        let mask: VideoMaskSettings?
        let canvas: CGSize
    }

    private struct LoadedHit {
        let request: HitRequest
        let area: PreviewForegroundHitArea?
    }

    private enum Content {
        case title(TextTransform)
        case picture(position: PicturePosition, time: Int64, shape: Path,
                     inverse: CGAffineTransform, alpha: PreviewForegroundHitArea?)

        var isTitle: Bool {
            if case .title = self { return true }
            return false
        }

    }

    private struct Item {
        let clip: PlacedClip
        let content: Content
        let bounds: CGRect
        var quad: PerspectiveQuad?
        var inverseProjection: simd_double3x3?
        var showsPins = false
        var fit = 1.0
        var viewport = CGSize.zero

        func handlePoint(_ corner: Corner) -> CGPoint {
            guard showsPins, let p = quad?[corner.pin] else { return corner.point(in: outline) }
            // Keep an off-canvas pin reachable. Drag deltas still start from its actual canvas coordinate.
            return CGPoint(x: min(viewport.width - 4, max(4, p.x * fit)),
                           y: min(viewport.height - 4, max(4, p.y * fit)))
        }

        var outline: CGRect {
            bounds.insetBy(dx: -5, dy: -5)
        }

        func handles(at point: CGPoint) -> Corner? {
            guard content.isTitle || showsPins else { return nil }
            var nearest: Corner?
            var distance: CGFloat = 9
            for corner in Corner.allCases {
                let handle = handlePoint(corner)
                let delta = hypot(handle.x - point.x, handle.y - point.y)
                if delta <= distance {
                    nearest = corner
                    distance = delta
                }
            }
            return nearest
        }

        func contains(_ point: CGPoint) -> Bool {
            switch content {
            case .title: return outline.contains(point)
            case .picture(_, _, let shape, let inverse, let alpha):
                if let quad {
                    let p = CGPoint(x: point.x / fit, y: point.y / fit)
                    let uv: CGPoint
                    if let inverseProjection {
                        let v = inverseProjection * SIMD3(p.x, p.y, 1)
                        guard abs(v.z) > 1e-10 else { return false }
                        uv = CGPoint(x: v.x / v.z, y: v.y / v.z)
                    } else if let folded = quad.foldedSourcePoint(at: p) {
                        uv = folded
                    } else { return false }
                    return shape.contains(uv.applying(inverse.inverted())) && (alpha?.contains(uv) ?? true)
                }
                return shape.contains(point) && (alpha?.contains(point.applying(inverse)) ?? true)
            }
        }
    }

    private struct Drag {
        let item: Item
        let corner: Corner?
        let fit: Double
        var snap = TextCenterSnap()

        mutating func translation(_ movement: CGSize, in canvas: CGSize) -> CGSize {
            let center = CGSize(width: canvas.width * fit / 2 - item.bounds.midX,
                                height: canvas.height * fit / 2 - item.bounds.midY)
            let offset = snap.translation(movement, toward: center)
            return CGSize(width: offset.width / fit, height: offset.height / fit)
        }

        mutating func textTransform(_ transform: TextTransform, for movement: CGSize, in canvas: CGSize) -> TextTransform {
            guard let corner else {
                return transform.translated(by: translation(movement, in: canvas))
            }
            let handle = corner.point(in: item.bounds)
            let anchor = corner.opposite.point(in: item.bounds)
            let horizontal = handle.x - anchor.x
            let vertical = handle.y - anchor.y
            let length = horizontal * horizontal + vertical * vertical
            guard length > 0 else { return transform }
            let change = (movement.width * horizontal + movement.height * vertical) / length
            return transform.resized(by: 1 + change, from: CGPoint(x: anchor.x / fit, y: anchor.y / fit), in: canvas)
        }
    }

    private enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        var pin: PerspectivePin {
            switch self {
            case .topLeft: .pinTopLeft
            case .topRight: .pinTopRight
            case .bottomLeft: .pinBottomLeft
            case .bottomRight: .pinBottomRight
            }
        }

        var opposite: Self {
            switch self {
            case .topLeft: return .bottomRight
            case .topRight: return .bottomLeft
            case .bottomLeft: return .topRight
            case .bottomRight: return .topLeft
            }
        }

        var pointer: PointerStyle {
            switch self {
            case .topLeft: return .frameResize(position: .topLeading)
            case .topRight: return .frameResize(position: .topTrailing)
            case .bottomLeft: return .frameResize(position: .bottomLeading)
            case .bottomRight: return .frameResize(position: .bottomTrailing)
            }
        }

        func point(in rect: CGRect) -> CGPoint {
            CGPoint(x: self == .topLeft || self == .bottomLeft ? rect.minX : rect.maxX,
                    y: self == .topLeft || self == .topRight ? rect.minY : rect.maxY)
        }
    }

    var body: some View {
        let (items, requests) = scene
        let selected = items.first { editor.selection == .clip($0.clip.id) }
        // Footage and captions stay on the same AVPlayerLayer during playback and editing.
        SwiftUI.Canvas { context, size in
            guard let selected else { return }
            if let drag, drag.item.clip.id == selected.clip.id {
                let guides = Path { path in
                    if drag.snap.x {
                        path.move(to: CGPoint(x: size.width / 2, y: 0))
                        path.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                    }
                    if drag.snap.y {
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                    }
                }
                context.stroke(guides, with: .color(.black.opacity(0.45)), lineWidth: 2.5)
                context.stroke(guides, with: .color(Style.warm), lineWidth: 1)
            }
            let outline = selected.outline
            let line: Path
            if let quad = selected.quad {
                line = Path { path in
                    path.addLines(quad.perimeter.map { CGPoint(x: $0.x * fit, y: $0.y * fit) })
                    path.closeSubpath()
                }
            } else if case .picture(_, _, let shape, _, nil) = selected.content {
                line = shape
            } else {
                line = Path(outline)
            }
            context.stroke(line, with: .color(.black.opacity(0.55)), lineWidth: 2.5)
            context.stroke(line, with: .color(Style.warm), lineWidth: 1)
            guard selected.content.isTitle || selected.showsPins else { return }
            for corner in Corner.allCases {
                let point = selected.handlePoint(corner)
                let rect = CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7)
                let handle = Path(roundedRect: rect, cornerRadius: 1.5)
                context.fill(handle, with: .color(Style.white))
                context.stroke(handle, with: .color(Style.gold), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .pointerStyle(pointer(items: items, selected: selected))
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hoverPoint = point
            case .ended: hoverPoint = nil
            }
        }
        .gesture(dragGesture(items: items, selected: selected).exclusively(before: SpatialTapGesture().onEnded { tap in
            if selected?.handles(at: tap.location) != nil { return }
            if let item = target(at: tap.location, in: items) {
                editor.selectPreviewClip(item.clip)
            } else if selected != nil || editor.selectedClip?.clip.textStyle != nil {
                editor.clearSelection()
            }
        }))
        .task(id: requests) { await loadHits(requests) }
        .onChange(of: dragging) { _, active in
            if !active { finishDrag() }
        }
        .onDisappear(perform: finishDrag)
        .accessibilityHidden(true)
    }

    private var scene: (items: [Item], requests: [HitRequest]) {
        let time = editor.displayedTimelineFrame
        let mapping = CGAffineTransform(scaleX: fit, y: fit)
        var items: [Item] = []
        var requests: [HitRequest] = []
        for track in editor.draft.tracks {
            guard let clip = track.placements(intersecting: time...time).first(where: { time < $0.end }) else { continue }
            if let style = clip.clip.textStyle {
                guard style.opacity > 0, let bounds = textBounds.bounds(on: track.id, style: style, canvas: canvas) else { continue }
                items.append(Item(clip: clip, content: .title(style.transform), bounds: bounds.applying(mapping)))
                continue
            }
            guard let media = editor.media(for: clip.clip.mediaID), media.kind == .video || media.kind == .image else { continue }
            let settings = clip.clip.videoAdjustments ?? VideoAdjustments()
            let localTime = time - clip.position
            let values = settings.sample(at: localTime)
            guard values.opacity > 0 else { continue }
            let source = CGSize(width: media.canvas.width, height: media.canvas.height)
            let size = values.size(source: source, canvas: canvas)
            guard size.width > 0, size.height > 0 else { continue }
            let transform = values.previewTransform(source: source, canvas: canvas).concatenating(mapping)
            let rect = CGRect(origin: .zero, size: size)
            let corners = values.corners
            let limit = min(size.width, size.height) / 2
            let radii = RectangleCornerRadii(topLeading: min(limit, corners.topLeft), bottomLeading: min(limit, corners.bottomLeft),
                                            bottomTrailing: min(limit, corners.bottomRight), topTrailing: min(limit, corners.topRight))
            let outline = corners[.all] == 0 ? Path(rect) : UnevenRoundedRectangle(cornerRadii: radii, style: .circular).path(in: rect)
            let shape = outline.applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height).concatenating(transform))
            let chroma = settings.chromaKey.flatMap { $0.enabled ? $0 : nil }
            var alpha: PreviewForegroundHitArea?
            var visible = true
            if !editor.isPlaying, media.isCompound || chroma != nil || settings.mask != nil || media.kind == .image {
                let offset = media.kind == .image ? 0
                    : min(clip.clip.sourceDuration - 1, clip.clip.timeMap.sourceOffset(at: Double(localTime)))
                let request = HitRequest(id: clip.id, media: media, time: clip.clip.start + offset,
                                         chroma: chroma, mask: settings.mask, canvas: canvas)
                requests.append(request)
                if let hit = hits[clip.id], hit.request == request {
                    alpha = hit.area
                    visible = alpha != nil
                }
            }
            let showsPins = editor.perspectivePinClipID == clip.id && editor.selection == .clip(clip.id)
            if visible || showsPins {
                let content = Content.picture(position: values.position, time: localTime, shape: shape,
                                              inverse: transform.inverted(), alpha: alpha)
                let bounds = alpha?.bounds.applying(transform) ?? shape.boundingRect
                if showsPins || settings.perspective.affectsPicture {
                    let quad = settings.quad(at: localTime, source: source, canvas: canvas)
                    let bounds = quad.perimeter.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
                    items.append(Item(clip: clip, content: content, bounds: bounds.applying(mapping),
                                      quad: quad, inverseProjection: quad.inverseProjection(), showsPins: showsPins, fit: fit,
                                      viewport: CGSize(width: canvas.width * fit, height: canvas.height * fit)))
                } else {
                    items.append(Item(clip: clip, content: content, bounds: bounds))
                }
            }
            if media.aiVideoMode == .picture && values.opacity >= 100 { break }
        }
        return (items, requests)
    }

    private func loadHits(_ requests: [HitRequest]) async {
        let previous = hits
        var loaded: [UUID: LoadedHit] = [:]
        if requests.contains(where: { previous[$0.id]?.request != $0 }) {
            // Skip transient frames during a scrub and leave the player to render its normal frame stream.
            try? await Task.sleep(for: .milliseconds(45))
        }
        for request in requests {
            guard !Task.isCancelled else { return }
            if let hit = previous[request.id], hit.request == request {
                loaded[request.id] = hit
            } else {
                let area = await PreviewForegroundHitArea.load(media: request.media, time: request.time, chroma: request.chroma,
                                                               mask: request.mask, canvas: request.canvas)
                loaded[request.id] = LoadedHit(request: request, area: area)
            }
        }
        if !Task.isCancelled { hits = loaded }
    }

    private func pointer(items: [Item], selected: Item?) -> PointerStyle {
        if let drag { return drag.corner?.pointer ?? .grabActive }
        guard let point = hoverPoint else { return .default }
        if let corner = selected?.handles(at: point) { return corner.pointer }
        return target(at: point, in: items) == nil ? .default : .grabIdle
    }

    private func target(at point: CGPoint, in items: [Item]) -> Item? {
        items.first { $0.contains(point) }
    }

    private func dragGesture(items: [Item], selected: Item?) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                if drag == nil {
                    let corner = selected?.handles(at: value.startLocation)
                    let item = corner == nil ? target(at: value.startLocation, in: items) : selected
                    guard let item else { return }
                    editor.selectPreviewClip(item.clip)
                    drag = Drag(item: item, corner: corner, fit: fit)
                }
                updateDrag(by: value.translation)
            }
            .onEnded { value in
                updateDrag(by: value.translation)
                finishDrag()
            }
    }

    private func updateDrag(by movement: CGSize) {
        guard var drag else { return }
        let id = drag.item.clip.id
        switch drag.item.content {
        case .title(let original):
            let transform = drag.textTransform(original, for: movement, in: canvas)
            editor.setTextTransform(id, to: transform, isDragging: true)
        case .picture(let original, let time, _, _, _):
            if let pin = drag.corner?.pin, let point = drag.item.quad?[pin],
               let media = editor.media(for: drag.item.clip.clip.mediaID) {
                let range = VideoAdjustments.positionRange
                let target = CGPoint(x: min(range.upperBound, max(range.lowerBound, point.x + movement.width / drag.fit)),
                                     y: min(range.upperBound, max(range.lowerBound, point.y + movement.height / drag.fit)))
                let source = CGSize(width: media.canvas.width, height: media.canvas.height)
                editor.editVideo(id, bringIntoView: false) { settings, _ in
                    let geometry = settings.perspectiveGeometry(at: time, source: source, canvas: canvas)
                    settings.perspective[pin].edit(geometry.offset(pin, for: target), at: time)
                }
                return
            }
            let offset = drag.translation(movement, in: canvas)
            let range = VideoAdjustments.positionRange
            let position = PicturePosition(x: min(range.upperBound, max(range.lowerBound, original.x + offset.width)),
                                           y: min(range.upperBound, max(range.lowerBound, original.y + offset.height)))
            editor.setPreviewPicturePosition(id, to: position, at: time)
        }
        if self.drag?.snap != drag.snap { self.drag = drag }
    }

    private func finishDrag() {
        guard drag != nil else { return }
        drag = nil
        editor.finishPictureAdjustment()
    }
}
