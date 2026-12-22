import Foundation

enum FCPXMLProject {
    private static func element(_ name: String, _ attributes: [String: String] = [:]) -> XMLElement {
        let node = XMLElement(name: name)
        node.setAttributesWith(attributes)
        return node
    }

    private static func time(_ ticks: Int64) -> String {
        let scale = Int64(EditTime.scale)
        if ticks % scale == 0 { return "\(ticks / scale)/1s" }
        var a = scale, b = abs(ticks % scale)
        while b != 0 { (a, b) = (b, a % b) }
        return "\(ticks / a)/\(scale / a)s"
    }

    static func data(_ timeline: EditingTimeline, name: String, mediaURLs: [UUID: URL] = [:]) throws -> Data {
        let root = element("fcpxml", ["version": "1.9"])
        let resources = element("resources")
        root.addChild(resources)
        var formats: [String: String] = [:]
        func format(_ canvas: Canvas) -> String {
            let key = "\(canvas.width)x\(canvas.height)/\(canvas.frameTicks)"
            if let cached = formats[key] { return cached }
            let id = "format\(formats.count + 1)"
            formats[key] = id
            resources.addChild(element("format", ["id": id, "width": String(canvas.width), "height": String(canvas.height),
                "frameDuration": time(canvas.frameTicks), "colorSpace": "1-1-1 (Rec. 709)"]))
            return id
        }
        let sequence = element("sequence", ["format": format(timeline.canvas), "duration": time(timeline.duration),
                                             "tcStart": time(0), "tcFormat": "NDF", "audioRate": "48k"])
        let library = element("library"), event = element("event", ["name": name]), project = element("project", ["name": name])
        let spine = element("spine")
        root.addChild(library); library.addChild(event); event.addChild(project); project.addChild(sequence); sequence.addChild(spine)
        var assetIDs: [UUID: String] = [:]
        var hasTitle = false
        func resource(_ media: Media, url: URL) -> String {
            if let id = assetIDs[media.id] { return id }
            let url = mediaURLs[media.id] ?? url
            let id = "asset\(assetIDs.count + 1)"
            assetIDs[media.id] = id
            var properties = ["id": id, "name": url.lastPathComponent, "start": time(media.start),
                              "duration": time(media.kind == .image ? 0 : media.duration),
                              "hasVideo": media.kind == .audio ? "0" : "1", "hasAudio": media.hasAudio ? "1" : "0"]
            if media.kind != .audio { properties["format"] = format(media.canvas) }
            let asset = element("asset", properties)
            asset.addChild(element("media-rep", ["kind": "original-media", "src": url.absoluteString]))
            resources.addChild(asset)
            return id
        }
        func transform(x: Double, y: Double, width: Double, height: Double, rotation: Double) -> XMLElement {
            let unit = 100 / Double(timeline.canvas.height)
            return element("adjust-transform", ["position": "\(x * unit) \(-y * unit)",
                "scale": "\(width / 100) \(height / 100)", "rotation": String(-rotation)])
        }
        func localStart(_ item: EditingTimeline.Item) -> Int64 {
            item.media.kind == .text || item.media.kind == .image ? 0 : item.clip.start
        }
        func makeClip(_ item: EditingTimeline.Item, kind: TimelineTrack.Kind, offset: Int64, lane: Int) -> XMLElement {
            let clip = item.clip
            var attrs = ["name": item.name, "offset": time(offset), "start": time(localStart(item)), "duration": time(clip.duration)]
            if lane != 0 { attrs["lane"] = String(lane) }
            if item.media.kind == .text {
                let style = clip.textStyle ?? TextStyle()
                if !hasTitle {
                    resources.addChild(element("effect", ["id": "basicTitle", "name": "Basic Title",
                        "uid": ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"]))
                    hasTitle = true
                }
                attrs["ref"] = "basicTitle"
                let title = element("title", attrs)
                let styleID = "ts" + clip.id.uuidString
                let text = element("text"), span = element("text-style", ["ref": styleID])
                span.stringValue = style.content
                text.addChild(span); title.addChild(text)
                let def = element("text-style-def", ["id": styleID])
                var values = ["font": style.fontFamily.isEmpty ? "PingFang SC" : style.fontFamily,
                              "fontSize": String(style.fontSize), "alignment": "center", "fontColor": "1 1 1 1"]
                if style.bold && style.boldStrength > 0 { values["bold"] = "1" }
                if style.shadow && style.shadowStrength > 0 { values["shadowColor"] = "0 0 0 0.75"; values["shadowOffset"] = "2 -2" }
                def.addChild(element("text-style", values)); title.addChild(def)
                let t = style.transform
                title.addChild(transform(x: t.x, y: t.y, width: t.scale, height: t.scale, rotation: 0))
                if style.opacity < 100 {
                    title.addChild(element("adjust-blend", ["amount": String(style.opacity / 100)]))
                }
                return title
            }
            // EditingTimeline has already checked the URL of every file-backed item.
            let ref = resource(item.media, url: item.media.url!)
            // A clip owns its timing map; an explicit media child keeps Resolve from adding the other stream.
            let node = element("clip", attrs)
            if clip.speed != nil {
                let map = element("timeMap", ["preservesPitch": clip.changesPitch ? "0" : "1"])
                map.addChild(element("timept", ["time": time(0), "value": time(0), "interp": "linear"]))
                if clip.start > 0 {
                    map.addChild(element("timept", ["time": time(clip.start), "value": time(clip.start), "interp": "linear"]))
                }
                for part in clip.timeMap.segments {
                    map.addChild(element("timept", ["time": time(clip.start + part.end), "value": time(clip.start + part.sourceEnd), "interp": "linear"]))
                }
                node.addChild(map)
            }
            if kind != .audio, let v = clip.videoAdjustments {
                let p = v.position.value(at: 0)
                let geometry = transform(x: p.x, y: p.y, width: v.width.value(at: 0), height: v.height.value(at: 0), rotation: v.rotation.value(at: 0))
                let times = v.interchangeKeyTimes(in: 0...clip.duration, frameTicks: timeline.canvas.frameTicks)
                func animate(_ channel: String, on adjustment: XMLElement, _ value: (Int64) -> String) {
                    guard let first = times.first, times.contains(where: { value($0) != value(first) }) else { return }
                    let param = element("param", ["name": channel, "value": value(first)]), animation = element("keyframeAnimation")
                    for tick in times {
                        animation.addChild(element("keyframe", ["time": time(localStart(item) + tick), "value": value(tick), "curve": "linear"]))
                    }
                    param.addChild(animation); adjustment.addChild(param)
                }
                let unit = 100 / Double(timeline.canvas.height)
                animate("position", on: geometry) { let pos = v.position.value(at: $0); return "\(pos.x * unit) \(-pos.y * unit)" }
                animate("scale", on: geometry) { "\(v.width.value(at: $0) / 100) \(v.height.value(at: $0) / 100)" }
                animate("rotation", on: geometry) { String(-v.rotation.value(at: $0)) }
                node.addChild(geometry)
                if v.changesOpacity {
                    let blend = element("adjust-blend", ["amount": String(v.opacityPercent(at: 0) / 100)])
                    animate("amount", on: blend) { String(v.opacityPercent(at: $0) / 100) }
                    node.addChild(blend)
                }
            }
            if kind == .audio, let audio = clip.audio {
                func db(_ level: Double) -> String { "\(20 * log10(max(0.00001585, level)))dB" }
                let volume = element("adjust-volume", ["amount": db(audio.level(at: 0))])
                let points = audio.mixPoints(duration: clip.duration)
                if points.contains(where: { audio.level(at: $0) != audio.level(at: 0) }) {
                    let param = element("param", ["name": "amount", "value": db(audio.level(at: 0))]), animation = element("keyframeAnimation")
                    for point in points {
                        animation.addChild(element("keyframe", ["time": time(localStart(item) + point), "value": db(audio.level(at: point)), "curve": "linear"]))
                    }
                    param.addChild(animation); volume.addChild(param)
                }
                node.addChild(volume)
            }
            let sourceStart = item.media.kind == .image ? 0 : item.media.start
            node.addChild(element(kind == .audio ? "audio" : "video", [
                "ref": ref, "offset": time(sourceStart), "start": time(sourceStart),
                "duration": time(item.media.kind == .image ? clip.duration : item.media.duration)
            ]))
            return node
        }

        // A connected clip uses its parent's local time. Keep the lowest picture lane as a
        // normal editable storyline and anchor overlays that start in empty space to a gap.
        var anchors: [(offset: Int64, localStart: Int64, node: XMLElement)] = []
        func addGap(_ start: Int64, _ end: Int64) {
            guard end > start else { return }
            let gap = element("gap", ["name": "Gap", "offset": time(start), "start": time(0), "duration": time(end - start)])
            spine.addChild(gap); anchors.append((start, 0, gap))
        }
        var cursor: Int64 = 0
        if let base = timeline.picture.first {
            for item in base.items {
                try Task.checkCancellation()
                addGap(cursor, item.position)
                let node = makeClip(item, kind: base.kind, offset: item.position, lane: 0)
                spine.addChild(node); anchors.append((item.position, localStart(item), node))
                cursor = item.end
            }
        }
        addGap(cursor, timeline.duration)
        func connect(_ track: EditingTimeline.Track, lane: Int) throws {
            var index = 0
            for item in track.items {
                try Task.checkCancellation()
                while index + 1 < anchors.count && anchors[index + 1].offset <= item.position { index += 1 }
                let anchor = anchors[index]
                let child = makeClip(item, kind: track.kind, offset: anchor.localStart + item.position - anchor.offset, lane: lane)
                if track.isTextBackup {
                    child.addAttribute(XMLNode.attribute(withName: "enabled", stringValue: "0") as! XMLNode)
                    child.attribute(forName: "name")?.stringValue = item.name + "（可编辑文字备份）"
                }
                anchor.node.addChild(child)
            }
        }
        for (i, track) in timeline.picture.dropFirst().enumerated() { try connect(track, lane: i + 1) }
        for (i, track) in timeline.sound.enumerated() { try connect(track, lane: -1 - i) }
        for media in timeline.originals {
            guard let url = media.url else { continue }
            let ref = resource(media, url: url)
            event.addChild(element("asset-clip", ["name": media.name + "（原素材）", "ref": ref,
                "start": time(media.start), "duration": time(media.duration)]))
        }
        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        let dtd = XMLDTD(); dtd.name = "fcpxml"; document.dtd = dtd
        return document.xmlData(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }
}
