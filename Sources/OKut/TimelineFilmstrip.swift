import OKutCore
import SwiftUI

/// Exact source frames survive scrolling offscreen and switching between a lane and its edit handles.
@MainActor final class TimelineFrameCache {
    private var images: [URL: [Int64: CGImage]] = [:]
    private var order: [(url: URL, time: Int64, cost: Int)] = []
    private var oldest = 0
    private var cost = 0

    func frames(for media: Media) -> [Int64: CGImage] {
        guard let url = media.url else { return [:] }
        return images[url] ?? [:]
    }

    func load(_ media: Media, times: [Int64]) async -> Bool {
        guard media.kind == .video, let url = media.url else { return false }
        let missing = Set(times.filter { images[url]?[$0] == nil })
        // A different visible row can finish decoding between this view's draw and its load task.
        guard !missing.isEmpty else { return !times.isEmpty }
        var loaded = false
        for await (time, image) in MediaEngine.timelineFrames(for: media, at: missing.sorted()) {
            guard !Task.isCancelled else { break }
            loaded = true
            guard images[url]?[time] == nil else { continue }
            let bytes = image.bytesPerRow * image.height
            images[url, default: [:]][time] = image
            order.append((url, time, bytes))
            cost += bytes
            while cost > 48 * 1024 * 1024 {
                let entry = order[oldest]
                images[entry.url]?[entry.time] = nil
                if images[entry.url]?.isEmpty == true { images[entry.url] = nil }
                cost -= entry.cost
                oldest += 1
            }
            if oldest > 512 {
                order.removeFirst(oldest)
                oldest = 0
            }
        }
        return loaded
    }
}

enum TimelineFilmstrip {
    // Each missing tile uses the same small symbol. Use a bitmap so a dense lane
    // doesn't resolve and render hundreds of identical vector symbols per frame.
    @MainActor private static let placeholder: Image = {
        let symbol = Image(systemName: "film")
        let renderer = ImageRenderer(content: symbol.resizable().frame(width: 14, height: 14))
        renderer.scale = 3
        guard let bitmap = renderer.cgImage else { return symbol }
        return Image(decorative: bitmap, scale: renderer.scale).renderingMode(.template)
    }()

    struct Tile {
        let time: Int64
        let x: Double
        let width: Double
    }

    static func tiles(for placement: PlacedClip, width: Double, left: Double, right: Double,
                      anchor: Double = 0) -> [Tile] {
        let tileWidth = 55.0
        let phase = anchor.truncatingRemainder(dividingBy: tileWidth)
        let first = Int(floor((max(0, left) - phase) / tileWidth))
        let end = Int(ceil((min(width, right) - phase) / tileWidth))
        guard end > first else { return [] }
        let clip = placement.clip
        let timing = clip.speed == nil ? nil : clip.timeMap
        return (first..<end).map { index in
            let start = Double(index) * tileWidth + phase
            let x = max(0, start)
            let size = min(width, start + tileWidth) - x
            let time = Double(clip.duration) * ((x + size / 2) / width)
            let offset = timing?.sourceOffset(at: time) ?? Int64(time.rounded())
            return Tile(time: clip.start + min(clip.sourceDuration - 1, offset), x: x, width: size)
        }
    }

    @MainActor static func draw(_ tiles: [Tile], media: Media, fallbacks: [CGImage], frames: [Int64: CGImage],
                                in context: GraphicsContext, at origin: CGPoint, height: Double, fill: Color) {
        for tile in tiles {
            let rect = CGRect(x: origin.x + tile.x, y: origin.y, width: tile.width, height: height)
            var image = frames[tile.time]
            if image == nil, !fallbacks.isEmpty, media.duration > 0 {
                let fraction = Double(tile.time - media.start) / Double(media.duration)
                image = fallbacks[min(fallbacks.count - 1, max(0, Int(fraction * Double(fallbacks.count))))]
            }
            if let image {
                let scale = max(rect.width / Double(image.width), rect.height / Double(image.height))
                let w = Double(image.width) * scale, h = Double(image.height) * scale
                var crop = context
                crop.clip(to: Path(rect))
                crop.draw(Image(decorative: image, scale: 1),
                          in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
            } else {
                context.fill(Path(rect), with: .color(fill))
                var crop = context
                crop.clip(to: Path(rect))
                crop.draw(placeholder,
                          in: CGRect(x: rect.midX - 7, y: rect.midY - 7, width: 14, height: 14))
            }
            context.fill(Path(CGRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: height)),
                         with: .color(.black.opacity(0.1)))
        }
    }
}
