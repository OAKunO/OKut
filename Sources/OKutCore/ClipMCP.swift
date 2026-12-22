import CoreFoundation
import Foundation

package struct MCPToolError: LocalizedError {
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

package struct MCPFields {
    package let values: [String: Any]
    package init(_ values: [String: Any]) { self.values = values }

    package func only(_ keys: String...) throws {
        if let unknown = Set(values.keys).subtracting(keys).sorted().first {
            throw MCPToolError("未知参数 \(unknown)。")
        }
    }

    package func string(_ key: String, required: Bool = false) throws -> String? {
        guard let value = values[key] else {
            if required { throw MCPToolError("缺少 \(key)。") }
            return nil
        }
        guard let text = value as? String else { throw MCPToolError("\(key) 必须是字符串。") }
        return text
    }

    package func uuid(_ key: String, required: Bool = false) throws -> UUID? {
        guard let text = try string(key, required: required) else { return nil }
        guard let id = UUID(uuidString: text) else { throw MCPToolError("\(key) 必须是 UUID。") }
        return id
    }

    package func flag(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw MCPToolError("\(key) 必须是布尔值。")
        }
        return number.boolValue
    }

    package func number(_ key: String, in range: ClosedRange<Double>) throws -> Double? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              range.contains(number.doubleValue) else {
            throw MCPToolError("\(key) 必须在 \(range.lowerBound) 至 \(range.upperBound) 之间。")
        }
        return number.doubleValue
    }

    package func integer(_ key: String, in range: ClosedRange<Int64> = 0...100_000_000) throws -> Int64? {
        guard let number = try number(key, in: Double(range.lowerBound)...Double(range.upperBound)) else { return nil }
        guard let value = Int64(exactly: number) else { throw MCPToolError("\(key) 必须是整数。") }
        return value
    }

    package func fields(_ key: String) throws -> MCPFields? {
        guard let value = values[key] else { return nil }
        guard let fields = value as? [String: Any] else { throw MCPToolError("\(key) 必须是对象。") }
        return MCPFields(fields)
    }
}

extension Draft {
    package mutating func setMCPClipProperties(_ id: UUID, fields: MCPFields, localTime: Int64) throws {
        try fields.only("video", "perspective", "color", "mask", "chroma", "text", "audio", "speed", "syncSpeechCaptions")
        guard fields.values.keys.contains(where: { $0 != "syncSpeechCaptions" }) else {
            throw MCPToolError("请指定要修改的属性。")
        }
        guard let track = track(for: id), let item = track.placements.first(where: { $0.id == id }),
              0 <= localTime, localTime < item.clip.duration else { throw MCPToolError("找不到片段或帧号超出片段。") }
        if let text = try fields.fields("text") {
            guard var style = item.clip.textStyle else { throw MCPToolError("该片段没有文本属性。") }
            try text.apply(to: &style)
            let updated = style
            let sync = try fields.flag("syncSpeechCaptions") ?? false
            _ = editText(id, syncingSpeechCaptions: sync) { $0 = updated }
        }
        let video = try fields.fields("video")
        let perspective = try fields.fields("perspective")
        let color = try fields.fields("color")
        let mask = try fields.fields("mask")
        let chroma = try fields.fields("chroma")
        if video != nil || perspective != nil || mask != nil || chroma != nil || color != nil {
            guard track.kind == .video, let asset = media.first(where: { $0.id == item.clip.mediaID }) else {
                throw MCPToolError("该片段没有画面属性。")
            }
            var settings = item.clip.videoAdjustments ?? VideoAdjustments()
            try video?.apply(to: &settings, at: localTime, canvas: renderCanvas, source: asset.canvas)
            try perspective?.applyPerspective(to: &settings, at: localTime, canvas: renderCanvas, source: asset.canvas)
            try mask?.applyMask(to: &settings, canvas: renderCanvas, source: asset.canvas)
            try chroma?.applyChroma(to: &settings)
            try color?.applyColor(to: &settings.grade, at: localTime)
            let updated = settings
            _ = editVideo(id) { $0 = updated }
        }
        if let audio = try fields.fields("audio") {
            guard track.isAudio else { throw MCPToolError("请选择时间线上的音频片段。") }
            try audio.only("volume", "volumeDB", "fadeInFrames", "fadeOutFrames", "reset")
            let linear = try audio.number("volume", in: 0...ClipGain.maximum)
            let db = try audio.number("volumeDB", in: -.infinity...ClipGain.maximumDB)
            guard linear == nil || db == nil else { throw MCPToolError("音量请使用 volumeDB 或 volume 其中一项。") }
            let volume = db.map(ClipGain.linear(decibels:)) ?? linear
            let fadeIn = try audio.integer("fadeInFrames")
            let fadeOut = try audio.integer("fadeOutFrames")
            let reset = try audio.flag("reset") ?? false
            let step = frameGrid.frameTicks
            _ = editAudio(id) { settings in
                if reset { settings = ClipAudio() }
                if let volume { settings.volume.edit(volume, at: localTime) }
                if let fadeIn { settings.setFade(leading: true, length: fadeIn * step, within: item.clip.duration) }
                if let fadeOut { settings.setFade(leading: false, length: fadeOut * step, within: item.clip.duration) }
            }
        }
        if let speed = try fields.fields("speed") {
            try speed.only("rate", "changesPitch", "linked", "reset")
            guard media.first(where: { $0.id == item.clip.mediaID })?.kind.isStill == false else {
                throw MCPToolError("该片段不支持倍速。")
            }
            let reset = try speed.flag("reset") ?? false
            let rate = try speed.number("rate", in: ClipSpeed.range)
            let changesPitch = try speed.flag("changesPitch") ?? (reset ? false : nil)
            let sourceTime = mcpSpeedTime(item, localTime)
            let targets = try speed.flag("linked") == true ? alignedCounterparts(for: [id]).union([id]) : [id]
            for clipID in targets {
                if let changesPitch { setChangesPitch(changesPitch, for: clipID) }
                _ = editSpeed(clipID) { settings in
                    if reset { settings.rate = Keyframed(1.0) }
                    if let rate { settings.rate.edit(rate, at: sourceTime) }
                }
            }
        }
    }

    package mutating func editMCPKeyframe(_ id: UUID, property: String, time: Int64, end: Int64?,
                                          enabled: Bool?, curve: KeyframeCurve?) throws {
        guard let track = track(for: id), let item = track.placements.first(where: { $0.id == id }),
              0 <= time, time < item.clip.duration, end.map({ time < $0 && $0 < item.clip.duration }) ?? true else {
            throw MCPToolError("找不到片段或关键帧超出片段。")
        }
        var hasEndpoints = false
        func apply<Value>(_ keys: inout Keyframed<Value>, at start: Int64, through finish: Int64?) {
            if let enabled { keys.setKey(at: start, enabled: enabled) }
            if let curve, let finish, keys.segments.contains(where: { $0.start == start && $0.end == finish }) {
                hasEndpoints = true
                keys.setCurve(curve, from: start, to: finish)
            }
        }
        switch property {
        case "volume" where track.isAudio:
            _ = editAudio(id) { apply(&$0.volume, at: time, through: end) }
        case "speed" where media.first(where: { $0.id == item.clip.mediaID })?.kind.isStill == false:
            let start = mcpSpeedTime(item, time)
            let finish = end.map { mcpSpeedTime(item, $0) }
            _ = editSpeed(id) { apply(&$0.rate, at: start, through: finish) }
        case "scale", "scaleWidth", "scaleHeight", "position", "rotation", "corners", "blur", "opacity":
            guard track.kind == .video else { throw MCPToolError("请选择画面片段。") }
            _ = editVideo(id) { settings in
                switch property {
                case "scale", "scaleWidth", "scaleHeight":
                    if let curve, let end, settings.keepsAspectRatio {
                        let times = settings.linkedScaleKeyTimes
                        if let index = times.firstIndex(of: time), index + 1 < times.count, times[index + 1] == end {
                            hasEndpoints = true
                            settings.setLinkedScaleCurve(curve, on: settings.linkedScaleSegment(from: time, to: end))
                        }
                    } else {
                        if property != "scaleHeight" || settings.keepsAspectRatio { apply(&settings.width, at: time, through: end) }
                        if property != "scaleWidth" || settings.keepsAspectRatio { apply(&settings.height, at: time, through: end) }
                    }
                case "position": apply(&settings.position, at: time, through: end)
                case "rotation": apply(&settings.rotation, at: time, through: end)
                case "blur": apply(&settings.blur, at: time, through: end)
                case "opacity": apply(&settings.opacity, at: time, through: end)
                default: apply(&settings.corners, at: time, through: end)
                }
            }
        case let name where track.kind == .video && TiltAxis(rawValue: name) != nil:
            if let axis = TiltAxis(rawValue: name) {
                _ = editVideo(id) { apply(&$0.perspective[axis], at: time, through: end) }
            }
        case let name where track.kind == .video && PerspectivePin(rawValue: name) != nil:
            if let pin = PerspectivePin(rawValue: name) {
                _ = editVideo(id) { apply(&$0.perspective[pin], at: time, through: end) }
            }
        case "color" where track.kind == .video && curve == nil:
            if let enabled {
                _ = editVideo(id) { settings in
                    for p in GradeParameter.adjustments { settings.grade[p].setKey(at: time, enabled: enabled) }
                }
            }
        case let name where track.kind == .video && GradeParameter(rawValue: name) != nil:
            if let parameter = GradeParameter(rawValue: name) {
                _ = editVideo(id) { apply(&$0.grade[parameter], at: time, through: end) }
            }
        default: throw MCPToolError("该片段不支持关键帧属性 \(property)。")
        }
        if !hasEndpoints, curve != nil { throw MCPToolError("曲线需要两个相邻的关键帧。") }
    }

    private func mcpSpeedTime(_ item: PlacedClip, _ time: Int64) -> Int64 {
        let map = item.clip.timeMap
        let grid = frameGrid
        if let key = item.clip.speed?.rate.keys.first(where: {
            $0.time >= 0 && $0.time < item.clip.sourceDuration &&
                grid.nearest(to: item.position + map.timelineOffset(at: $0.time)) == item.position + time
        }) { return key.time }
        return min(item.clip.sourceDuration - 1, map.sourceOffset(at: Double(time)))
    }
}

private extension MCPFields {
    func apply(to style: inout TextStyle) throws {
        try only("content", "fontFamily", "fontSize", "shadow", "shadowStrength", "bold", "boldStrength", "x", "y", "scale", "opacity")
        if let value = try string("content") { style.content = value }
        if let value = try string("fontFamily") { style.fontFamily = value }
        if let value = try integer("fontSize", in: 6...1000) { style.fontSize = Int(value) }
        if let value = try flag("shadow") { style.shadow = value }
        if let value = try number("shadowStrength", in: TextStyle.shadowStrengthRange) { style.shadowStrength = value }
        if let value = try flag("bold") { style.bold = value }
        if let value = try number("boldStrength", in: TextStyle.boldStrengthRange) { style.boldStrength = value }
        if let value = try number("opacity", in: VideoAdjustments.opacityRange) { style.opacity = value }
        let x = try number("x", in: TextTransform.positionRange)
        let y = try number("y", in: TextTransform.positionRange)
        let scale = try number("scale", in: TextTransform.scaleRange)
        if x != nil || y != nil || scale != nil {
            style.transform = TextTransform(x: x ?? style.transform.x, y: y.map { -$0 } ?? style.transform.y,
                                            scale: scale ?? style.transform.scale)
        }
    }

    func apply(to settings: inout VideoAdjustments, at time: Int64, canvas: Canvas, source: Canvas) throws {
        try only("scaleWidth", "scaleHeight", "lockAspectRatio", "x", "y", "rotation", "radius", "blur", "opacity",
                 "topLeft", "topRight", "bottomLeft", "bottomRight", "alignment", "reset")
        if try flag("reset") == true {
            settings.resetGeometry()
            settings.blur = Keyframed(0)
            settings.opacity = Keyframed(100)
        }
        if let lock = try flag("lockAspectRatio") { settings.keepsAspectRatio = lock }
        if let value = try number("scaleWidth", in: VideoAdjustments.scaleRange) { settings.scale(width: true, to: value, at: time) }
        if let value = try number("scaleHeight", in: VideoAdjustments.scaleRange) { settings.scale(width: false, to: value, at: time) }
        let x = try number("x", in: VideoAdjustments.positionRange)
        let y = try number("y", in: VideoAdjustments.positionRange)
        if x != nil || y != nil {
            let initial = settings.position.value(at: time)
            settings.position.edit(.init(x: x ?? initial.x, y: y ?? initial.y), at: time)
        }
        if let value = try number("rotation", in: VideoAdjustments.rotationRange) { settings.rotation.edit(value, at: time) }
        if let value = try number("blur", in: VideoAdjustments.blurRange) { settings.blur.edit(value, at: time) }
        if let value = try number("opacity", in: VideoAdjustments.opacityRange) { settings.opacity.edit(value, at: time) }
        let radius = try number("radius", in: VideoAdjustments.cornerRange)
        let corners = [("topLeft", \PictureCorners.topLeft), ("topRight", \.topRight),
                       ("bottomLeft", \.bottomLeft), ("bottomRight", \.bottomRight)]
        var updated = settings.corners.value(at: time)
        for (name, property) in corners {
            if let value = try number(name, in: VideoAdjustments.cornerRange) ?? radius {
                updated[keyPath: property] = value
            }
        }
        if radius != nil || corners.contains(where: { values[$0.0] != nil }) { settings.corners.edit(updated, at: time) }
        if let alignment = try string("alignment") {
            let options: [String: PictureAlignment] = ["left": .left, "centerX": .center, "right": .right,
                                                        "top": .top, "centerY": .middle, "bottom": .bottom]
            guard let anchor = options[alignment] else { throw MCPToolError("无法识别对齐方式。") }
            let target = anchor.position(for: settings.sample(at: time),
                source: CGSize(width: source.width, height: source.height),
                canvas: CGSize(width: canvas.width, height: canvas.height))
            settings.position.edit(target, at: time)
        }
    }

    func applyPerspective(to settings: inout VideoAdjustments, at time: Int64, canvas: Canvas, source: Canvas) throws {
        try only("tiltHorizontal", "tiltVertical", "pinTopLeft", "pinTopRight", "pinBottomLeft", "pinBottomRight", "reset")
        if try flag("reset") == true { settings.perspective = PicturePerspective() }
        for axis in TiltAxis.allCases {
            if let angle = try number(axis.rawValue, in: PicturePerspective.angleRange) {
                settings.perspective[axis].edit(angle, at: time)
            }
        }
        let geometry = settings.perspectiveGeometry(at: time, source: CGSize(width: source.width, height: source.height),
                                                   canvas: CGSize(width: canvas.width, height: canvas.height))
        for pin in PerspectivePin.allCases {
            guard let pair = try fields(pin.rawValue) else { continue }
            try pair.only("x", "y")
            let x = try pair.number("x", in: VideoAdjustments.positionRange)
            let y = try pair.number("y", in: VideoAdjustments.positionRange)
            guard x != nil || y != nil else { throw MCPToolError("角点至少需要一个坐标。") }
            let current = geometry.point(pin, offset: settings.perspective[pin].value(at: time))
            let target = CGPoint(x: x ?? current.x, y: y ?? current.y)
            settings.perspective[pin].edit(geometry.offset(pin, for: target), at: time)
        }
    }

    func applyMask(to settings: inout VideoAdjustments, canvas: Canvas, source: Canvas) throws {
        try only("shape", "enabled", "x", "y", "width", "height", "rotation", "feather", "inverted", "text", "reset")
        if try flag("enabled") == false { settings.mask = nil; return }
        let shapeName = try string("shape")
        if let shapeName, VideoMaskSettings.Shape(rawValue: shapeName) == nil { throw MCPToolError("无法识别蒙版类型。") }
        let shape = shapeName.flatMap(VideoMaskSettings.Shape.init(rawValue:)) ?? settings.mask?.shape
        guard let shape else { throw MCPToolError("请指定蒙版类型。") }
        let reset = try flag("reset") ?? false
        var mask = VideoMaskSettings(shape: shape)
        if !reset, let current = settings.mask, current.shape == shape { mask = current }
        let x = try number("x", in: VideoMaskSettings.positionRange)
        let y = try number("y", in: VideoMaskSettings.positionRange)
        if x != nil || y != nil {
            let reference = VideoMaskSettings.referenceSize(source: CGSize(width: source.width, height: source.height),
                                                            canvas: CGSize(width: canvas.width, height: canvas.height))
            let current = mask.position(in: reference)
            mask.setPosition(.init(x: x ?? current.x, y: y ?? current.y))
        }
        if let value = try number("width", in: VideoMaskSettings.sizeRange) { mask.width = value }
        if let value = try number("height", in: VideoMaskSettings.sizeRange) { mask.height = value }
        if let value = try number("rotation", in: VideoMaskSettings.rotationRange) { mask.rotation = value }
        if let value = try number("feather", in: VideoMaskSettings.featherRange) { mask.feather = value }
        if let value = try flag("inverted") { mask.inverted = value }
        if let value = try string("text") { mask.text = value }
        settings.mask = mask
    }

    func applyColor(to grade: inout ColorGrade, at time: Int64) throws {
        let parameters = Set(GradeParameter.allCases.map(\.rawValue))
        if let name = Set(values.keys).subtracting(parameters).subtracting(["reset", "enabled", "removeLUT"]).sorted().first {
            throw MCPToolError("未知调色参数 \(name)。")
        }
        if try flag("reset") == true { grade = ColorGrade() }
        if try flag("removeLUT") == true { grade.removeLUT() }
        if let enabled = try flag("enabled") { grade.enabled = enabled }
        for p in GradeParameter.allCases {
            if let value = try number(p.rawValue, in: p.range) { grade[p].edit(value, at: time) }
        }
    }

    func applyChroma(to settings: inout VideoAdjustments) throws {
        try only("enabled", "red", "green", "blue", "tolerance", "feather", "reset")
        var key = try flag("reset") == true ? ChromaKeySettings() : settings.chromaKey ?? ChromaKeySettings()
        if let value = try flag("enabled") { key.enabled = value }
        if let value = try number("red", in: 0...1) { key.color.red = value }
        if let value = try number("green", in: 0...1) { key.color.green = value }
        if let value = try number("blue", in: 0...1) { key.color.blue = value }
        if let value = try number("tolerance", in: 0...0.45) { key.tolerance = value }
        if let value = try number("feather", in: 0...0.30) { key.feather = value }
        settings.chromaKey = key == ChromaKeySettings() ? nil : key
    }
}

extension Draft {
    package func mcpCaptionTiming(in range: Range<Int64>, query: String?) -> [[String: Any]] {
        let step = frameGrid.frameTicks
        func throughFrame(_ tick: Int64) -> Int64 {
            tick >= 0 ? frameGrid.atOrAfter(tick) / step : -((-tick) / step)
        }
        func firstFrame(_ tick: Int64) -> Int64 {
            tick >= 0 ? tick / step : -((-tick + step - 1) / step)
        }

        return tracks.filter { $0.kind == .text }.flatMap { lane in
            lane.placements.compactMap { item -> [String: Any]? in
                guard let style = item.clip.textStyle, let timing = style.captionTiming,
                      (item.position..<item.end).overlaps(range),
                      query.map({ style.content.localizedStandardContains($0) || timing.text.localizedStandardContains($0) }) ?? true else {
                    return nil
                }
                let characters = Array(timing.text)
                let units: [[String: Any]] = timing.units.enumerated().map { index, unit in
                    let start = item.position + unit.start, end = item.position + unit.end
                    var word: [String: Any] = [
                        "text": timing.displayText(at: index, characters: characters),
                        "characterOffset": unit.characterOffset, "startTicks": start, "endTicks": end,
                        "startFrame": firstFrame(start), "endFrameExclusive": throughFrame(end),
                        "sourceStartTicks": unit.sourceStart, "sourceEndTicks": unit.sourceEnd
                    ]
                    word["spoken"] = unit.spoken
                    return word
                }
                var row: [String: Any] = [
                    "clipId": item.id.uuidString, "trackId": lane.id.uuidString,
                    "content": style.content, "timingText": timing.text, "timingMatchesContent": style.content == timing.text,
                    "startTicks": item.position, "endTicks": item.end, "startFrame": firstFrame(item.position),
                    "endFrameExclusive": throughFrame(item.end), "estimated": timing.estimated ?? true,
                    "sourceClock": timing.audioMediaID == nil ? "originalMix" : "media",
                    "units": units
                ]
                row["sourceClipId"] = timing.audioClipID?.uuidString
                row["sourceMediaId"] = timing.audioMediaID?.uuidString
                return row
            }
        }
    }
}
