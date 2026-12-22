import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Fractions of the untransformed source picture, measured from the top left.
package struct ChatBlurRegion: Decodable {
    let clipID: UUID
    let startFrame: Int64
    let endFrame: Int64
    let left: Double
    let top: Double
    let right: Double
    let bottom: Double
    let strength: Double
    let outside: Bool

    package static func apply(_ regions: [Self], in original: Draft, baseline: Draft, selection: Set<UUID>) throws -> Draft {
        guard !regions.isEmpty else { throw AIVideoError.worker("缺少局部模糊区域。") }
        var draft = original
        let grid = draft.frameGrid, step = grid.frameTicks
        for region in regions {
            guard selection.contains(region.clipID), let lane = original.track(for: region.clipID), lane.kind == .video,
                  let item = lane.placements.first(where: { $0.id == region.clipID }),
                  let asset = original.media.first(where: { $0.id == item.clip.mediaID }),
                  asset.kind == .video, asset.aiSegmentNumber == nil,
                  region.startFrame >= grid.atOrAfter(item.position) / step, region.startFrame <= region.endFrame,
                  region.endFrame <= grid.lastFrame(of: item.end) / step,
                  0 <= region.left, region.left < region.right, region.right <= 1,
                  0 <= region.top, region.top < region.bottom, region.bottom <= 1, (1...100).contains(region.strength)
            else { throw AIVideoError.worker("局部模糊的目标、时间或矩形无效。") }
            guard let before = baseline.track(for: item.id), before.id == lane.id,
                  before.placements.first(where: { $0.id == item.id }) == item else { throw AIVideoError.stale }
            guard item.clip.videoAdjustments?.mask == nil else {
                throw AIVideoError.worker("此片段已有蒙版，请先指定可单独处理的画面。")
            }
            let start = region.startFrame * step
            let end = min(item.end, (region.endFrame + 1) * step)
            let copies = draft.duplicateVisualRange(from: lane.id, range: start..<end, at: start, above: lane.id)
            guard copies.count == 1, let layer = copies.first else { throw AIVideoError.worker("无法建立局部模糊图层。") }
            let size = VideoMaskSettings.referenceSize(source: CGSize(width: asset.canvas.width, height: asset.canvas.height),
                                                       canvas: CGSize(width: draft.renderCanvas.width, height: draft.renderCanvas.height))
            var mask = VideoMaskSettings(shape: .rectangle)
            mask.width = max(1, (region.right - region.left) * 100)
            mask.height = max(1, (region.bottom - region.top) * 100)
            mask.setPosition(.init(x: (region.left + region.right - 1) * size.width / 2,
                                   y: (1 - region.top - region.bottom) * size.height / 2))
            mask.inverted = region.outside
            mask.feather = 1
            draft.editVideo(layer.id) {
                $0.mask = mask
                $0.blur = Keyframed(region.strength)
            }
        }
        return draft
    }

    static func previews(in draft: Draft, selection: Set<UUID>, directory: URL) async throws -> [[String: Any]] {
        var samples: [[String: Any]] = []
        let grid = draft.frameGrid, step = grid.frameTicks
        let links = draft.chatClipLinks(for: selection).filter { $0.kind == .video }
        for link in links {
            guard let lane = draft.track(for: link.id), let item = lane.placements.first(where: { $0.id == link.id }),
                  let media = draft.media.first(where: { $0.id == item.clip.mediaID }),
                  media.kind == .video, media.aiSegmentNumber == nil, let url = media.url else { continue }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 720)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = EditTime.cm(media.canvas.frameTicks)
            let first = grid.atOrAfter(item.position) / step, last = grid.lastFrame(of: item.end) / step
            guard first <= last else { continue }
            let middle = first + (last - first) / 2
            let frames = links.count <= 4 ? Set([first, middle, last]) : Set([middle])
            for frame in frames.sorted() {
                try Task.checkCancellation()
                guard samples.count < 16 else { return samples }
                let tick = item.clip.start + item.clip.timeMap.sourceOffset(at: Double(frame * step - item.position))
                guard let image = try? await generator.image(at: EditTime.cm(tick)).image else { continue }
                let name = "source-\(samples.count).jpg"
                let path = directory.appendingPathComponent(name)
                guard let target = CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(target, image, nil)
                if CGImageDestinationFinalize(target) { samples.append(["clipID": item.id.uuidString, "frame": frame, "file": name]) }
            }
        }
        return samples
    }
}
