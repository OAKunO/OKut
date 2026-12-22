import AppKit
import OKutCore
import SwiftUI

struct TimelineLayout {
    static let toolbarHeight = 46.0
    static let rulerHeight = 36.0
    static let insertHeight = 17.0
    static let audioDividerHeight = 7.0
    static let headWidth = 69.0
    static let audioSpacing = 4.0
    static let laneViewport = "timelineLanes"
    static let defaultMinimumZoom = 0.25
    static let maximumZoom = 4.0
    static let trailingSpace = 78.0
    private static let basePointsPerSecond = 76.0
    private static let rulerSteps: [Double] = [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1_800, 3_600]
    private static let interTrackDropPadding = 3.0
    private static let snapDistance = 7.0

    static func insertionHeight(before index: Int) -> Double {
        index == 0 ? insertHeight : 4
    }

    static func minimumZoom(for duration: Int64, viewportWidth: Double) -> Double {
        guard duration > 0, viewportWidth > trailingSpace + TimelinePinch.fitMargin else { return defaultMinimumZoom }
        let fit = (viewportWidth - trailingSpace - TimelinePinch.fitMargin) / (basePointsPerSecond * EditTime.seconds(duration))
        return min(defaultMinimumZoom, fit)
    }

    let zoom: Double
    let offset: CGPoint

    var pointsPerSecond: Double { Self.basePointsPerSecond * zoom }
    var majorRulerStep: Double {
        let minimum = 70 / pointsPerSecond
        return Self.rulerSteps.first { $0 >= minimum } ?? ceil(minimum / 3_600) * 3_600
    }

    func snapping(at playhead: Int64, holding held: TimelinePlacement? = nil) -> TimelineSnapping {
        let ticksPerPoint = Double(EditTime.scale) / pointsPerSecond
        return TimelineSnapping(playhead: playhead, rulerStep: Int64(majorRulerStep * Double(EditTime.scale)),
                                tolerance: Int64((Self.snapDistance * ticksPerPoint).rounded()), held: held,
                                releaseTolerance: Int64((12 * ticksPerPoint).rounded()))
    }

    func x(for time: Int64) -> Double {
        EditTime.seconds(time) * pointsPerSecond
    }

    func clipWidth(_ clip: PlacedClip) -> Double {
        max(1, x(for: clip.clip.duration))
    }

    func timeRange(from left: Double, through right: Double) -> ClosedRange<Int64> {
        let scale = Double(EditTime.scale) / pointsPerSecond
        return Int64(floor(max(0, left) * scale))...Int64(ceil(max(0, right) * scale))
    }

    func clip(at contentX: Double, in candidates: ArraySlice<PlacedClip>) -> PlacedClip? {
        var low = candidates.startIndex, high = candidates.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if x(for: candidates[middle].position) <= contentX { low = middle + 1 } else { high = middle }
        }
        guard low > candidates.startIndex else { return nil }
        let clip = candidates[low - 1]
        return contentX <= x(for: clip.position) + clipWidth(clip) ? clip : nil
    }

    func clip(at x: Double, on track: TimelineTrack) -> PlacedClip? {
        clip(at: x, in: track.placements(intersecting: timeRange(from: x - 1, through: x)))
    }

    func clipsIntersecting(_ rect: CGRect, rows: TimelineRows) -> Set<UUID> {
        var hits: Set<UUID> = []
        for row in rows.visual + rows.audio where row.clipRange.overlaps(rect.minY..<rect.maxY) {
            for clip in row.track.placements(intersecting: timeRange(from: rect.minX - 1, through: rect.maxX)) {
                let start = x(for: clip.position)
                if start >= rect.maxX { break }
                if start + clipWidth(clip) > rect.minX { hits.insert(clip.id) }
            }
        }
        return hits
    }

    func time(at x: Double) -> Int64 {
        let seconds = max(0, x + offset.x) / pointsPerSecond
        return Int64((seconds * Double(EditTime.scale)).rounded())
    }

    func nearestSnapPoint(to contentX: Double, in times: [Int64]) -> Int64? {
        times.lazy.map { (distance: abs(x(for: $0) - contentX), time: $0) }
            .filter { $0.distance <= Self.snapDistance }
            .min { ($0.distance, $0.time) < ($1.distance, $1.time) }?.time
    }

    func drop(at point: CGPoint, draft: Draft, kind: TimelineTrack.Kind = .video) -> TimelineDrop? {
        let relativeY = point.y - Self.toolbarHeight - 1 - Self.rulerHeight
        guard relativeY >= 0 else { return nil }
        let position = time(at: point.x - Self.headWidth)
        if kind == .video, draft.duration == 0, let track = draft.tracks.first(where: \.isPrimary) {
            return TimelineDrop(destination: .track(track.id), position: 0)
        }
        let destination = moveDestination(at: relativeY, kind: kind, rows: TimelineRows(draft: draft))
        return TimelineDrop(destination: destination, position: draft.duration == 0 ? 0 : position)
    }

    func moveDestination(at viewportY: Double, kind: TimelineTrack.Kind, rows: TimelineRows) -> TimelineDrop.Destination {
        let contentY = viewportY + offset.y
        let audio = kind == .audio
        let lanes = audio ? rows.audio : rows.visual
        let padding = audio ? 2 : Self.interTrackDropPadding
        for (index, lane) in lanes.enumerated() {
            // Use adjacent blank padding as part of the drop zone between tracks.
            let gapEnd = lane.top + (index == 0 ? 0 : padding)
            let trackEnd = lane.bottom - (!audio && index + 1 == lanes.count ? 0 : padding)
            if contentY < gapEnd { return .newTrack(before: lane.id) }
            if contentY < trackEnd {
                if lane.track.kind == kind { return .track(lane.id) }
                let midpoint = (lane.top + lane.bottom) / 2
                let next = index + 1 < lanes.count ? lanes[index + 1].id : nil
                return .newTrack(before: contentY < midpoint ? lane.id : next)
            }
        }
        return .newTrack(before: nil)
    }
}

struct TimelineRows {
    struct Row: Identifiable {
        let track: TimelineTrack
        let top: Double

        var id: UUID { track.id }
        var isText: Bool { track.kind == .text }
        var height: Double { track.isAudio ? 46 : (isText ? 32 : 61) }
        var clipInset: Double { track.isAudio ? 3 : (isText ? 4 : 6) }
        var clipHeight: Double { height - 2 * clipInset }
        var bottom: Double { top + height }
        var clipRange: Range<Double> { (top + clipInset)..<(bottom - clipInset) }
    }

    let visual: [Row]
    let audio: [Row]
    let visualEnd: Double
    let contentHeight: Double

    init(draft: Draft) {
        var y = 0.0
        visual = draft.tracks.enumerated().map { index, track in
            y += TimelineLayout.insertionHeight(before: index)
            let row = Row(track: track, top: y)
            y = row.bottom
            return row
        }
        visualEnd = y
        y += TimelineLayout.audioDividerHeight
        audio = draft.audioTracks.map { track in
            let row = Row(track: track, top: y)
            y = row.bottom + TimelineLayout.audioSpacing
            return row
        }
        contentHeight = audio.isEmpty ? visualEnd + TimelineLayout.insertHeight : y
    }

    func row(at y: Double) -> Row? {
        visual.first { $0.clipRange.contains(y) } ?? audio.first { $0.clipRange.contains(y) }
    }
}

struct TimelineView: View {
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(EditorShortcuts.self) private var shortcuts
    struct Drag: Equatable {
        let media: Media
        let destination: TimelineDrop.Destination
        let plan: TimelinePlacement
    }

    @Bindable var editor: Editor
    let position: TimelineViewport
    @Binding var snappingEnabled: Bool
    var drag: Drag?
    var isLibraryDragging: Bool
    let isInteractive: Bool

    @State private var scroll = ScrollPosition()
    @State private var isDropTarget = false
    @GestureState private var isScrubbing = false
    @State private var scrubSnap: Int64?
    @State private var movement: Movement?
    @GestureState private var draggingClip = false
    @GestureState private var draggingStrip = false
    @GestureState private var draggingMarquee = false
    @State private var marquee: Marquee?
    private struct PinchDisplay {
        let scrollWidth: Double
        var settling = false
    }

    private struct ScrollGeometrySample: Equatable {
        var origin = CGPoint.zero
        var width = 0.0
    }

    @State private var isPanning = false
    @State private var pinchDisplay: PinchDisplay?
    private final class NativeScroll { var latest = ScrollGeometrySample() }
    @State private var nativeScroll = NativeScroll()
    @State private var viewportWidth = 0.0
    @State private var lastCenteredRequest: UUID?

    private struct Marquee {
        let anchor: CGPoint
        let initialSelection: Set<UUID>?
        let initialHighlights: Set<UUID>
        var endpoint: CGPoint

        func bounds(offset: CGPoint) -> CGRect {
            let x = endpoint.x + offset.x
            let y = endpoint.y + offset.y
            return CGRect(x: min(anchor.x, x), y: min(anchor.y, y),
                          width: max(1, abs(anchor.x - x)), height: max(1, abs(anchor.y - y)))
        }
    }

    private struct Movement: Equatable {
        struct Preview: Equatable {
            let destination: TimelineDrop.Destination
            let plan: TimelinePlacement
            let start: Int64
            let duration: Int64
        }

        let id: UUID
        let groupIDs: Set<UUID>
        let kind: TimelineTrack.Kind
        let trackID: UUID
        let videoTint: Style.VideoTint
        let edge: TimelineClipEdge?
        let startOffset: Double
        let playhead: Int64
        let boundary: TimelineBoundaryEdit?
        var boundaryPlan: TimelineGroupPlacement?
        var preview: Preview?
        var groupLimits: TimelineGroupLimits?
        var groupRevision: Int?
        var groupDestination: TimelineDrop.Destination?
        var transfer: TimelineGroupTransfer?
        var group: TimelineGroupPlacement?

        var guide: Int64? { boundaryPlan?.anchor.guide ?? group?.anchor.guide ?? preview?.plan.guide }

        var dimmedIDs: Set<UUID> {
            if group != nil { return groupIDs }
            return preview == nil ? [] : [id]
        }
    }

    private struct Focus: Equatable {
        var time: Int64
        var zoom: Double
        var isDragging: Bool
        var clip: Editor.ClipFocus?
        var pinching: Bool
    }

    private var displayZoom: Double { position.pinchZoom ?? editor.zoom }
    private var layout: TimelineLayout { TimelineLayout(zoom: displayZoom, offset: .zero) }
    private var viewportLayout: TimelineLayout { TimelineLayout(zoom: displayZoom, offset: position.point) }
    private var commandHeld: Bool { (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command) }
    private var dragKind: TimelineTrack.Kind? { movement?.kind ?? drag?.media.kind.trackKind }
    private var dragVideoTint: Style.VideoTint { movement?.videoTint ?? Style.VideoTint(drag?.media) }
    private var snapping: TimelineSnapping? { snappingEnabled ? layout.snapping(at: editor.timelineTime) : nil }
    private var timelineEnd: Int64 { editor.draft.frameGrid.atOrAfter(editor.draft.duration) }
    private var trailingSpace: Double {
        if let request = editor.clipFocus, request.fitEntireClip, editor.selection == .clip(request.clipID) {
            return max(TimelineLayout.trailingSpace, viewportWidth / 2)
        }
        return TimelineLayout.trailingSpace
    }
    private var contentEndX: Double { layout.x(for: timelineEnd) + trailingSpace }
    private var minimumZoom: Double { TimelineLayout.minimumZoom(for: timelineEnd, viewportWidth: viewportWidth) }
    private var zoomSlider: Binding<Double> {
        let ratio = TimelineLayout.maximumZoom / minimumZoom
        return Binding(get: { log(editor.zoom / minimumZoom) / log(ratio) }, set: { value in
            editor.zoom = value >= 1 ? TimelineLayout.maximumZoom : minimumZoom * pow(ratio, value)
        })
    }
    private var focus: Focus {
        Focus(time: editor.timelineTime, zoom: editor.zoom, isDragging: isLibraryDragging || movement != nil || marquee != nil,
              clip: editor.clipFocus, pinching: pinchDisplay != nil)
    }

    var body: some View {
        let rows = TimelineRows(draft: editor.draft)
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(Style.line).frame(height: 1)
            GeometryReader { geometry in
                let viewport = CGSize(width: max(1, geometry.size.width - TimelineLayout.headWidth),
                                      height: max(1, geometry.size.height - TimelineLayout.rulerHeight))
                let previewWidth = movement.flatMap { movement -> Double? in
                    guard case .extendTail = movement.boundary?.gesture, let offset = movement.boundaryPlan?.offset,
                          offset > 0 else { return nil }
                    return layout.x(for: timelineEnd + offset)
                }
                let contentWidth = max(viewport.width, contentEndX, previewWidth ?? 0)
                // Keep the native scroll document still while the lanes zoom around the pointer.
                let scrollWidth = pinchDisplay.flatMap { $0.settling ? nil : $0.scrollWidth } ?? contentWidth
                let anchoredX: Double? = pinchDisplay == nil ? nil : position.x
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        railHeader
                        ruler(viewport: viewport.width)
                    }
                    HStack(spacing: 0) {
                        rail(height: viewport.height, rows: rows)
                        ScrollView([.horizontal, .vertical]) {
                            lanes(width: contentWidth, viewport: viewport, rows: rows)
                                #if ZOOM_QA
                                .overlay(alignment: .topLeading) {
                                    if PinchReplay.enabled {
                                        ReplayMarker().frame(width: 1, height: 1)
                                            .offset(x: PinchReplay.shared.markerSecond * layout.pointsPerSecond)
                                            .allowsHitTesting(false)
                                    }
                                }
                                #endif
                                .background { TimelineScrollCapture(position: position).frame(width: 1, height: 1) }
                                .frame(width: scrollWidth, alignment: .leading)
                                .visualEffect { effect, proxy in
                                    let correction = anchoredX.map { -proxy.frame(in: .scrollView).minX - $0 } ?? 0
                                    return effect.offset(x: correction)
                                }
                        }
                        .coordinateSpace(.named(TimelineLayout.laneViewport))
                        .overlay {
                            if let marquee {
                                SwiftUI.Canvas { context, size in
                                    let rect = marquee.bounds(offset: position.point).offsetBy(dx: -position.x, dy: -position.y)
                                    let path = Path(rect)
                                    context.clip(to: Path(CGRect(origin: .zero, size: size)))
                                    context.fill(path, with: .color(Style.gold.opacity(0.13)))
                                    context.stroke(path, with: .color(Style.gold), lineWidth: 1)
                                }
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            }
                        }
                        .scrollPosition($scroll)
                        .onScrollGeometryChange(for: ScrollGeometrySample.self) { geometry in
                            ScrollGeometrySample(origin: CGPoint(x: max(0, geometry.contentOffset.x),
                                                                 y: max(0, geometry.contentOffset.y)),
                                                 width: geometry.contentSize.width)
                        } action: { _, sample in
                            nativeScroll.latest = sample
                            if pinchDisplay == nil {
                                position.move(to: sample.origin)
                            } else {
                                position.moveY(to: sample.origin.y)
                                settlePinch(using: sample, viewport: viewport.width)
                            }
                        }
                        .onChange(of: pinchDisplay?.settling) { _, settling in
                            if settling == true { settlePinch(using: nativeScroll.latest, viewport: viewport.width) }
                        }
                        .onChange(of: focus) { previous, current in
                            guard isInteractive, !current.pinching else { return }
                            if let request = current.clip, lastCenteredRequest != request.requestID,
                               !request.fitEntireClip || editor.selection == .clip(request.clipID) {
                                revealClip(request, viewport: viewport, rows: rows)
                                return
                            }
                            guard !isPanning, !previous.isDragging, !current.isDragging else { return }
                            followFocus(current, from: previous, viewport: viewport)
                        }
                    }
                }
                .overlay {
                    SwiftUI.Canvas { context, size in
                        guard let guide = movement?.guide ?? drag?.plan.guide else { return }
                        let x = layout.x(for: guide) - position.x
                        guard x >= 0, x <= viewport.width else { return }
                        let line = Path { path in
                            let lineX = TimelineLayout.headWidth + x
                            path.move(to: CGPoint(x: lineX, y: 0))
                            path.addLine(to: CGPoint(x: lineX, y: size.height))
                        }
                        let accent = Style.timelineColors(for: dragKind ?? .video, videoTint: dragVideoTint).accent
                        context.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .overlay(alignment: .topLeading) {
                    TimelinePlayhead(position: position, contentX: layout.x(for: editor.timelineTime),
                                     visible: editor.draft.duration > 0, viewport: viewport.width, height: geometry.size.height)
                }
                .overlay(alignment: .trailing) {
                    if isInteractive, editor.aiFramePick != nil {
                        TimelineAIFramePicker(layout: viewportLayout, grid: editor.draft.frameGrid, duration: editor.draft.duration)
                        .frame(width: viewport.width)
                    }
                }
                .background {
                    if isInteractive {
                        TimelineTrackpadInput { point in
                            guard !isLibraryDragging, movement == nil, marquee == nil else { return nil }
                            let origin = navigationOrigin
                            pinchDisplay = PinchDisplay(scrollWidth: nativeScroll.latest.width > 0 ? nativeScroll.latest.width : contentWidth)
                            return TimelinePinch(zoom: displayZoom, origin: origin.x,
                                                 range: minimumZoom...TimelineLayout.maximumZoom,
                                                 anchor: point.x - TimelineLayout.headWidth, viewport: viewport.width,
                                                 durationWidth: TimelineLayout(zoom: 1, offset: .zero).x(for: timelineEnd),
                                                 tail: trailingSpace)
                        } applyPinch: { pinch in
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                position.moveX(to: pinch.origin)
                                position.pinchZoom = pinch.zoom
                            }
                        } endPinch: {
                            if let zoom = position.pinchZoom { editor.zoom = zoom }
                            position.pinchZoom = nil
                            pinchDisplay?.settling = true
                        } beginPan: {
                            guard !isLibraryDragging, movement == nil, marquee == nil else { return nil }
                            isPanning = true
                            return .init(origin: navigationOrigin,
                                         maximum: CGPoint(x: max(0, contentEndX - viewport.width),
                                                          y: max(0, rows.contentHeight - viewport.height)))
                        } applyPan: { point in
                            pan(to: point, viewport: viewport, contentHeight: rows.contentHeight)
                        } endPan: {
                            // A click can follow the final wheel packet before SwiftUI delivers scroll geometry.
                            let origin = navigationOrigin
                            position.move(to: CGPoint(x: max(0, origin.x), y: max(0, origin.y)))
                            isPanning = false
                        } panHeader: { delta in
                            guard !isLibraryDragging, movement == nil else { return }
                            let start = navigationOrigin
                            pan(to: CGPoint(x: start.x - delta.dx, y: start.y - delta.dy),
                                viewport: viewport, contentHeight: rows.contentHeight)
                        } trimCursor: { point in
                            editor.aiFramePick == nil ? trimCursor(at: point, rows: rows) : nil
                        } pickFrame: { x in
                            guard editor.aiFramePick != nil else { return false }
                            let current = TimelineLayout(zoom: displayZoom, offset: navigationOrigin)
                            editor.pickAIFrame(at: current.time(at: x))
                            return true
                        } clipMenu: { point in
                            guard editor.aiFramePick == nil else { return nil }
                            let x = point.x - TimelineLayout.headWidth + position.x
                            let y = point.y - TimelineLayout.rulerHeight + position.y
                            guard point.x >= TimelineLayout.headWidth, point.y >= TimelineLayout.rulerHeight,
                                  let row = rows.row(at: y),
                                  let clip = layout.clip(at: x, on: row.track) else { return nil }
                            let selected = editor.selectedClipIDs.contains(clip.id)
                            let menu = NSMenu()
                            menu.addItem(TimelineMenuAction(selected ? "从多选中移除" : "加入多选") {
                                editor.selectClip(clip, extending: true)
                            })
                            let targets = editor.contextClipIDs(for: clip.id)
                            if editor.canCreateCompound(targets) {
                                menu.addItem(TimelineMenuAction("生成复合片段") { editor.createCompound(targets) })
                            }
                            menu.addItem(TimelineMenuAction(selected ? "删除所选片段" : "删除片段") {
                                editor.deleteTimelineClip(clip.id)
                            })
                            return menu
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .background(Style.white)
        .onChange(of: isInteractive) { _, active in
            if !active { editor.aiFramePick = nil }
        }
        .onGeometryChange(for: Double.self) { geometry in
            max(0, geometry.size.width - TimelineLayout.headWidth)
        } action: { width in
            viewportWidth = width
            #if ZOOM_QA
            ZoomProbe.shared.clipCount = { editor.draft.tracks.filter { $0.kind == .text }.reduce(0) { $0 + $1.placements.count } }
            ZoomProbe.shared.play = { if !editor.isPlaying { editor.togglePlayback() } }
            ZoomProbe.shared.playing = { editor.isPlaying }
            ZoomProbe.shared.playhead = { editor.timelineTime }
            ZoomProbe.shared.readZoom = { displayZoom }
            ZoomProbe.shared.minZoom = { minimumZoom }
            ZoomProbe.shared.isPinching = { pinchDisplay != nil }
            ZoomProbe.shared.physicalX = { nativeScroll.latest.origin.x }
            ZoomProbe.shared.actualOffset = { position.x }
            ZoomProbe.shared.verticalOffset = { position.y }
            ZoomProbe.shared.clipAtPoint = { point in
                let origin = navigationOrigin
                guard let row = TimelineRows(draft: editor.draft).row(at: point.y - TimelineLayout.rulerHeight + origin.y),
                      !row.isText else { return nil }
                let time = layout.time(at: point.x - TimelineLayout.headWidth + origin.x)
                return row.track.placements.first(where: { $0.position <= time && time < $0.end })?.id
            }
            ZoomProbe.shared.selectedClip = { editor.selectedClip?.id }
            ZoomProbe.shared.checkRuler = { measuredOrigin, tapX in
                let raw = Int64(((measuredOrigin + tapX) / layout.pointsPerSecond * Double(EditTime.scale)).rounded())
                let expected = editor.draft.frameGrid.cursor(at: raw, duration: editor.draft.duration)
                seekFromRuler(at: tapX, viewport: width)
                return abs(editor.timelineTime - expected)
            }
            ZoomProbe.shared.writeSlider = { zoomSlider.wrappedValue = $0 }
            #endif
        }
        .onChange(of: minimumZoom) { _, minimum in
            if editor.zoom < minimum { editor.zoom = minimum }
        }
        .onChange(of: draggingClip) { _, active in
            if !active { movement = nil }
        }
        .onChange(of: draggingStrip) { _, active in
            if !active { movement = nil; marquee = nil }
        }
        .onChange(of: draggingMarquee) { _, active in
            if !active { marquee = nil; movement = nil }
        }
        .onChange(of: isScrubbing) { _, active in
            if !active { scrubSnap = nil }
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Style.gold, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .mediaFileDrop(isTargeted: $isDropTarget) { urls, point in
            if let drop = viewportLayout.drop(at: point, draft: editor.draft),
               let audio = viewportLayout.drop(at: point, draft: editor.draft, kind: .audio) {
                editor.importURLs(urls, at: drop, audioDrop: audio, snapping: snapping)
            }
        }
    }

    private func settlePinch(using sample: ScrollGeometrySample, viewport: Double) {
        guard pinchDisplay?.settling == true else { return }
        let contentWidth = max(viewport, contentEndX)
        guard abs(sample.width - contentWidth) < 1 else { return }
        let target = min(position.x, max(0, contentWidth - viewport))
        if abs(sample.origin.x - target) < 1 {
            position.move(to: sample.origin)
            pinchDisplay = nil
        } else {
            scroll.scrollTo(point: CGPoint(x: target, y: position.y))
        }
    }

    private var navigationOrigin: CGPoint {
        if pinchDisplay != nil { return position.point }
        return position.scrollView?.contentView.bounds.origin ?? scroll.point ?? position.point
    }

    private func pan(to point: CGPoint, viewport: CGSize, contentHeight: Double) {
        let target = CGPoint(x: min(max(0, contentEndX - viewport.width), max(0, point.x)),
                             y: min(max(0, contentHeight - viewport.height), max(0, point.y)))
        if pinchDisplay?.settling == true {
            position.move(to: target)
            settlePinch(using: nativeScroll.latest, viewport: viewport.width)
        } else if let native = position.scrollView {
            let clip = native.contentView
            let bounds = CGRect(origin: target, size: clip.bounds.size)
            let constrained = clip.constrainBoundsRect(bounds).origin
            if clip.bounds.origin != constrained {
                clip.scroll(to: constrained)
                native.reflectScrolledClipView(clip)
            }
        } else {
            scroll.scrollTo(point: target)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Label("时间线", systemImage: "timeline.selection")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Style.ink)
            Rectangle().fill(Style.line).frame(width: 1, height: 19)
            HStack(spacing: 3) {
                Button(action: editor.split) { Label("切分", systemImage: "scissors") }
                    .buttonStyle(QuietButtonStyle())
                    .help("播放头在选区内时只切分所选片段，否则切分经过的所有片段  \(shortcuts[.split].label)")
                    .disabled(!editor.canSplit)
                Button(action: editor.deleteSelection) { Label("删除", systemImage: "trash") }
                    .buttonStyle(QuietButtonStyle())
                    .help("\(editor.selectedPrimaryGap == nil ? "删除所选片段" : "合拢主轨空白")  \(shortcuts[.delete].label)")
                    .disabled(!editor.canDeleteSelection)
            }
            if editor.isCreatingCompound {
                ProgressView().controlSize(.small)
                Text("正在生成复合片段…").font(.caption)
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                toolbarToggle("自动向左对齐", enabled: editor.autoCloseGapsEnabled,
                              help: editor.autoCloseGapsEnabled ? "关闭自动向左对齐" : "自动向左对齐，合拢主轨空白") {
                    editor.toggleAutoCloseGaps()
                } icon: {
                    Image(systemName: "arrow.left.to.line")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Style.ink)
                }
                toolbarToggle("关联选择", enabled: editor.linkedSelectionEnabled,
                              help: editor.linkedSelectionEnabled ? "关闭音视频关联选择" : "一起选中同源且对齐的音视频片段") {
                    editor.linkedSelectionEnabled.toggle()
                } icon: {
                    Image(systemName: "link")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Style.ink)
                }
                toolbarToggle("吸附", enabled: snappingEnabled,
                              help: snappingEnabled ? "关闭播放头、片段和关键帧吸附" : "开启播放头、片段和关键帧吸附") {
                    snappingEnabled.toggle()
                } icon: {
                    Path { path in
                        path.move(to: CGPoint(x: 3, y: 6))
                        path.addLine(to: CGPoint(x: 3, y: 8.5))
                        path.addQuadCurve(to: CGPoint(x: 8, y: 13.5), control: CGPoint(x: 3, y: 13.5))
                        path.addQuadCurve(to: CGPoint(x: 13, y: 8.5), control: CGPoint(x: 13, y: 13.5))
                        path.addLine(to: CGPoint(x: 13, y: 6))
                        for x in [3.0, 13.0] {
                            path.move(to: CGPoint(x: x, y: 2.5))
                            path.addLine(to: CGPoint(x: x, y: 3))
                        }
                    }
                    .stroke(Style.ink, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 16, height: 16)
                }
            }
            MicrophoneRecordingButton(editor: editor)
            HStack(spacing: 5) {
                Button {
                    EditorSlider.animateJump { editor.zoom = max(minimumZoom, editor.zoom / 1.4) }
                } label: { Image(systemName: "minus.magnifyingglass") }
                    .buttonStyle(QuietButtonStyle())
                    .help("缩小时间线")
                    .accessibilityLabel("缩小时间线")
                    .disabled(editor.zoom <= minimumZoom)
                TimelineZoomSlider(editor: editor, position: position, minimum: minimumZoom, slider: zoomSlider)
                    .focusEffectDisabled()
                    .frame(width: 86)
                Button {
                    EditorSlider.animateJump { editor.zoom = min(TimelineLayout.maximumZoom, editor.zoom * 1.4) }
                } label: { Image(systemName: "plus.magnifyingglass") }
                    .buttonStyle(QuietButtonStyle())
                    .help("放大时间线")
                    .accessibilityLabel("放大时间线")
                    .disabled(editor.zoom >= TimelineLayout.maximumZoom)
            }
            Rectangle().fill(Style.line).frame(width: 1, height: 19)
            exportControls
            if editor.videoChat.presentation == .closed {
                toolbarToggle("视频对话", enabled: false, help: "打开视频对话") {
                    editor.videoChat.setOpen(true, reduceMotion: reduceMotion)
                } icon: { Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(Style.ink) }
                .transition(.identity)
            } else if editor.videoChat.presentation == .closing {
                Color.clear.frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .transition(.identity)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: TimelineLayout.toolbarHeight)
        .background(Style.white)
    }

    private func toolbarToggle<Icon: View>(_ title: String, enabled: Bool, help: String,
                                          action: @escaping () -> Void, @ViewBuilder icon: () -> Icon) -> some View {
        Button(action: action) {
            icon()
                .frame(width: 30, height: 30)
                .background(enabled ? Style.warm : Style.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(enabled ? Style.gold : Style.line, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(enabled ? "开启" : "关闭")
        .accessibilityAddTraits(enabled ? .isSelected : [])
        .help(help)
    }

    private var exportControls: some View {
        HStack(spacing: 7) {
            if editor.isExporting {
                Button(action: editor.presentExport) {
                    HStack(spacing: 6) {
                        if editor.isExportingProject || editor.exportPercent == nil {
                            ProgressView().controlSize(.small)
                            Text(editor.isExportingProject ? "写入工程" : "准备导出").font(.caption)
                        } else if let percent = editor.exportPercent {
                            ProgressView(value: Double(percent), total: 100)
                                .tint(Style.gold)
                                .frame(width: 67)
                            Text("\(percent)%")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看导出进度")
                .help("查看导出进度")
                Button("取消", action: editor.cancelExport)
                    .buttonStyle(QuietButtonStyle())
                    .help("取消导出")
            } else {
                if editor.lastExport != nil {
                    Button(action: editor.showExport) {
                        Image(systemName: "checkmark.circle")
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("导出完成，在 Finder 中查看")
                    .accessibilityLabel("在 Finder 中查看导出文件")
                }
                Button(action: editor.presentExport) {
                    Label("导出", systemImage: "arrow.up.right")
                }
                .buttonStyle(WarmButtonStyle(prominent: true))
                .disabled(editor.draft.duration == 0)
                .help("导出视频或剪辑工程  \(shortcuts[.exportVideo].label)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var railHeader: some View {
        Text("轨道")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Style.muted)
            .frame(width: TimelineLayout.headWidth, height: TimelineLayout.rulerHeight)
            .background(Style.surface)
            .overlay(alignment: .bottom) { Rectangle().fill(Style.line).frame(height: 1) }
            .overlay(alignment: .trailing) { Rectangle().fill(Style.line).frame(width: 1) }
    }

    private func rail(height: Double, rows: TimelineRows) -> some View {
        let videoRows = rows.visual.filter { !$0.isText }
        let primaryIndex = videoRows.firstIndex { $0.track.isPrimary } ?? 0
        return GeometryReader { _ in
            VStack(spacing: 0) {
                ForEach(Array(rows.visual.enumerated()), id: \.element.id) { index, row in
                    Style.white.frame(height: TimelineLayout.insertionHeight(before: index))
                    Group {
                        if row.isText {
                            Label("文本", systemImage: Media.Kind.text.icon)
                                .font(.system(size: 10, weight: .semibold))
                                .accessibilityLabel("文本轨道")
                        } else {
                            let videoIndex = videoRows.firstIndex { $0.id == row.id } ?? primaryIndex
                            VStack(spacing: 4) {
                                Image(systemName: row.track.isPrimary ? "film" : "square.on.square")
                                    .font(.system(size: 12, weight: .medium))
                                    .accessibilityHidden(true)
                                Text(row.track.isPrimary ? "主轨" : (videoIndex < primaryIndex ? "上层 \(primaryIndex - videoIndex)" : "下层 \(videoIndex - primaryIndex)"))
                                    .font(.system(size: 10, weight: row.track.isPrimary ? .semibold : .medium))
                            }
                        }
                    }
                    .foregroundStyle(Style.secondary)
                    .frame(width: TimelineLayout.headWidth, height: row.height)
                    .background(Style.surface)
                    .overlay(alignment: .bottom) { Rectangle().fill(Style.line).frame(height: 1) }
                    .contentShape(Rectangle())
                    .contextMenu {
                        deleteTrackButton(row.id)
                            .disabled(row.track.isPrimary && row.track.placements.isEmpty && videoRows.count == 1)
                    }
                }
                if !rows.audio.isEmpty {
                    Style.white.frame(height: TimelineLayout.audioDividerHeight)
                    ForEach(Array(rows.audio.enumerated()), id: \.element.id) { index, row in
                        Label("A\(index + 1)", systemImage: "waveform")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Style.audioInk)
                            .frame(width: TimelineLayout.headWidth, height: row.height)
                            .background(Style.audioLane)
                            .accessibilityLabel("音频轨 \(index + 1)")
                            .contentShape(Rectangle())
                            .contextMenu { deleteTrackButton(row.id) }
                        Style.white.frame(height: TimelineLayout.audioSpacing)
                    }
                }
            }
            .offset(y: -position.y)
        }
        .frame(width: TimelineLayout.headWidth, height: height)
        .background(Style.white)
        .clipped()
        .overlay(alignment: .trailing) { Rectangle().fill(Style.line).frame(width: 1) }
    }

    private func deleteTrackButton(_ id: UUID) -> some View {
        Button(role: .destructive) { editor.deleteTrack(id) } label: {
            Label("删除轨道", systemImage: "trash")
        }
    }

    private func lanes(width: Double, viewport: CGSize, rows: TimelineRows) -> some View {
        let vertical = position.verticalDrawingRange(height: viewport.height)
        let selectedIDs = marquee.map { state in
            let hits = layout.clipsIntersecting(state.bounds(offset: position.point), rows: rows)
            return state.initialHighlights.symmetricDifference(editor.expandingLinkedSelection(hits))
        } ?? editor.selectedClipIDs
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.visual.enumerated()), id: \.element.id) { index, row in
                insertionBand(before: row.id, width: width, height: TimelineLayout.insertionHeight(before: index), viewport: viewport)
                if voiceOverEnabled || movement?.trackID == row.id || vertical.overlaps(row.top...row.bottom) {
                    trackRow(row, width: width, viewport: viewport, rows: rows, selectedIDs: selectedIDs, vertical: vertical)
                } else {
                    Color.clear.frame(height: row.height)
                }
            }
            insertionBand(before: nil, width: width, height: rows.audio.isEmpty
                          ? max(TimelineLayout.insertHeight, viewport.height - rows.visualEnd)
                          : TimelineLayout.audioDividerHeight,
                          viewport: viewport,
                          firstAudioTarget: .newTrack(before: rows.audio.first?.id))
            ForEach(Array(rows.audio.enumerated()), id: \.element.id) { index, row in
                if voiceOverEnabled || movement?.trackID == row.id || vertical.overlaps(row.top...row.bottom) {
                    trackRow(row, width: width, viewport: viewport, rows: rows, selectedIDs: selectedIDs, vertical: vertical)
                } else {
                    Color.clear.frame(height: row.height)
                }
                let next = index + 1 < rows.audio.count ? rows.audio[index + 1].id : nil
                insertionBand(before: next, width: width, height: TimelineLayout.audioSpacing, viewport: viewport, isAudio: true)
            }
            if !rows.audio.isEmpty, rows.contentHeight < viewport.height {
                Style.white
                    .frame(height: viewport.height - rows.contentHeight)
                    .contentShape(Rectangle())
                    .gesture(blankLaneGesture(viewport: viewport))
            }
        }
        .frame(width: width)
    }

    private func insertionBand(before: UUID?, width: Double, height: Double, viewport: CGSize, isAudio: Bool = false,
                               firstAudioTarget: TimelineDrop.Destination? = nil) -> some View {
        let target: TimelineDrop.Destination = .newTrack(before: before)
        let highlightHeight = min(height, TimelineLayout.insertHeight)
        let kind = dragKind ?? (isAudio ? .audio : .video)
        let colors = Style.timelineColors(for: kind, videoTint: dragVideoTint)
        let audio = kind == .audio
        let expected = audio == isAudio ? target : (audio ? firstAudioTarget : nil)
        let title: String
        switch kind {
        case .video: title = "新建视频轨道"
        case .text: title = "新建文本轨道"
        case .audio: title = "新建音频轨道"
        }
        let animatedPosition: Int64?
        if let movement, let transfer = movement.transfer, let group = movement.group,
           let lane = transfer.lanes.first(where: { $0.destination == expected }),
           let first = lane.clips.first {
            animatedPosition = first.position + group.offset
        } else if let movement, let preview = movement.preview {
            animatedPosition = preview.destination == expected ? preview.start : nil
        } else if let drag {
            animatedPosition = drag.destination == expected ? drag.plan.position : nil
        } else {
            animatedPosition = nil
        }
        return Style.white
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .gesture(blankLaneGesture(viewport: viewport))
            .overlay(alignment: .topLeading) {
                if let animatedPosition, editor.draft.duration > 0 || audio {
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(colors.fill.opacity(0.65)).frame(height: highlightHeight)
                        Capsule().fill(colors.accent)
                            .frame(height: 2)
                            .offset(y: highlightHeight / 2 - 1)
                        Label(title, systemImage: "plus")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Style.ink)
                            .padding(.horizontal, 5)
                            .frame(height: TimelineLayout.insertHeight)
                            .background(colors.fill, in: RoundedRectangle(cornerRadius: 4))
                            .offset(x: layout.x(for: animatedPosition), y: (highlightHeight - TimelineLayout.insertHeight) / 2)
                    }
                    .allowsHitTesting(false)
                }
            }
            .zIndex(1)
    }

    private func trackRow(_ row: TimelineRows.Row, width: Double, viewport: CGSize, rows: TimelineRows,
                          selectedIDs: Set<UUID>, vertical: ClosedRange<Double>) -> some View {
        let track = row.track
        let layout = self.layout
        let range = position.drawingRange(viewport: viewport.width, content: width)
        let left = range.lowerBound, right = range.upperBound
        let timeRange = layout.timeRange(from: left - 6, through: right + 6)
        // A row can intersect the viewport only by its padding. Keep the lane background,
        // but lay out its clips only once their artwork (or raised keyframes) is in view.
        let top = row.clipRange.lowerBound
        let reachesClips = vertical.overlaps(top...row.clipRange.upperBound)
        let mightShowKeys = !selectedIDs.isEmpty && vertical.overlaps((top - 5)...top)
        let drawsClips = voiceOverEnabled || movement?.trackID == row.id || reachesClips || mightShowKeys
        let visible = drawsClips ? track.placements(intersecting: timeRange) : []
        let dimmed = movement?.dimmedIDs ?? []
        let offset = movement?.boundaryPlan?.offset ?? 0
        let shifts = movement?.boundary?.cumulativeShifts(for: offset) ?? []
        let trims = offset == 0 ? [] : (movement?.boundary?.trimsByTrack[track.id] ?? [])
        let extensionEdge: TimelineClipEdge = offset < 0 ? .leading : .trailing
        let joinedClips = Set(trims.filter {
            $0.edge == extensionEdge && movement?.boundary?.trimOffset(for: $0.clip.id, offset: offset, shifts: shifts) != 0
        }.map { $0.clip.id })
        let canBatch = !voiceOverEnabled && !row.isText && track.placements.count > 1
        // Ordinary clips stay on one lane canvas. Keep individual views for editing,
        // accessibility, and media with a specialized header or still-image layout.
        let detailed = canBatch ? visible.filter { placement in
            if joinedClips.contains(placement.id) { return true }
            if selectedIDs.contains(placement.id),
               selectedIDs.count == 1 || !keyframeTimes(in: placement).isEmpty { return true }
            guard !track.isAudio, let media = editor.media(for: placement.clip.mediaID) else { return false }
            return media.kind != .video || Style.VideoTint(media) != .standard
        }[...] : visible
        return ZStack(alignment: .topLeading) {
            (track.isAudio ? Style.audioLane : Style.surface)
                .contentShape(Rectangle())
                .gesture(blankLaneGesture(viewport: viewport, row: row, rows: rows))
            if track.isPrimary && editor.draft.duration == 0 {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(drag == nil ? Style.lineStrong : Style.gold,
                                  style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .background(drag == nil ? Style.surface : Style.softGold, in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        Label("把素材拖到这里开始剪辑", systemImage: "arrow.down.to.line")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Style.muted)
                    }
                    .frame(width: max(1, viewport.width - 20), height: 45)
                    .offset(x: 10, y: 8)
                    .allowsHitTesting(false)
            } else if row.isText && !voiceOverEnabled {
                TimelineCaptionStrip(clips: visible, layout: layout, origin: left, selected: selectedIDs,
                                     movingIDs: dimmed, joinedClips: joinedClips, joinedEdge: extensionEdge,
                                     keyframes: keyframeTimes, select: { editor.selectClip($0) })
                    .frame(width: max(1, right - left), height: row.clipHeight)
                    .contentShape(Rectangle())
                    .gesture(stripGesture(on: row.track, viewport: viewport, rows: rows))
                    .offset(x: left, y: row.clipInset)
            } else {
                if canBatch {
                    TimelineMediaStrip(editor: editor, clips: visible, detailedIDs: Set(detailed.lazy.map(\.id)),
                                       selected: selectedIDs, moving: dimmed,
                                       isAudio: track.isAudio, layout: layout, origin: left, viewport: right - left,
                                       deferLoading: pinchDisplay != nil || editor.isPlaying || movement != nil)
                        .frame(width: max(1, right - left), height: row.clipHeight)
                        .contentShape(Rectangle())
                        .gesture(stripGesture(on: row.track, viewport: viewport, rows: rows))
                        .offset(x: left, y: row.clipInset)
                }
                TimelineClipLayout(size: CGSize(width: width, height: row.height)) {
                    ForEach(detailed) { placement in
                        if let media = editor.media(for: placement.clip.mediaID) {
                            let moving = dimmed.contains(placement.id)
                            let x = layout.x(for: placement.position)
                            let clipWidth = layout.clipWidth(placement)
                            let visibleLeft = max(0, left - x)
                            let visibleRight = min(clipWidth, right - x)
                            let selected = selectedIDs.contains(placement.id)
                            let keyframes = selected ? keyframeTimes(in: placement) : []
                            let aiStatus = track.kind == .video && media.aiSegmentNumber != nil
                                ? editor.draft.aiVideoStatus(for: placement, media: media,
                                                             isGenerating: editor.generatingAIVideos.contains(placement.id),
                                                             hasFailed: editor.aiVideoFailures[placement.id] != nil)
                                : nil
                            TimelineClip(placement: placement, media: media, isAudio: track.isAudio,
                                         images: editor.thumbnails[media.id] ?? [], samples: editor.waveforms[media.id],
                                         width: clipWidth, height: row.clipHeight,
                                         visibleOrigin: visibleLeft, viewport: max(0, visibleRight - visibleLeft),
                                         isPlaying: editor.isPlaying || moving || pinchDisplay != nil, frameCache: editor.timelineFrames,
                                         selected: selected,
                                         keyframeOffsets: keyframes.map { layout.x(for: $0 - placement.position) },
                                         select: { editor.selectClip(placement) },
                                         joinsPreviewAt: joinedClips.contains(placement.id) ? extensionEdge : nil,
                                         aiStatus: aiStatus)
                                .task(id: track.isAudio && !editor.isPlaying ? media.id : nil) {
                                    if track.isAudio && !editor.isPlaying { editor.loadWaveform(media) }
                                }
                                .gesture(clipGesture(placement, on: track, viewport: viewport, keyframes: keyframes, rows: rows))
                                .accessibilityActions {
                                    Button(selected ? "从多选中移除" : "加入多选") {
                                        editor.selectClip(placement, extending: true)
                                    }
                                    if voiceOverEnabled {
                                        let targets = editor.contextClipIDs(for: placement.id)
                                        if editor.canCreateCompound(targets) {
                                            Button("生成复合片段") { editor.createCompound(targets) }
                                        }
                                    }
                                    Button(selected ? "删除所选片段" : "删除片段", role: .destructive) {
                                        editor.deleteTimelineClip(placement.id)
                                    }
                                }
                                .layoutValue(key: TimelineClipBounds.self, value: CGRect(x: x, y: row.clipInset, width: clipWidth, height: row.clipHeight))
                                .opacity(moving ? Style.timelineDragOpacity : 1)
                        }
                    }
                }
            }
        }
        .frame(width: width, height: row.height, alignment: .topLeading)
        .overlay(alignment: .topLeading) {
            if track.isPrimary, let gap = editor.selectedPrimaryGap,
               layout.x(for: gap.lowerBound) < right, layout.x(for: gap.upperBound) > left {
                let start = max(left, layout.x(for: gap.lowerBound))
                let gapWidth = min(right, layout.x(for: gap.upperBound)) - start
                RoundedRectangle(cornerRadius: 4)
                    .fill(Style.softGold)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Style.gold, style: StrokeStyle(lineWidth: 1.3, dash: [4, 3]))
                    }
                    .overlay {
                        if gapWidth >= 32 {
                            Text("空白")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Style.gold)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: gapWidth, height: row.clipHeight)
                    .offset(x: start, y: row.clipInset)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("选中的主轨空白")
                    .accessibilityValue(Style.duration(gap.upperBound - gap.lowerBound))
            }
            if let edit = movement?.boundary, !trims.isEmpty {
                ZStack(alignment: .topLeading) {
                    boundaryPreview(trims, edit: edit, offset: offset, shifts: shifts, row: row, range: range)
                }
                    .frame(width: width, height: row.height, alignment: .topLeading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else if let movement, let group = movement.group {
                let startOffset = movement.edge == .trailing ? 0 : group.offset
                let endOffset = movement.edge == .leading ? 0 : group.offset
                let first = timeRange.lowerBound - endOffset
                let last = timeRange.upperBound - startOffset
                let candidates = movement.transfer.map { transfer -> ArraySlice<PlacedClip> in
                    transfer.lanes.first { $0.destination == .track(track.id) }?.clips[...] ?? []
                } ?? track.placements(intersecting: min(first, last)...max(first, last))
                SwiftUI.Canvas { context, size in
                    for clip in candidates where movement.groupIDs.contains(clip.id) && clip.end >= first && clip.position <= last {
                        let start = clip.position + startOffset
                        let duration = clip.end + endOffset - start
                        let rect = CGRect(x: layout.x(for: start) - left, y: 0,
                                          width: max(3, layout.x(for: duration) - 2), height: size.height)
                        let colors = Style.timelineColors(for: track.kind, videoTint: videoTint(of: clip))
                        context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(colors.fill.opacity(0.65)))
                        context.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 4.25),
                                       with: .color(colors.accent), lineWidth: 1.5)
                    }
                }
                .frame(width: max(1, right - left), height: row.clipHeight)
                .offset(x: left, y: row.clipInset)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else if let movement, let preview = movement.preview, preview.destination == .track(track.id) {
                dragOutline(at: preview.start, duration: preview.duration, row: row, videoTint: movement.videoTint)
            } else if let drag, drag.destination == .track(track.id), editor.draft.duration > 0 {
                dragOutline(at: drag.plan.position, duration: drag.media.duration, row: row,
                            videoTint: Style.VideoTint(drag.media))
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Style.line).frame(height: 1) }
    }

    private struct ExtensionRegion: Identifiable {
        let trim: TimelineBoundaryEdit.Trim
        let cut: Double
        let activeEdge: Double
        let accent: Color

        var id: UUID { trim.clip.id }
        var start: Double { min(cut, activeEdge) }
        var end: Double { max(cut, activeEdge) }

        func blendEdge(width: Double) -> Double {
            trim.edge == .leading ? cut - width : cut + width
        }
    }

    @ViewBuilder
    private func boundaryPreview(_ trims: [TimelineBoundaryEdit.Trim], edit: TimelineBoundaryEdit, offset: Int64, shifts: [Int64],
                                 row: TimelineRows.Row, range: ClosedRange<Double>) -> some View {
        let edge: TimelineClipEdge = offset < 0 ? .leading : .trailing
        let left = range.lowerBound
        let width = range.upperBound - left
        let colors = Style.timelineColors(for: row.track.kind)
        let extensions = trims.filter { $0.edge == edge }.map { trim in
            ExtensionRegion(trim: trim, cut: layout.x(for: trim.cut) - left,
                            activeEdge: layout.x(for: trim.cut + edit.trimOffset(for: trim.clip.id, offset: offset, shifts: shifts)) - left,
                            accent: Style.timelineColors(for: row.track.kind, videoTint: videoTint(of: trim.clip)).accent)
        }
        let visible = extensions.filter { $0.end > $0.start && $0.end > 0 && $0.start < width }
        let blendWidth = min(12, layout.x(for: abs(offset)))
        let isRoll = trims.contains { $0.edge != edge }

        if isRoll {
            // Clear the interval given up by the other clip before drawing the extension over it.
            SwiftUI.Canvas { context, size in
                for trim in trims where trim.edge != edge {
                    let oldCut = layout.x(for: trim.cut) - left
                    let newCut = layout.x(for: trim.cut + offset) - left
                    let cleared = CGRect(x: min(oldCut, newCut), y: 0, width: abs(newCut - oldCut), height: size.height)
                    context.fill(Path(cleared), with: .color(row.track.isAudio ? Style.audioLane : Style.surface))
                    let start = trim.edge == .leading ? newCut : layout.x(for: trim.clip.position) - left
                    let end = trim.edge == .trailing ? newCut : layout.x(for: trim.clip.end) - left - 2
                    guard start < size.width, end > 0 else { continue }
                    let x = max(-8, start)
                    let rect = CGRect(x: x, y: 1, width: max(1, min(size.width + 8, end) - x), height: size.height - 2)
                    let accent = Style.timelineColors(for: row.track.kind, videoTint: videoTint(of: trim.clip)).accent
                    context.stroke(Path(roundedRect: rect, cornerRadius: 3.5),
                                   with: .color(accent), lineWidth: 1.4)
                }
            }
            .frame(width: width, height: row.clipHeight)
            .clipped()
            .offset(x: left, y: row.clipInset)
        }

        if row.isText {
            SwiftUI.Canvas { context, size in
                for region in visible {
                    let rect = CGRect(x: region.start, y: 0, width: region.end - region.start, height: size.height)
                    context.fill(Path(rect), with: .color(Style.trimPreviewUnderlay))
                    context.fill(Path(rect), with: .linearGradient(Gradient(colors: [colors.fill.opacity(Style.trimPreviewOpacity), colors.fill]),
                        startPoint: CGPoint(x: region.blendEdge(width: blendWidth), y: 0), endPoint: CGPoint(x: region.cut, y: 0)))
                }
            }
            .frame(width: width, height: row.clipHeight)
            .clipped()
            .offset(x: left, y: row.clipInset)
        } else {
            ForEach(visible) { region in
                let clip = region.trim.clip
                if let media = editor.media(for: clip.clip.mediaID) {
                    let start = max(0, region.start)
                    let end = min(width, region.end)
                    let outside = edge == .leading ? left : range.upperBound
                    let sourceEdge = edge == .trailing && row.track.isAudio ? region.trim.cut + offset : layout.time(at: outside)
                    let backing = edit.previewSource(for: clip, edge: edge, visibleEdge: sourceEdge, media: media)
                    let origin = layout.x(for: backing.position) - left
                    TimelineClip(placement: backing, media: media, isAudio: row.track.isAudio,
                                 images: editor.thumbnails[media.id] ?? [], samples: editor.waveforms[media.id],
                                 width: layout.clipWidth(backing), height: row.clipHeight,
                                 visibleOrigin: start - origin, viewport: end - start,
                                 isPlaying: editor.isPlaying, frameCache: editor.timelineFrames, selected: false,
                                 keyframeOffsets: [], select: {}, previewTileAnchor: edge == .leading ? region.cut - origin : 0)
                        .offset(x: origin - start)
                        .frame(width: end - start, height: row.clipHeight, alignment: .leading)
                        .clipped()
                        .compositingGroup()
                        .mask {
                            LinearGradient(colors: [.black.opacity(Style.trimPreviewOpacity), .black],
                                           startPoint: UnitPoint(x: (region.blendEdge(width: blendWidth) - start) / (end - start), y: 0.5),
                                           endPoint: UnitPoint(x: (region.cut - start) / (end - start), y: 0.5))
                        }
                        .background(Style.trimPreviewUnderlay)
                        .offset(x: left + start, y: row.clipInset)
                }
            }
        }

        if !visible.isEmpty {
            // Animate the tint layer only. Thumbnails, waveform and original cut stay still.
            SwiftUI.Canvas { context, size in
                for region in visible {
                    let start = max(0, region.start), end = min(size.width, region.end)
                    let added = Path(CGRect(x: start, y: 0, width: end - start, height: size.height))
                    context.fill(added, with: .linearGradient(Gradient(colors: [region.accent.opacity(0.72), .clear]),
                        startPoint: CGPoint(x: region.blendEdge(width: blendWidth), y: 0), endPoint: CGPoint(x: region.cut, y: 0)))
                }
            }
            .frame(width: width, height: row.clipHeight)
            .phaseAnimator(reduceMotion ? [0.27] : [0.08, 0.48]) { tint, opacity in
                tint.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.64)
            }
            .offset(x: left, y: row.clipInset)
        }

        SwiftUI.Canvas { context, size in
            for (index, region) in extensions.enumerated() {
                let clip = region.trim.clip
                let start = edge == .leading ? region.start : layout.x(for: clip.position) - left
                let end = edge == .trailing ? region.end : layout.x(for: clip.position) - left + max(1, layout.clipWidth(clip) - 2)
                guard start < size.width, end > 0 else { continue }
                let x = max(-8, start)
                let border = CGRect(x: x, y: 0, width: min(size.width + 8, end) - x, height: size.height)
                var layer = context
                if extensions.indices.contains(index + 1) {
                    let next = extensions[index + 1]
                    let nextStart = edge == .leading ? next.start : layout.x(for: next.trim.clip.position) - left
                    if nextStart < end {
                        layer.clip(to: Path(CGRect(x: 0, y: 0, width: max(0, nextStart), height: size.height)))
                    }
                }
                let outline = Path(roundedRect: border.insetBy(dx: min(1, border.width / 2), dy: 1), cornerRadius: 3.5)
                layer.stroke(outline, with: .color(.black.opacity(0.20)), lineWidth: 2)
                layer.stroke(outline, with: .color(region.accent), lineWidth: 1.4)
                let gripX = edge == .leading ? region.activeEdge + 4 : region.activeEdge - 6
                if !isRoll, end - start >= 12, gripX + 2 > 0, gripX < size.width {
                    let grip = Path(roundedRect: CGRect(x: gripX, y: (size.height - 14) / 2, width: 2, height: 14), cornerRadius: 1)
                    layer.stroke(grip, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
                    layer.fill(grip, with: .color(Style.trimGrip))
                }
            }
            let font = Font.system(size: 10, weight: .semibold)
            let ink = row.track.isAudio ? Style.audioInk : Style.ink
            let timeInk = row.track.isAudio ? Style.audioInk : Style.secondary
            let duration = context.resolve(Text("+\(Style.duration(abs(offset)))").font(font).monospacedDigit().foregroundStyle(timeInk))
            let frames = abs(offset) / editor.draft.frameGrid.frameTicks
            let compact = context.resolve(Text("+\(frames)帧").font(font).monospacedDigit().foregroundStyle(timeInk))
            let timeWidth = ceil(duration.measure(in: size).width)
            let compactWidth = ceil(compact.measure(in: size).width)
            let labelY = row.isText ? size.height / 2 : 7.5
            var labels = context
            labels.opacity = Style.trimPreviewOpacity
            for region in visible {
                let start = max(0, region.start) + (row.isText ? 9 : 5)
                let end = min(size.width, region.end) - 5
                let available = end - start
                guard available >= compactWidth else { continue }
                if available < timeWidth {
                    labels.draw(compact, at: CGPoint(x: end, y: labelY), anchor: .trailing)
                    continue
                }
                labels.draw(duration, at: CGPoint(x: end, y: labelY), anchor: .trailing)
                let titleWidth = available - timeWidth - 7
                let clip = region.trim.clip.clip
                guard titleWidth >= 18, let title = clip.textStyle?.label ?? clip.aiTitle ?? editor.media(for: clip.mediaID)?.fileName else { continue }
                let text = context.resolve(Text(title).font(font).foregroundStyle(ink))
                var label = labels
                label.clip(to: Path(CGRect(x: start, y: 0, width: titleWidth, height: size.height)))
                label.draw(text, at: CGPoint(x: start, y: labelY), anchor: .leading)
            }
            for region in visible {
                let cut = isRoll ? layout.x(for: edit.origin) - left : region.cut
                guard (0...size.width).contains(cut) else { continue }
                var line = Path()
                line.move(to: CGPoint(x: cut, y: 4))
                line.addLine(to: CGPoint(x: cut, y: size.height - 2))
                context.stroke(line, with: .color(Style.white.opacity(0.9)), lineWidth: 3)
                context.stroke(line, with: .color(region.accent), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))

                var notch = Path()
                notch.move(to: CGPoint(x: cut - 3, y: 1))
                notch.addLine(to: CGPoint(x: cut + 3, y: 1))
                notch.addLine(to: CGPoint(x: cut, y: 5))
                notch.closeSubpath()
                context.fill(notch, with: .color(region.accent))
            }
        }
        .frame(width: width, height: row.clipHeight)
        .clipped()
        .offset(x: left, y: row.clipInset)
    }

    private func keyframeTimes(in placement: PlacedClip) -> [Int64] {
        let picture = placement.clip.videoAdjustments.map { settings in
            PictureChannel.allCases.flatMap { settings.keyTimes(for: $0) }
        } ?? []
        let volume = placement.clip.audio?.volume.keys.map(\.time) ?? []
        let speed = (placement.clip.speed?.rate.keys ?? []).compactMap { editor.speedKeyTime(in: placement, sourceTime: $0.time) }
        let local = (picture + volume).compactMap { editor.videoKeyTime(in: placement, localTime: $0) }
        return Set(local + speed).sorted()
    }

    private func videoTint(of clip: PlacedClip) -> Style.VideoTint {
        Style.VideoTint(editor.media(for: clip.clip.mediaID))
    }

    private func dragOutline(at position: Int64, duration: Int64, row: TimelineRows.Row, videoTint: Style.VideoTint) -> some View {
        let colors = Style.timelineColors(for: row.track.kind, videoTint: videoTint)
        return RoundedRectangle(cornerRadius: 5)
            .fill(colors.fill.opacity(0.65))
            .strokeBorder(colors.accent, lineWidth: 1.5)
            .frame(width: max(3, layout.x(for: duration) - 2), height: row.clipHeight)
            .offset(x: layout.x(for: position), y: row.clipInset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func blankLaneGesture(viewport: CGSize, row: TimelineRows.Row? = nil, rows: TimelineRows? = nil) -> some Gesture {
        func drag(_ value: DragGesture.Value, finished: Bool) {
            if let row, let rows, row.clipRange.contains(value.startLocation.y + position.y),
               let right = gapHandle(at: value.startLocation.x + (movement?.startOffset ?? position.x), on: row.track) {
                updateMovement(right, track: row.track, viewport: viewport, rows: rows, value: value,
                               finished: finished, startEdge: .leading)
            } else {
                updateMarquee(value, viewport: viewport, finished: finished)
            }
        }
        return DragGesture(minimumDistance: 3, coordinateSpace: .named(TimelineLayout.laneViewport))
            .updating($draggingMarquee) { _, active, _ in active = true }
            .onChanged { drag($0, finished: false) }
            .onEnded { drag($0, finished: true) }
            .exclusively(before: SpatialTapGesture(coordinateSpace: .named(TimelineLayout.laneViewport)).onEnded { tap in
                let time = viewportLayout.time(at: tap.location.x)
                if !(row?.track.isPrimary == true && row?.clipRange.contains(tap.location.y + position.y) == true
                     && editor.selectPrimaryGap(at: time)) {
                    editor.clearSelection()
                }
                if !commandHeld, let target = playheadTarget(at: tap.location.x, viewport: viewport.width, on: row?.track) {
                    editor.scrubTimeline(to: target)
                }
            })
    }

    private func updateMarquee(_ value: DragGesture.Value, viewport: CGSize, finished: Bool) {
        guard isInteractive, !isLibraryDragging else { return }
        let endpoint = CGPoint(x: min(viewport.width, max(0, value.location.x)),
                               y: min(viewport.height, max(0, value.location.y)))
        var state: Marquee
        if let marquee {
            state = marquee
        } else {
            let extending = commandHeld
            state = Marquee(anchor: CGPoint(x: value.startLocation.x + position.x, y: value.startLocation.y + position.y),
                            initialSelection: extending ? editor.explicitlySelectedClipIDs : nil,
                            initialHighlights: extending ? editor.selectedClipIDs : [], endpoint: endpoint)
        }
        state.endpoint = endpoint
        if finished {
            let hits = layout.clipsIntersecting(state.bounds(offset: position.point), rows: TimelineRows(draft: editor.draft))
            if let initialSelection = state.initialSelection {
                editor.toggleClipSelection(hits, startingWith: initialSelection)
            } else {
                editor.replaceClipSelection(with: hits)
            }
            marquee = nil
        } else {
            marquee = state
        }
    }

    private func stripGesture(on track: TimelineTrack, viewport: CGSize, rows: TimelineRows) -> some Gesture {
        func drag(_ value: DragGesture.Value, finished: Bool) {
            let start = value.startLocation.x + (movement?.startOffset ?? position.x)
            if marquee == nil, let clip = layout.clip(at: start, on: track) {
                updateMovement(clip, track: track, viewport: viewport, rows: rows, value: value, finished: finished)
            } else if marquee == nil, let right = gapHandle(at: start, on: track) {
                updateMovement(right, track: track, viewport: viewport, rows: rows, value: value,
                               finished: finished, startEdge: .leading)
            } else {
                updateMarquee(value, viewport: viewport, finished: finished)
            }
        }
        return DragGesture(minimumDistance: 3, coordinateSpace: .named(TimelineLayout.laneViewport))
            .updating($draggingStrip) { _, active, _ in active = true }
            .onChanged { drag($0, finished: false) }
            .onEnded { drag($0, finished: true) }
            .exclusively(before: SpatialTapGesture(coordinateSpace: .named(TimelineLayout.laneViewport)).onEnded { tap in
                let x = tap.location.x + position.x
                guard let clip = layout.clip(at: x, on: track) else {
                    if !track.isPrimary || !editor.selectPrimaryGap(at: viewportLayout.time(at: tap.location.x)) {
                        editor.clearSelection()
                    }
                    if !commandHeld, let target = playheadTarget(at: tap.location.x, viewport: viewport.width, on: track) {
                        editor.scrubTimeline(to: target)
                    }
                    return
                }
                let localY = tap.location.y + position.y - (rows.row(at: tap.location.y + position.y)?.clipRange.lowerBound ?? 0)
                let keys = localY <= 10 && editor.selectedClipIDs.contains(clip.id) ? keyframeTimes(in: clip) : []
                tapClip(clip, at: x, keyframes: keys, viewport: viewport.width)
            })
    }

    private func clipGesture(_ clip: PlacedClip, on track: TimelineTrack, viewport: CGSize,
                             keyframes: [Int64], rows: TimelineRows) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(TimelineLayout.laneViewport))
            .updating($draggingClip) { _, active, _ in active = true }
            .onChanged { value in
                updateMovement(clip, track: track, viewport: viewport, rows: rows, value: value, finished: false)
            }
            .onEnded { value in
                updateMovement(clip, track: track, viewport: viewport, rows: rows, value: value, finished: true)
            }
            .exclusively(before: SpatialTapGesture().onEnded { tap in
                let x = layout.x(for: clip.position) + tap.location.x
                tapClip(clip, at: x, keyframes: tap.location.y <= 10 ? keyframes : [], viewport: viewport.width)
            })
    }

    private func tapClip(_ clip: PlacedClip, at contentX: Double, keyframes: [Int64], viewport: Double) {
        if commandHeld { editor.selectClip(clip, extending: true); return }
        let visible = position.x...(position.x + viewport)
        let candidates = (keyframes + [clip.position, clip.end]).filter { visible.contains(layout.x(for: $0)) }
        let target = snappingEnabled ? layout.nearestSnapPoint(to: contentX, in: candidates) : nil
        // Tapping a selected key marker keeps the rest of a multiselection intact.
        if let target, keyframes.contains(target) { editor.scrubTimeline(to: target); return }
        editor.selectClip(clip)
        if let target { editor.scrubTimeline(to: target) }
    }

    private func gapHandle(at x: Double, on track: TimelineTrack) -> PlacedClip? {
        let time = layout.time(at: x)
        let grid = editor.draft.frameGrid
        let nearby = track.placements(intersecting: time...(time + grid.frameTicks))
        guard let right = nearby.first(where: { $0.position >= time }),
              let pair = track.seam(at: right, edge: .leading, grid: grid),
              x >= layout.x(for: pair.left.end), x <= layout.x(for: right.position) else { return nil }
        return right
    }

    private func updateMovement(_ touched: PlacedClip, track: TimelineTrack, viewport: CGSize, rows: TimelineRows,
                                value: DragGesture.Value, finished: Bool, startEdge: TimelineClipEdge? = nil) {
        let x = value.startLocation.x + (movement?.startOffset ?? position.x)
        var clip = touched
        var edge = startEdge ?? TimelineClip.trimEdge(at: x - layout.x(for: touched.position), width: layout.clipWidth(touched))
        let selected = editor.selectedClipIDs
        if startEdge == nil, selected.count > 1, selected.contains(touched.id),
           abs(value.translation.height) > abs(value.translation.width) {
            edge = nil
        }
        if let touchedEdge = edge, !selected.isEmpty, !selected.contains(touched.id),
           let pair = track.seam(at: touched, edge: touchedEdge, grid: editor.draft.frameGrid),
           startEdge != nil || abs(layout.x(for: pair.right.position) - x) <= 2 {
            let neighbor = touchedEdge == .leading ? pair.left : pair.right
            if selected.contains(neighbor.id) {
                clip = neighbor
                edge = touchedEdge == .leading ? .trailing : .leading
            }
        }
        let current = movement?.id == clip.id ? movement : nil
        var next: Movement
        if let current {
            next = current
        } else {
            var gesture: TimelineBoundaryGesture?
            if let edge {
                if isRollHandle(at: x, clip: clip, edge: edge, on: track) {
                    gesture = .roll(right: clip.id, linked: editor.linkedSelectionEnabled)
                } else {
                    let ids = editor.contextClipIDs(for: clip.id)
                    gesture = edge == .leading
                        ? .extendHead(anchor: clip.id, selected: ids, linked: editor.linkedSelectionEnabled)
                        : .extendTail(anchor: clip.id, selected: ids, linked: editor.linkedSelectionEnabled)
                }
            }
            next = Movement(id: clip.id, groupIDs: selected.contains(clip.id) ? selected : [], kind: track.kind, trackID: track.id,
                            videoTint: videoTint(of: clip),
                            edge: edge, startOffset: position.x, playhead: editor.timelineTime,
                            boundary: gesture.flatMap { editor.draft.boundaryEdit(for: $0) })
        }
        defer {
            if finished { movement = nil } else if movement != next { movement = next }
        }

        let translation = value.translation.width + position.x - next.startOffset
        let ticks = Int64((translation / layout.pointsPerSecond * Double(EditTime.scale)).rounded())
        if let boundary = next.boundary {
            if boundary.gesture.applies(to: ticks) {
                let settings = snappingEnabled ? layout.snapping(at: next.playhead, holding: next.boundaryPlan?.anchor) : nil
                next.preview = nil
                next.group = nil
                let plan = editor.draft.boundaryPlacement(boundary, offset: ticks, snapping: settings)
                if finished {
                    editor.editBoundary(boundary.gesture, offset: plan.offset)
                } else {
                    next.boundaryPlan = plan
                }
                return
            }
            next.boundaryPlan = nil
        }
        if next.edge == nil {
            guard (-8...viewport.height + 8).contains(value.location.y),
                  (-TimelineLayout.headWidth...viewport.width + 8).contains(value.location.x) else {
                next.preview = nil
                next.group = nil
                return
            }
        }
        if next.groupIDs.count > 1 {
            let destination = next.edge == nil ? viewportLayout.moveDestination(at: value.location.y, kind: track.kind, rows: rows) : .track(track.id)
            let held = next.groupDestination == destination ? next.group?.anchor : nil
            let settings = snappingEnabled ? layout.snapping(at: next.playhead, holding: held) : nil
            if finished {
                editor.editClipGroup(next.groupIDs, anchor: clip.id, offset: ticks, edge: next.edge, destination: destination, snapping: settings)
            } else {
                if next.groupRevision != editor.mcpRevision || next.groupDestination != destination {
                    next.groupRevision = editor.mcpRevision
                    next.groupDestination = destination
                    if destination == .track(track.id) {
                        next.transfer = nil
                        next.groupLimits = editor.draft.groupLimits(for: next.groupIDs, anchor: clip.id, edge: next.edge)
                    } else {
                        next.groupLimits = nil
                        next.transfer = editor.draft.groupTransfer(for: next.groupIDs, anchor: clip.id, to: destination)
                    }
                }
                next.group = next.transfer.map {
                    editor.draft.groupPlacement($0, offset: ticks, snapping: settings)
                } ?? next.groupLimits.map {
                    editor.draft.groupPlacement($0, ignoring: next.groupIDs, offset: ticks, snapping: settings)
                }
            }
            return
        }
        if let edge = next.edge {
            let target = (edge == .leading ? clip.position : clip.end) + ticks
            let settings = dragSnapping(next, to: .track(track.id))
            if finished {
                editor.trimClip(clip.id, edge: edge, to: target, snapping: settings)
            } else if let plan = editor.draft.trimPlacement(for: clip.id, edge: edge, to: target, snapping: settings) {
                let start = edge == .leading ? plan.position : clip.position
                let end = edge == .trailing ? plan.position : clip.end
                next.preview = Movement.Preview(destination: .track(track.id), plan: plan, start: start, duration: end - start)
            }
            return
        }

        let destination = viewportLayout.moveDestination(at: value.location.y, kind: track.kind, rows: rows)
        let drop = TimelineDrop(destination: destination, position: clip.position + ticks)
        let settings = dragSnapping(next, to: destination)
        if finished {
            editor.moveClip(clip.id, to: drop, snapping: settings)
        } else {
            next.preview = editor.draft.movePlacement(for: clip.id, to: drop, snapping: settings).map {
                Movement.Preview(destination: destination, plan: $0, start: $0.position, duration: clip.clip.duration)
            }
        }
    }

    private func trimEdge(for clip: PlacedClip, from viewportX: Double) -> TimelineClipEdge? {
        let local = viewportX + position.x - layout.x(for: clip.position)
        return TimelineClip.trimEdge(at: local, width: layout.clipWidth(clip))
    }

    private func isRollHandle(at x: Double, clip: PlacedClip, edge: TimelineClipEdge, on track: TimelineTrack) -> Bool {
        // The seam itself rolls both clips. Grabbing inside the leading handle extends only that edge.
        edge == .leading && editor.explicitlySelectedClipIDs.isEmpty && x <= layout.x(for: clip.position) + 2
            && track.seam(at: clip, edge: edge, grid: editor.draft.frameGrid) != nil
    }

    private func trimCursor(at point: CGPoint, rows: TimelineRows) -> NSCursor? {
        if let movement {
            if case .roll = movement.boundary?.gesture { return .columnResize }
            return movement.edge == nil ? nil : .resizeLeftRight
        }
        guard !isScrubbing, !isLibraryDragging, marquee == nil, point.x >= TimelineLayout.headWidth,
              point.y >= TimelineLayout.rulerHeight else { return nil }
        let y = point.y - TimelineLayout.rulerHeight + position.y
        guard let row = rows.row(at: y) else { return nil }
        let viewportX = point.x - TimelineLayout.headWidth
        let x = viewportX + position.x
        guard let clip = layout.clip(at: x, on: row.track) else {
            guard gapHandle(at: x, on: row.track) != nil else { return nil }
            return editor.explicitlySelectedClipIDs.isEmpty ? .columnResize : .resizeLeftRight
        }
        guard let edge = trimEdge(for: clip, from: viewportX) else { return nil }
        if isRollHandle(at: x, clip: clip, edge: edge, on: row.track) { return .columnResize }
        return .resizeLeftRight
    }

    private func dragSnapping(_ movement: Movement, to destination: TimelineDrop.Destination) -> TimelineSnapping? {
        guard snappingEnabled else { return nil }
        let held = movement.preview?.destination == destination ? movement.preview?.plan : nil
        return layout.snapping(at: movement.playhead, holding: held)
    }

    private func ruler(viewport: Double) -> some View {
        TimelineRuler(position: position, zoom: displayZoom, frameTicks: editor.draft.frameGrid.frameTicks,
                      viewport: viewport, contentWidth: max(viewport, contentEndX))
        .clipped()
        .overlay(alignment: .bottom) { Rectangle().fill(Style.line).frame(height: 1) }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3)
            .updating($isScrubbing) { _, active, _ in active = true }
            .onChanged { value in
                dragPlayhead(to: value.location.x, viewport: viewport)
            }
            .onEnded { value in
                dragPlayhead(to: value.location.x, viewport: viewport)
                scrubSnap = nil
            }
            .exclusively(before: SpatialTapGesture().onEnded { tap in
                seekFromRuler(at: tap.location.x, viewport: viewport)
            }))
        .accessibilityLabel("时间线标尺")
    }

    private func playheadTarget(at x: Double, viewport: Double, on track: TimelineTrack? = nil,
                                holding held: Int64? = nil, keyframes: [Int64] = []) -> Int64? {
        guard snappingEnabled else { return nil }
        let viewportLayout = self.viewportLayout
        let threshold = viewportLayout.snapping(at: editor.timelineTime)
        return editor.draft.playheadSnapPosition(near: viewportLayout.time(at: x), holding: held,
            tolerance: threshold.tolerance, releaseTolerance: threshold.releaseTolerance, on: track,
            visible: viewportLayout.time(at: 0)...viewportLayout.time(at: viewport), keyframes: keyframes)
    }

    private func dragPlayhead(to x: Double, viewport: Double) {
        scrubSnap = playheadTarget(at: x, viewport: viewport, holding: scrubSnap)
        editor.scrubTimeline(to: scrubSnap ?? viewportLayout.time(at: x))
    }

    private func seekFromRuler(at x: Double, viewport: Double) {
        var keys: [Int64] = []
        if snappingEnabled {
            let selected = editor.selectedClipIDs
            if !selected.isEmpty {
                keys = editor.draft.placements.filter { selected.contains($0.id) }.flatMap { keyframeTimes(in: $0) }
            }
        }
        let target = playheadTarget(at: x, viewport: viewport, keyframes: keys)
        editor.scrubTimeline(to: target ?? viewportLayout.time(at: x))
    }

    private func revealClip(_ request: Editor.ClipFocus, viewport: CGSize, rows: TimelineRows) {
        guard let track = editor.draft.track(for: request.clipID),
              let row = (track.isAudio ? rows.audio : rows.visual).first(where: { $0.id == track.id }),
              let clip = row.track.placements.first(where: { $0.id == request.clipID }) else { return }
        // Fit very long clips before scrolling, so their first frame stays visible as well.
        let width = layout.x(for: clip.clip.duration)
        if request.fitEntireClip && width > viewport.width {
            let fit = max(minimumZoom, displayZoom * (viewport.width - 12) / width)
            if fit < editor.zoom {
                editor.zoom = fit
                return // The next layout uses the new scale and document width.
            }
        }
        let center = layout.x(for: clip.position) + (request.fitEntireClip ? width / 2 : min(width / 2, viewport.width * 0.30))
        let x = min(max(0, center - viewport.width / 2), max(0, contentEndX - viewport.width))
        let y = max(0, min(row.top, max(navigationOrigin.y, row.bottom - viewport.height)))
        lastCenteredRequest = request.requestID
        scroll.scrollTo(point: CGPoint(x: x, y: y))
    }

    private func followFocus(_ focus: Focus, from previous: Focus, viewport: CGSize) {
        guard !isScrubbing, drag == nil else { return }
        let x = layout.x(for: focus.time)
        if editor.isPlaying && previous.zoom == focus.zoom {
            let oldX = layout.x(for: previous.time)
            // After a manual pan, keep following only if the playhead is still in view.
            guard oldX >= position.x, oldX < position.x + viewport.width else { return }
        }
        let maxX = max(0, contentEndX - viewport.width)
        var target = min(position.x, maxX)
        if (previous.time != focus.time || previous.zoom != focus.zoom)
            && (x < position.x || x > position.x + viewport.width - 18) {
            target = min(maxX, max(0, x - viewport.width * 0.2))
        }

        if target != position.x { scroll.scrollTo(point: CGPoint(x: target, y: position.y)) }
    }

}

/// Clip positions and sizes are known before layout. Asking a stack for each child's
/// ideal size and alignment repeatedly lays out its filmstrip and adaptive header.
private struct TimelineClipBounds: LayoutValueKey {
    static let defaultValue = CGRect.zero
}

private struct TimelineClipLayout: Layout {
    let size: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews {
            let rect = view[TimelineClipBounds.self]
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}

private struct TimelineZoomSlider: View {
    let editor: Editor
    let position: TimelineViewport
    let minimum: Double
    @Binding var slider: Double
    var body: some View {
        let zoom = position.pinchZoom ?? editor.zoom
        let ratio = TimelineLayout.maximumZoom / minimum
        let value = Binding(get: { log(zoom / minimum) / log(ratio) }, set: { slider = $0 })
        EditorSlider(value: value, range: 0...1, label: "时间线缩放", compact: true,
                     valueDescription: String(format: "%.3g×", zoom))
    }
}

private struct TimelinePlayhead: View {
    let position: TimelineViewport
    let contentX: Double
    let visible: Bool
    let viewport: Double
    let height: Double

    var body: some View {
        let x = contentX - position.x
        if visible, x >= -0.01, x < viewport {
            Playhead(height: height)
                .offset(x: TimelineLayout.headWidth + max(0, x) - Playhead.width / 2, y: 18)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct TimelineRuler: View {
    let position: TimelineViewport
    let zoom: Double
    let frameTicks: Int64
    let viewport: Double
    let contentWidth: Double

    var body: some View {
        let range = position.drawingRange(viewport: viewport, content: contentWidth)
        ZStack(alignment: .leading) {
            Style.surface
            TimelineRulerTicks(zoom: zoom, frameTicks: frameTicks, origin: range.lowerBound)
                .frame(width: range.upperBound - range.lowerBound)
                .offset(x: range.lowerBound - position.x)
                .frame(width: viewport, alignment: .leading)
        }
        .frame(width: viewport, height: TimelineLayout.rulerHeight)
    }
}

private struct TimelineRulerTicks: View {
    @Environment(\.displayScale) private var displayScale
    let zoom: Double
    let frameTicks: Int64
    let origin: Double
    private var layout: TimelineLayout { TimelineLayout(zoom: zoom, offset: .zero) }
    var body: some View {
        SwiftUI.Canvas { context, size in
            #if ZOOM_QA
            MainActor.assumeIsolated { PanReplay.shared.rulerDraws += 1 }
            #endif
            let points = layout.pointsPerSecond
            let frameSpacing = layout.x(for: frameTicks)
            if frameSpacing >= 5 {
                let first = floor(origin / frameSpacing)
                let last = ceil((origin + size.width) / frameSpacing)
                var frames = Path()
                for index in stride(from: first, through: last, by: 1) {
                    let x = index * frameSpacing - origin
                    frames.move(to: CGPoint(x: x, y: size.height - 3))
                    frames.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(frames, with: .color(Style.handle.opacity(0.7)), lineWidth: 1)
            }
            let major = layout.majorRulerStep
            let divisions = major == 1 || major == 5 ? 5.0 : 4.0
            let step = major / divisions
            let minorCount = Int(divisions)
            let from = max(0, Int(floor(origin / (points * step))) - minorCount)
            let to = max(from, Int(ceil((origin + size.width) / (points * step))))
            var ticks = Path()
            for index in from...to {
                let second = Double(index) * step
                let x = second * points - origin
                let isMajor = index % minorCount == 0
                ticks.move(to: CGPoint(x: x, y: size.height - (isMajor ? 11 : 6)))
                ticks.addLine(to: CGPoint(x: x, y: size.height))
                if isMajor {
                    let text = rulerLabel(second, fractional: major < 1)
                    TimelineLabels.shared.label(text, face: .ruler, scale: displayScale)?
                        .draw(in: context, x: x + 3, midY: 13)
                }
            }
            context.stroke(ticks, with: .color(Style.handle), lineWidth: 1)
        }
    }

    private func rulerLabel(_ seconds: Double, fractional: Bool) -> String {
        let hundredths = Int((seconds * 100).rounded())
        let whole = hundredths / 100
        if fractional { return String(format: "%d:%02d.%02d", whole / 60, whole % 60, hundredths % 100) }
        if whole >= 3_600 { return String(format: "%d:%02d:%02d", whole / 3_600, (whole / 60) % 60, whole % 60) }
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

private struct Playhead: View {
    static let width = 10.0
    let height: Double
    var body: some View {
        VStack(spacing: 0) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: Self.width, y: 0))
                path.addLine(to: CGPoint(x: Self.width, y: 7))
                path.addLine(to: CGPoint(x: Self.width / 2, y: 12))
                path.addLine(to: CGPoint(x: 0, y: 7))
                path.closeSubpath()
            }
            .fill(Style.gold)
            .frame(width: Self.width, height: 12)
            Rectangle().fill(Style.gold).frame(width: 1, height: max(0, height - 35))
        }
    }
}


private struct TimelineAIFramePicker: View {
    let layout: TimelineLayout
    let grid: FrameGrid
    let duration: Int64
    @State private var hoverX: Double?

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.clear
                if let hoverX {
                    let time = min(grid.nearest(to: layout.time(at: hoverX)), grid.lastFrame(of: duration))
                    let x = layout.x(for: time) - layout.offset.x
                    if x >= 0, x <= geometry.size.width {
                        Rectangle().fill(Style.gold).frame(width: 1).offset(x: x).allowsHitTesting(false)
                        Text(verbatim: "\(time / grid.frameTicks) 帧")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .foregroundStyle(Style.ink)
                            .background(Style.softGold, in: RoundedRectangle(cornerRadius: 4))
                            .frame(maxWidth: .infinity, alignment: x < geometry.size.width / 2 ? .leading : .trailing)
                            .offset(x: x < geometry.size.width / 2 ? x + 3 : x - geometry.size.width - 3)
                            .allowsHitTesting(false)
                    }
                }
            }
            .contentShape(Rectangle())
            .pointerStyle(.rectSelection)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverX = point.x
                case .ended: hoverX = nil
                }
            }
        }
        .clipped()
    }
}
