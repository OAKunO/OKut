import OKutCore
import SwiftUI

/// One buffered drawing surface per lane, using the same tiles and waveform as an editable clip.
struct TimelineMediaStrip: View {
    @Environment(\.displayScale) private var displayScale
    let editor: Editor
    let clips: ArraySlice<PlacedClip>
    let detailedIDs: Set<UUID>
    let selected: Set<UUID>
    let moving: Set<UUID>
    let isAudio: Bool
    let layout: TimelineLayout
    let origin: Double
    let viewport: Double
    let deferLoading: Bool
    @State private var hovered: UUID?
    @State private var frameRevision = 0

    private struct Item: Identifiable {
        let placement: PlacedClip
        let media: Media
        let x: Double
        let width: Double
        let tiles: [TimelineFilmstrip.Tile]
        var id: UUID { placement.id }
    }

    private struct HeaderKey: Hashable {
        let mediaID: UUID
        let title: String?
        let duration: Int64
        let width: Double
    }

    private struct Header {
        let title: TimelineLabels.Label?
        let duration: TimelineLabels.Label?
    }

    var body: some View {
        let items: [Item] = clips.compactMap { placement in
            guard !detailedIDs.contains(placement.id), let media = editor.media(for: placement.clip.mediaID) else { return nil }
            let x = layout.x(for: placement.position) - origin
            let width = max(1, layout.clipWidth(placement) - 2)
            guard x < viewport, x + width > 0 else { return nil }
            let tiles = isAudio ? [] : TimelineFilmstrip.tiles(for: placement, width: width, left: -x, right: viewport - x)
            return Item(placement: placement, media: media, x: x, width: width, tiles: tiles)
        }
        let thumbnails = editor.thumbnails
        let waveforms = editor.waveforms
        let cache = editor.timelineFrames
        let _ = frameRevision
        var frames: [UUID: [Int64: CGImage]] = [:]
        if !isAudio {
            for item in items where frames[item.media.id] == nil { frames[item.media.id] = cache.frames(for: item.media) }
        }
        var requests: [UUID: [Int64]] = [:]
        if !deferLoading {
            for item in items where isAudio || item.width >= 28 {
                requests[item.media.id, default: []].append(contentsOf: item.tiles.map(\.time))
            }
        }
        return SwiftUI.Canvas { context, size in
            var headers: [HeaderKey: Header] = [:]
            for item in items {
                let rect = CGRect(x: item.x, y: 0, width: item.width, height: size.height)
                let shape = Path(roundedRect: rect, cornerRadius: min(4, item.width / 2))
                var inside = context
                let isSelected = selected.contains(item.id)
                if moving.contains(item.id) { inside.opacity *= Style.timelineDragOpacity }
                inside.clip(to: shape)
                inside.fill(shape, with: .color(isAudio ? Style.audioFill : Style.softGold))
                if isAudio {
                    let left = max(0, -item.x), right = min(item.width, size.width - item.x)
                    var wave = inside
                    wave.translateBy(x: item.x + left, y: 15)
                    let path = TimelineClip.waveformPath(placement: item.placement, media: item.media,
                                                         samples: waveforms[item.media.id], contentWidth: item.width,
                                                         left: left, right: right, height: size.height - 15)
                    wave.fill(path, with: .color(Style.audioWave))
                } else {
                    TimelineFilmstrip.draw(item.tiles, media: item.media, fallbacks: thumbnails[item.media.id] ?? [],
                                           frames: frames[item.media.id] ?? [:], in: inside, at: CGPoint(x: item.x, y: 15),
                                           height: size.height - 15, fill: Style.cream)
                }
                let header = CGRect(x: item.x, y: 0, width: item.width, height: 15)
                inside.fill(Path(header), with: .color(isAudio ? Style.audioHeader : Style.warm.opacity(0.56)))
                if item.width >= 30, item.x + 5 < size.width {
                    let key = HeaderKey(mediaID: item.media.id, title: item.placement.clip.aiTitle,
                                        duration: item.placement.clip.duration, width: item.width)
                    let labels = headers[key] ?? headerLabels(for: item)
                    headers[key] = labels
                    if let title = labels.title {
                        title.draw(in: inside, x: item.x + 5, midY: 7.5)
                        labels.duration?.draw(in: inside, x: item.x + 12 + title.width, midY: 7.5)
                    }
                }
                let stroke = isSelected ? Style.gold : (isAudio ? Style.audioStroke : Style.lineStrong)
                inside.stroke(shape, with: .color(stroke), lineWidth: isSelected ? 3 : 2)
                if isSelected || hovered == item.id, item.width >= 12 {
                    var handles = inside
                    handles.opacity *= isSelected ? 1 : 0.65
                    for gripX in [rect.minX + 4, rect.maxX - 4] {
                        let grip = Path(roundedRect: CGRect(x: gripX, y: rect.midY - 7, width: 2, height: 14), cornerRadius: 1)
                        handles.stroke(grip, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
                        handles.fill(grip, with: .color(Style.trimGrip))
                    }
                }
            }
        }
        .onContinuousHover { phase in
            let id: UUID?
            if case .active(let point) = phase { id = layout.clip(at: origin + point.x, in: clips)?.id }
            else { id = nil }
            if hovered != id { hovered = id }
        }
        .help(hovered.flatMap { id in items.first { $0.placement.id == id } }.map {
            "\($0.placement.clip.aiTitle ?? $0.media.fileName) · \(Style.duration($0.placement.clip.duration))"
        } ?? "")
        .accessibilityRepresentation {
            ZStack(alignment: .leading) {
                ForEach(items) { item in
                    let name = item.placement.clip.aiTitle ?? item.media.name
                    Button("\(isAudio ? "音频" : "视频")片段 \(name)") { editor.selectClip(item.placement) }
                        .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                        .accessibilityValue(Style.duration(item.placement.clip.duration))
                        .accessibilityActions {
                            Button(selected.contains(item.id) ? "从多选中移除" : "加入多选") { editor.selectClip(item.placement, extending: true) }
                            Button(selected.contains(item.id) ? "删除所选片段" : "删除片段", role: .destructive) { editor.deleteTimelineClip(item.id) }
                        }
                        .frame(width: layout.clipWidth(item.placement))
                        .offset(x: item.x)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .task(id: requests, priority: .utility) {
            guard !requests.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            for (id, times) in requests {
                guard !Task.isCancelled, let media = editor.media(for: id) else { return }
                if isAudio { editor.loadWaveform(media) }
                else if await cache.load(media, times: times) { frameRevision &+= 1 }
            }
        }
    }

    private func headerLabels(for item: Item) -> Header {
        let available = item.width - 10
        let text = item.placement.clip.aiTitle ?? item.media.fileName
        let labels = TimelineLabels.shared
        let title = labels.label(text, face: isAudio ? .audio : .title, scale: displayScale, maxWidth: available)
        let room = available - (title?.width ?? 0) - 7
        if room >= 40, let duration = labels.label(Style.duration(item.placement.clip.duration),
                                                  face: isAudio ? .audioDuration : .duration, scale: displayScale),
           duration.width <= room { return Header(title: title, duration: duration) }
        return Header(title: title, duration: nil)
    }
}
