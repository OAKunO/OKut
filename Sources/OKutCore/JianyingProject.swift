import Foundation

enum JianyingProject {
    private typealias Object = [String: Any]
    private static func id() -> String { UUID().uuidString }
    private static func micros(_ ticks: Int64) -> Int64 {
        Int64((Double(ticks) * 1_000_000 / Double(EditTime.scale)).rounded())
    }
    private static func range(_ start: Int64, _ end: Int64) -> Object {
        ["start": micros(start), "duration": micros(end) - micros(start)]
    }
    private static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func write(_ timeline: EditingTimeline, name: String, staging: URL, destination: URL) throws {
        let files = FileManager.default
        let local = staging.appendingPathComponent("Resources/local", isDirectory: true)
        try files.createDirectory(at: local, withIntermediateDirectories: true)
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let projectID = id()
        var materials: [String: [Object]] = ["videos": [], "audios": [], "texts": [], "speeds": []]
        var imports: [Object] = []
        var copied: [URL: (path: String, localID: String)] = [:]
        var visualIDs: [UUID: String] = [:], audioIDs: [UUID: String] = [:]

        func fileMaterial(_ media: Media, audio: Bool) throws -> String {
            if let cached = audio ? audioIDs[media.id] : visualIDs[media.id] { return cached }
            guard let source = media.url else { throw MediaError.missingSource(media.fileName) }
            let canonical = source.standardizedFileURL.resolvingSymlinksInPath()
            let type = media.kind == .image ? "photo" : (media.kind == .audio ? "music" : "video")
            let file: (path: String, localID: String)
            if let existing = copied[canonical] {
                file = existing
            } else {
                let localID = id()
                let target = local.appendingPathComponent(localID).appendingPathExtension(source.pathExtension)
                try files.copyItem(at: canonical, to: target)
                let path = "./Resources/local/" + target.lastPathComponent
                file = (path, localID)
                copied[canonical] = file
                imports.append(["id": localID, "file_Path": path, "extra_info": source.lastPathComponent,
                                "metetype": type, "type": 0, "duration": micros(media.duration),
                                "width": media.canvas.width, "height": media.canvas.height,
                                "import_time": now / 1_000_000, "create_time": now / 1_000_000,
                                "roughcut_time_range": ["start": -1, "duration": -1],
                                "sub_time_range": ["start": -1, "duration": -1]])
            }
            let key = id()
            var entry: Object = ["id": key, "local_material_id": file.localID, "path": file.path,
                                 "duration": micros(media.start + media.duration), "material_name": source.lastPathComponent,
                                 "name": source.lastPathComponent]
            if audio {
                entry["type"] = media.kind == .video ? "extract_music" : "music"
                entry["category_name"] = "local"
                audioIDs[media.id] = key
                materials["audios", default: []].append(entry)
            } else {
                entry["type"] = type
                entry["has_audio"] = media.hasAudio
                entry["width"] = media.canvas.width; entry["height"] = media.canvas.height
                entry["crop"] = ["upper_left_x": 0, "upper_left_y": 0, "upper_right_x": 1, "upper_right_y": 0,
                                 "lower_left_x": 0, "lower_left_y": 1, "lower_right_x": 1, "lower_right_y": 1]
                entry["crop_ratio"] = "free"; entry["crop_scale"] = 1
                visualIDs[media.id] = key
                materials["videos", default: []].append(entry)
            }
            return key
        }

        for media in timeline.originals {
            try Task.checkCancellation()
            _ = try fileMaterial(media, audio: false)
        }

        func rectangleMaterial(_ dimensions: [String: Double]) -> String {
            let key = id()
            var config: Object = dimensions
            config.merge(["aspectRatio": 1, "feather": 0, "rotation": 0, "roundCorner": 0, "invert": false]) { _, new in new }
            var mask: Object = ["id": key, "name": "矩形", "type": "mask", "platform": "all",
                                "resource_type": "rectangle", "resource_id": "6791700809454195207", "config": config]
            materials["masks", default: []].append(mask)
            config["expansion"] = 0
            mask["config"] = config
            mask["category"] = "video"
            mask["category_id"] = "jichu"
            mask["category_name"] = "基础"
            mask["is_old_version"] = false
            materials["common_mask", default: []].append(mask)
            return key
        }

        var subtitleTasks: [Object] = []
        func textMaterial(_ style: TextStyle, task: String?) throws -> String {
            let key = id()
            let size = Double(style.fontSize) * 100 / Double(timeline.canvas.height)
            let run: Object = ["range": [0, style.content.utf16.count], "size": size, "bold": style.bold && style.boldStrength > 0,
                               "fill": ["alpha": 1, "content": ["render_type": "solid", "solid": ["color": [1, 1, 1]]]]]
            let content = try json(["text": style.content, "styles": [run]])
            var material: Object = ["id": key, "type": "text", "content": String(decoding: content, as: UTF8.self),
                "alignment": 1, "font_size": size, "text_color": "#FFFFFF", "font_name": style.fontFamily,
                "text_alpha": 1, "line_spacing": 0, "letter_spacing": 0, "has_shadow": style.shadow,
                "shadow_alpha": style.shadowStrength / 100, "shadow_color": "#000000", "shadow_distance": 3]
            if let task, style.isSpeechCaption {
                material["type"] = "subtitle"
                material["recognize_task_id"] = task
                material["recognize_text"] = style.content
                material["group_id"] = task
                material["add_type"] = 1
            }
            materials["texts", default: []].append(material)
            return key
        }

        func geometry(_ clip: Clip, at tick: Int64) -> Object {
            let t = clip.textStyle?.transform, v = clip.videoAdjustments
            let p = v?.position.value(at: tick)
            let opacity = clip.textStyle?.opacity ?? v?.opacityPercent(at: tick) ?? 100
            return ["alpha": opacity / 100, "rotation": v?.rotation.value(at: tick) ?? 0,
                    "flip": ["horizontal": false, "vertical": false],
                    "scale": ["x": (t?.scale ?? v?.width.value(at: tick) ?? 100) / 100,
                              "y": (t?.scale ?? v?.height.value(at: tick) ?? 100) / 100],
                    "transform": ["x": 2 * (t?.x ?? p?.x ?? 0) / Double(timeline.canvas.width),
                                  "y": -2 * (t?.y ?? p?.y ?? 0) / Double(timeline.canvas.height)]]
        }

        var tracks: [Object] = []
        for (layer, lane) in (timeline.picture + timeline.sound).enumerated() {
            var segments: [Object] = []
            let audio = lane.kind == .audio
            let type = audio ? "audio" : (lane.kind == .text ? "text" : "video")
            var subtitleTask: String?
            if type == "text", lane.items.contains(where: { $0.clip.textStyle?.isSpeechCaption == true }) {
                let task = id()
                subtitleTasks.append(["id": task, "type": 10, "language": "zh", "content": "", "is_local_asr": false])
                subtitleTask = task
            }
            for item in lane.items {
                try Task.checkCancellation()
                let clip = item.clip
                let key = try item.media.kind == .text ? textMaterial(clip.textStyle ?? TextStyle(), task: subtitleTask) : fileMaterial(item.media, audio: audio)
                let maskID = audio ? nil : clip.videoAdjustments?.nativeRectangle(media: item.media, canvas: timeline.canvas).map(rectangleMaterial)
                for piece in clip.timeMap.segments {
                    let speed = Double(piece.sourceEnd - piece.sourceStart) / Double(piece.end - piece.start)
                    let speedID = id()
                    materials["speeds", default: []].append(["id": speedID, "type": "speed", "mode": 0, "speed": speed, "curve_speed": NSNull()])
                    let sourceStart = item.media.kind == .image ? 0 : clip.start + piece.sourceStart
                    var segment: Object = ["id": id(), "material_id": key, "extra_material_refs": [speedID] + (maskID.map { [$0] } ?? []),
                        "target_timerange": range(item.position + piece.start, item.position + piece.end),
                        "source_timerange": range(sourceStart, sourceStart + piece.sourceEnd - piece.sourceStart),
                        "render_index": layer, "track_render_index": layer, "common_keyframes": [], "keyframe_refs": [],
                        "speed": speed, "volume": audio ? (clip.audio?.level(at: piece.start) ?? 1) : 0,
                        "visible": !lane.isTextBackup, "reverse": false, "enable_adjust": true, "is_tone_modify": clip.changesPitch]
                    segment["clip"] = audio ? NSNull() as Any : geometry(clip, at: piece.start)
                    if type == "text" { segment["source_timerange"] = NSNull() }
                    var animations: [Object] = []
                    func animate(_ property: String, points: [Int64], value: (Int64) -> Double) {
                        guard let first = points.first, points.contains(where: { value($0) != value(first) }) else { return }
                        let keys: [Object] = points.map { ["id": id(), "curveType": "Line", "time_offset": micros($0 - piece.start),
                                                          "values": [value($0)], "left_control": ["x": 0, "y": 0],
                                                          "right_control": ["x": 0, "y": 0], "graphID": ""] }
                        animations.append(["id": id(), "property_type": property, "material_id": "", "keyframe_list": keys])
                    }
                    if audio, let settings = clip.audio {
                        let points = [piece.start] + settings.mixPoints(duration: clip.duration).filter { $0 > piece.start && $0 < piece.end } + [piece.end]
                        animate("KFTypeVolume", points: points, value: settings.level(at:))
                    } else if !audio, let v = clip.videoAdjustments {
                        let points = v.interchangeKeyTimes(in: piece.start...piece.end, frameTicks: timeline.canvas.frameTicks)
                        segment["uniform_scale"] = ["on": false, "value": 1.0]
                        animate("KFTypeScaleX", points: points) { v.width.value(at: $0) / 100 }
                        animate("KFTypeScaleY", points: points) { v.height.value(at: $0) / 100 }
                        animate("KFTypePositionX", points: points) { 2 * v.position.value(at: $0).x / Double(timeline.canvas.width) }
                        animate("KFTypePositionY", points: points) { -2 * v.position.value(at: $0).y / Double(timeline.canvas.height) }
                        animate("KFTypeRotation", points: points) { v.rotation.value(at: $0) }
                        animate("KFTypeAlpha", points: points) { v.opacityPercent(at: $0) / 100 }
                    }
                    segment["common_keyframes"] = animations
                    segments.append(segment)
                }
            }
            tracks.append(["id": id(), "type": type, "attribute": lane.isTextBackup ? 1 : 0,
                           "flag": subtitleTask == nil ? 0 : 1, "is_default_name": !lane.isTextBackup,
                           "name": lane.isTextBackup ? "可编辑文字备份" : "", "segments": segments])
        }
        let platform: Object = ["app_id": 3704, "app_source": "lv", "os": "mac", "app_version": "5.9.0"]
        let document: Object = ["id": projectID, "name": name, "version": 360000, "new_version": "110.0.0",
            "duration": micros(timeline.duration), "fps": timeline.canvas.frameRate, "tracks": tracks, "materials": materials,
            "config": ["maintrack_adsorb": false, "video_mute": false, "subtitle_taskinfo": subtitleTasks], "color_space": 0,
            "canvas_config": ["ratio": "original", "width": timeline.canvas.width, "height": timeline.canvas.height],
            "free_render_index_mode_on": true, "render_index_track_mode_on": true, "keyframes": [:], "relationships": [],
            "platform": platform, "last_modified_platform": platform, "create_time": now, "update_time": now]
        let meta: Object = ["draft_id": projectID, "draft_name": destination.lastPathComponent, "draft_fold_path": destination.path,
            "draft_root_path": destination.deletingLastPathComponent().path, "draft_materials": [["type": 0,"value": imports]],
            "draft_cover": "", "tm_duration": micros(timeline.duration), "tm_draft_create": now, "tm_draft_modified": now,
            "tm_draft_removed": 0, "draft_type": "", "draft_is_invisible": false]
        let content = try json(document)
        try content.write(to: staging.appendingPathComponent("draft_info.json"))
        try content.write(to: staging.appendingPathComponent("draft_content.json"))
        try json(meta).write(to: staging.appendingPathComponent("draft_meta_info.json"))
    }
}
