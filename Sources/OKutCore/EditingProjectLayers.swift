import Foundation

extension VideoAdjustments {
    /// Jianying's native hard rectangle is relative to the fitted picture, y upwards.
    func nativeRectangle(media: Media, canvas: Canvas) -> [String: Double]? {
        guard let mask, mask.shape == .rectangle, !mask.inverted, mask.feather == 0, mask.rotation == 0,
              !hasOtherLayerEffects, media.aiVideoMode != .picture else { return nil }
        let size = VideoMaskSettings.referenceSize(source: CGSize(width: media.canvas.width, height: media.canvas.height),
                                                  canvas: CGSize(width: canvas.width, height: canvas.height))
        let center = mask.position(in: size)
        let x = center.x * 2 / size.width, y = center.y * 2 / size.height
        let w = mask.width / 100, h = mask.height / 100
        guard w > 0, h > 0, abs(x) + w <= 1, abs(y) + h <= 1 else { return nil }
        return ["centerX": x, "centerY": y, "width": w, "height": h]
    }

    var hasOtherLayerEffects: Bool {
        perspective.affectsPicture || chromaKey?.enabled == true || grade != ColorGrade() || corners.differs(from: PictureCorners()) || blur.differs(from: 0)
    }
}

extension EditingTimeline {
    mutating func prepareLayers(for format: ExportFormat, in folder: URL) async throws {
        var prepared: [Track] = [], backups: [Track] = []
        var originalIDs = Set<UUID>()
        for track in picture {
            var video: [Item] = [], text: [Item] = [], backup: [Item] = []
            for item in track.items {
                try Task.checkCancellation()
                let visual = item.clip.videoAdjustments ?? VideoAdjustments()
                let isText = item.media.kind == .text
                let fullPicture = item.media.aiVideoMode == .picture
                let needsBlackBase = fullPicture && (visual.affectsPicture ||
                    item.media.canvas.width * canvas.height != item.media.canvas.height * canvas.width)
                let nativeMask = format == .jianying && visual.nativeRectangle(media: item.media, canvas: canvas) != nil
                let requiresRender = isText ? item.clip.textStyle?.needsAppearanceLayer == true
                    : needsBlackBase || visual.hasOtherLayerEffects || (visual.mask != nil && !nativeMask)
                guard requiresRender else {
                    if isText { text.append(item) } else { video.append(item) }
                    continue
                }

                if isText { backup.append(item) }
                else if originalIDs.insert(item.media.id).inserted { originals.append(item.media) }
                var effects = visual
                var geometry: VideoAdjustments?
                // Render at the final scale for pixel-accurate blur, corner radii and zoomed footage.
                // With unit scale the centered layer fits the canvas and external translation/rotation is lossless.
                if !isText && !fullPicture && !visual.perspective.affectsPicture && !visual.width.differs(from: 100) && !visual.height.differs(from: 100) {
                    var placement = VideoAdjustments()
                    placement.position = effects.position
                    placement.rotation = effects.rotation
                    geometry = placement.affectsPicture ? placement : nil
                    effects.position = Keyframed(PicturePosition())
                    effects.rotation = Keyframed(0.0)
                }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let prefix = String(item.name.prefix(28)).replacingOccurrences(of: "/", with: "–")
                let name = prefix + (isText ? "（字效）" : "（效果）")
                var url = folder.appendingPathComponent(name).appendingPathExtension("mov")
                if FileManager.default.fileExists(atPath: url.path) {
                    url = folder.appendingPathComponent(name + "-" + item.clip.id.uuidString.prefix(8)).appendingPathExtension("mov")
                }
                let layer = Draft.exportLayer(canvas: canvas, media: item.media, clip: item.clip, adjustments: effects)
                let media = try await MediaEngine.renderEditingLayer(layer, at: item.position, to: url)
                let clip = item.clip.renderedLayer(media: media, geometry: geometry)
                video.append(Item(clip: clip, media: media, position: item.position, displayName: item.name))
            }
            if !text.isEmpty { prepared.append(Track(kind: .text, items: text)) }
            if !video.isEmpty { prepared.append(Track(kind: .video, items: video)) }
            if !backup.isEmpty { backups.append(Track(kind: .text, items: backup, isTextBackup: true)) }
        }
        picture = prepared + backups
    }

    /// FCPXML refers to final URLs. Only publish them once every complete source and layer exists.
    func packageMedia(in staging: URL, final: URL, effects: URL) throws -> [UUID: URL] {
        var urls: [UUID: URL] = [:], copies: [URL: URL] = [:]
        let files = FileManager.default
        let originalsDir = "原始素材"
        for media in (picture + sound).flatMap(\.items).map(\.media) + originals {
            try Task.checkCancellation()
            guard let url = media.url, urls[media.id] == nil else { continue }
            let source = url.standardizedFileURL.resolvingSymlinksInPath()
            if let existing = copies[source] { urls[media.id] = existing; continue }
            let target: URL
            if url.deletingLastPathComponent().standardizedFileURL.path == effects.standardizedFileURL.path {
                target = final.appendingPathComponent(effects.lastPathComponent).appendingPathComponent(url.lastPathComponent)
            } else {
                // Give different files of the same name separate locations; keep each camera filename intact.
                let relative = originalsDir + "/" + media.id.uuidString
                let dir = staging.appendingPathComponent(relative)
                try files.createDirectory(at: dir, withIntermediateDirectories: true)
                try files.copyItem(at: source, to: dir.appendingPathComponent(url.lastPathComponent))
                target = final.appendingPathComponent(relative).appendingPathComponent(url.lastPathComponent)
            }
            copies[source] = target
            urls[media.id] = target
        }
        return urls
    }
}
