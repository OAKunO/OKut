import AVFoundation
import Vision

package enum CirclePortrait {
    package enum Corner: String, Decodable {
        case bottomLeft, bottomRight, topLeft, topRight
        package var label: String {
            switch self {
            case .bottomLeft: "左下角"
            case .bottomRight: "右下角"
            case .topLeft: "左上角"
            case .topRight: "右上角"
            }
        }
    }

    struct Origin: Equatable, Codable, Sendable {
        let camera: UUID
        let background: UUID
    }

    package struct Piece: Equatable, Sendable {
        package let camera: PlacedClip
        package let background: PlacedClip
        let lane: UUID
        let range: Range<Int64>
    }

    package static func pieces(in draft: Draft, selection: Set<UUID>) throws -> [Piece] {
        guard let primary = draft.tracks.first(where: \.isPrimary) else { throw AIVideoError.missingRange }
        let assets = Dictionary(draft.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let selectedPortraits = draft.tracks.flatMap(\.placements).filter { selection.contains($0.id) }.compactMap(\.clip.portraitOrigin)
        let cameras = primary.placements.filter { assets[$0.clip.mediaID]?.kind == .video }
        let cameraIDs = selection.union(selectedPortraits.map(\.camera))
        let selectedCameras = cameras.filter { cameraIDs.contains($0.id) }
        let sources = selectedCameras.isEmpty ? cameras : selectedCameras
        let backgroundLanes = draft.tracks.prefix { $0.id != primary.id }.filter { $0.kind == .video }
        let backgrounds = backgroundLanes.flatMap { lane in
            lane.placements.filter { item in
                let kind = assets[item.clip.mediaID]?.kind
                return item.clip.portraitOrigin == nil && (kind == .video || kind == .image)
            }.map { (lane.id, $0) }
        }
        let backgroundIDs = selection.union(selectedPortraits.map(\.background))
        let linked = backgrounds.filter { backgroundIDs.contains($0.1.id) }
        guard !linked.isEmpty || !selectedCameras.isEmpty else { throw AIVideoError.worker("请选择要放头像的录屏或同期主轨口播。") }
        var result: [Piece] = []
        for (lane, background) in linked.isEmpty ? backgrounds : linked {
            let overlaps = sources.filter { $0.position < background.end && $0.end > background.position }
            if selectedCameras.isEmpty && !linked.isEmpty {
                var covered = background.position
                for clip in overlaps {
                    guard clip.position <= covered else { break }
                    covered = max(covered, clip.end)
                }
                guard covered >= background.end else { throw AIVideoError.worker("这段录屏没有完整的同期主轨视频，请选中有口播的范围。") }
            }
            for camera in overlaps {
                let range = max(camera.position, background.position)..<min(camera.end, background.end)
                result.append(Piece(camera: camera, background: background, lane: lane, range: range))
            }
        }
        result.sort { $0.range.lowerBound < $1.range.lowerBound }
        guard !result.isEmpty else { throw AIVideoError.worker("选中的录屏与主轨口播没有重叠。") }
        for (a, b) in zip(result, result.dropFirst()) where a.range.overlaps(b.range) {
            throw AIVideoError.worker("同一时间有多个叠加画面，请只链接要放头像的那层录屏。")
        }
        return result
    }

    package static func layouts(for pieces: [Piece], draft: Draft, corner: Corner) async throws -> [VideoAdjustments] {
        let canvas = CGSize(width: draft.renderCanvas.width, height: draft.renderCanvas.height)
        let step = draft.frameGrid.frameTicks
        var generators: [UUID: AVAssetImageGenerator] = [:]
        var result: [VideoAdjustments] = []
        for piece in pieces {
            let clip = piece.camera.clip
            guard let media = draft.media.first(where: { $0.id == clip.mediaID }), let url = media.url else { throw AIVideoError.missingRange }
            let generator: AVAssetImageGenerator
            if let cached = generators[media.id] {
                generator = cached
            } else {
                generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 960)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = EditTime.cm(media.canvas.frameTicks)
                generators[media.id] = generator
            }
            let duration = piece.range.count
            let samples = min(32, max(3, duration / Int(EditTime.scale) + 2))
            var faceBounds = CGRect.null
            var largest = CGSize.zero
            for i in 0..<samples {
                try Task.checkCancellation()
                let time = piece.range.lowerBound + max(0, Int64(duration) - step) * Int64(i) / Int64(samples - 1)
                let tick = clip.start + clip.timeMap.sourceOffset(at: Double(time - piece.camera.position))
                guard let image = try? await generator.image(at: EditTime.cm(tick)).image else { continue }
                let detector = VNDetectFaceRectanglesRequest()
                try VNImageRequestHandler(cgImage: image).perform([detector])
                let faces = (detector.results ?? []).map(\.boundingBox).sorted { $0.width * $0.height > $1.width * $1.height }
                guard let face = faces.first else { continue }
                if faces.count > 1 && faces[1].width * faces[1].height > face.width * face.height * 0.6 {
                    throw AIVideoError.worker("同期口播里有多张大小接近的人脸，请先选定要做头像的人物。")
                }
                faceBounds = faceBounds.union(face)
                largest.width = max(largest.width, face.width)
                largest.height = max(largest.height, face.height)
            }
            guard !faceBounds.isNull else {
                throw AIVideoError.worker("在第 \(piece.range.lowerBound / step) 帧附近的同期口播里没有定位到人脸。")
            }
            let source = CGSize(width: media.canvas.width, height: media.canvas.height)
            result.append(layout(bounds: faceBounds, faceSize: largest, source: source, canvas: canvas, corner: corner))
        }
        return result
    }

    // Vision's normalized upright bounds and the mask inspector both use Y up.
    // Clip position in the canvas uses Y down.
    static func layout(bounds: CGRect, faceSize: CGSize, source: CGSize, canvas: CGSize, corner: Corner) -> VideoAdjustments {
        let fit = VideoMaskSettings.referenceSize(source: source, canvas: canvas)
        let short = min(fit.width, fit.height)
        let diameter = min(short, max((bounds.width + 0.65 * faceSize.width) * fit.width,
                                      (bounds.height + 0.85 * faceSize.height) * fit.height))
        let radius = diameter / 2
        let x = min(fit.width - radius, max(radius, bounds.midX * fit.width)) - fit.width / 2
        let y = min(fit.height - radius, max(radius, (bounds.midY + 0.12 * faceSize.height) * fit.height)) - fit.height / 2
        let edge = min(canvas.width, canvas.height)
        let scale = min(5, max(0.01, 0.24 * edge / diameter))
        let inset = 0.04 * edge + radius * scale
        let right = corner == .bottomRight || corner == .topRight
        let bottom = corner == .bottomLeft || corner == .bottomRight
        var mask = VideoMaskSettings(shape: .circle)
        mask.width = min(100, max(1, diameter / short * 100))
        mask.setPosition(.init(x: x, y: y))
        var settings = VideoAdjustments()
        settings.mask = mask
        settings.width = Keyframed(scale * 100)
        settings.height = settings.width
        settings.position = Keyframed(.init(x: (right ? 1 : -1) * (canvas.width / 2 - inset) - x * scale,
                                             y: (bottom ? 1 : -1) * (canvas.height / 2 - inset) + y * scale))
        return settings
    }
}
