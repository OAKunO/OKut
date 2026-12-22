import Foundation

package struct ChatCurveEdit: Decodable {
    enum Channel: String, Decodable {
        case all, scale, scaleWidth, scaleHeight, position, rotation, corners, opacity, blur, perspective, color, speed, volume

        var pictureChannels: [PictureChannel] {
            switch self {
            case .all: PictureChannel.allCases
            case .scale: [.width, .height]
            case .scaleWidth: [.width]
            case .scaleHeight: [.height]
            case .position: [.position]
            case .rotation: [.rotation]
            case .corners: [.corners]
            case .blur: [.blur]
            case .opacity: [.opacity]
            case .perspective: TiltAxis.allCases.map(PictureChannel.tilt) + PerspectivePin.allCases.map(PictureChannel.pin)
            case .color: GradeParameter.allCases.map(PictureChannel.grade)
            case .speed, .volume: []
            }
        }
    }

    let clipIDs: [UUID]
    let channels: [Channel]
    let preset: KeyframePreset

    package struct Result {
        package let draft: Draft
        package let changed: Int
        package let message: String
    }

    package func apply(in original: Draft, baseline: Draft, selection: Set<UUID>) throws -> Result {
        let ids = Set(clipIDs)
        guard !ids.isEmpty, ids.count == clipIDs.count, ids.isSubset(of: selection), !channels.isEmpty else {
            throw AIVideoError.worker("曲线目标必须来自发送消息时链接的片段。")
        }
        // Validate before retiming anything. Unrelated edits made while planning remain in the current draft.
        let targets = try clipIDs.map { id -> (PlacedClip, TimelineTrack.Kind) in
            guard let oldLane = baseline.track(for: id), let lane = original.track(for: id), oldLane.id == lane.id,
                  let item = lane.placements.first(where: { $0.id == id }),
                  oldLane.placements.first(where: { $0.id == id }) == item else { throw AIVideoError.stale }
            return (item, lane.kind)
        }
        var draft = original
        var changed = 0, matched = 0, clips = 0
        let picture = Set(channels.flatMap(\.pictureChannels))
        let curve = preset.curve
        func intervals(_ segments: [KeyframeSegment], duration: Int64, edit: (KeyframeSegment) -> Void) {
            for segment in segments where segment.start >= 0 && segment.start < duration && segment.end <= duration {
                matched += 1
                guard (segment.curve ?? KeyframePreset.linear.curve) != curve else { continue }
                edit(segment)
                changed += 1
            }
        }
        for (item, kind) in targets.sorted(by: { $0.0.position > $1.0.position }) {
            let count = matched
            if kind == .video, item.clip.videoAdjustments != nil, !picture.isEmpty {
                draft.editVideo(item.id) { settings in
                    for channel in picture {
                        intervals(settings.segments(for: channel), duration: item.clip.duration) { segment in
                            // Locked scale can have independent width/height timestamps in older drafts.
                            switch channel {
                            case .width: settings.width.setCurve(curve, from: segment.start, to: segment.end)
                            case .height: settings.height.setCurve(curve, from: segment.start, to: segment.end)
                            default: settings.setCurve(curve, for: channel, on: segment)
                            }
                        }
                    }
                }
            }
            if kind == .audio, item.clip.audio != nil, channels.contains(.all) || channels.contains(.volume) {
                draft.editAudio(item.id) { settings in
                    intervals(settings.volume.segments, duration: item.clip.duration) {
                        settings.volume.setCurve(curve, from: $0.start, to: $0.end)
                    }
                }
            }
            if item.clip.speed != nil, channels.contains(.all) || channels.contains(.speed) {
                draft.editSpeed(item.id) { speed in
                    intervals(speed.rate.segments, duration: speed.sourceDuration) {
                        speed.rate.setCurve(curve, from: $0.start, to: $0.end)
                    }
                }
            }
            if matched > count { clips += 1 }
        }
        let message: String
        if matched == 0 { message = "所选参数没有相邻的两个关键帧，暂无可设置的曲线。" }
        else if changed == 0 { message = "\(clips) 个片段的 \(matched) 段曲线已经是「\(preset.title)」。" }
        else { message = "\(clips) 个片段的 \(matched) 段关键帧曲线已统一为「\(preset.title)」。" }
        return Result(draft: draft, changed: changed, message: message)
    }
}
