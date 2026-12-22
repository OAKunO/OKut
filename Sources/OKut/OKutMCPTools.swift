import Foundation
import OKutCore

@MainActor
enum OKutMCPTools {
    static func call(_ name: String, fields supplied: MCPFields, editor: Editor,
                     deadline: ContinuousClock.Instant) async throws -> [String: Any] {
        var arguments = supplied.values
        arguments.removeValue(forKey: "expectedRevision")
        let fields = MCPFields(arguments)
        let expected = try supplied.integer("expectedRevision")
        if let expected, expected != editor.mcpRevision {
            throw MCPToolError("草稿版本已变化，请重新读取 get_project。")
        }
        if name == "get_project" {
            try fields.only()
            return try project(editor)
        }
        guard try fields.uuid("projectId", required: true) == editor.mcpProjectID, !editor.mcpClosed else {
            throw MCPToolError("当前草稿已切换，请先调用 get_project。")
        }
        switch name {
        case "resume_queued_chat":
            try fields.only("projectId", "requestId")
            guard let id = try fields.uuid("requestId", required: true) else { throw MCPToolError("缺少原请求 ID。") }
            try editor.videoChat.resumeQueuedRequest(id, in: editor)
            return ["requestId": id.uuidString]
        case "send_video_chat":
            try fields.only("projectId", "message", "provider", "model", "freshContext", "clipIds")
            let message = try fields.string("message", required: true) ?? ""
            let provider = try fields.string("provider", required: true), model = try fields.string("model", required: true)
            let selected = editor.videoChat.selectedModel
            let matches = ChatModelLibrary.shared.choices.filter { $0.profile.provider.rawValue == provider && $0.model == model }
            guard let choice = matches.first(where: { $0.id == selected.id }) ?? (matches.count == 1 ? matches.first : nil)
            else { throw MCPToolError("请在 OKut 的视频对话中选择已配置的目标模型。") }
            var links: [ChatClipLink]?
            if let raw = fields.values["clipIds"] {
                guard let names = raw as? [String] else { throw MCPToolError("clipIds 须为片段 ID 列表。") }
                let ids = Set(names.compactMap(UUID.init(uuidString:)))
                let found = editor.draft.chatClipLinks(for: ids)
                guard ids.count == names.count, found.count == names.count else { throw MCPToolError("链接的片段已改变或不存在。") }
                links = found
            }
            let id = try editor.videoChat.submit(message, using: choice, in: editor,
                                                 freshContext: fields.flag("freshContext") ?? false, links: links)
            return ["requestId": id.uuidString, "provider": choice.profile.provider.rawValue, "model": choice.model]
        case "get_editing_guide":
            try fields.only("projectId", "skill")
            let guide = DraftGuidance(document: editor.mcpDraftURL)
            guard let handbook = guide.handbook else { throw MCPToolError("找不到 OKut 剪辑参考手册。") }
            var info = editingGuide(guide)
            info["handbook"] = try String(contentsOf: handbook, encoding: .utf8)
            if let name = try fields.string("skill") {
                guard let skill = DraftGuidance.Skill(rawValue: name), let url = guide.skill(skill) else {
                    throw MCPToolError("找不到指定的剪辑技能。")
                }
                info["skill"] = ["name": name, "path": url.path, "content": try String(contentsOf: url, encoding: .utf8)]
            }
            return info
        case "get_clip":
            try fields.only("projectId", "clipId", "frame")
            let item = try clip(fields, in: editor.draft)
            let time = (try fields.integer("frame") ?? 0) * editor.draft.frameGrid.frameTicks
            guard time < item.clip.duration else { throw MCPToolError("帧号超出片段。") }
            return try describe(item, in: editor.draft, localTime: time)
        case "list_sound_effects":
            return try soundEffects(fields, editor: editor)
        case "get_ai_segment":
            try fields.only("projectId", "segmentId")
            return try describe(segment(fields, in: editor.draft), editor: editor)
        case "codex_video_preflight":
            try fields.only("projectId")
            return try await AIVideoGeneration.codexTaskPreflight()
        case "generate_ai_video", "cancel_ai_video":
            try fields.only("projectId", "segmentId", "mode")
            let item = try segment(fields, in: editor.draft)
            if name == "cancel_ai_video" {
                editor.cancelAIVideo(item.id)
            } else {
                guard !editor.generatingAIVideos.contains(item.id), let mode = AIVideoMode(rawValue: try fields.string("mode") ?? "picture"),
                      item.startFrame != nil, item.endFrame != nil,
                      item.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    throw MCPToolError("请先填齐 AI 片段的帧范围和提示词，并确认没有正在运行的生成任务。")
                }
                editor.generateAIVideo(item.id, mode: mode)
            }
            return try describe(item, editor: editor)
        case "get_caption_timing":
            try fields.only("projectId", "startFrame", "endFrameExclusive", "query")
            let state = editor.draft
            let step = state.frameGrid.frameTicks
            let start = (try fields.integer("startFrame") ?? 0) * step
            let end = try fields.integer("endFrameExclusive").map { $0 * step } ?? state.duration
            guard start <= end else { throw MCPToolError("字幕查询帧范围无效。") }
            return ["revision": editor.mcpRevision,
                    "captions": try state.mcpCaptionTiming(in: start..<end, query: fields.string("query"))]
        case "seek_timeline":
            try fields.only("projectId", "frame")
            let state = editor.draft
            let target = try frame(fields, "frame", step: state.frameGrid.frameTicks)
            guard target <= state.frameGrid.atOrAfter(state.duration) else { throw MCPToolError("帧号超出当前草稿。") }
            editor.scrubTimeline(to: target)
            return ["revision": editor.mcpRevision, "frame": target / state.frameGrid.frameTicks, "ticks": target,
                    "videoReady": editor.previewReady]
        case "recording_permissions":
            try fields.only("projectId")
            return ScreenRecordingTasks.permissions()
        case "codex_recording_preflight":
            try fields.only("projectId", "requiresInput")
            return try await editor.codexRecordingJobs.preflight(requiresInput: fields.flag("requiresInput") ?? false)
        case "list_codex_recording_windows":
            try fields.only("projectId")
            return try await editor.codexRecordingJobs.windows()
        case "preview_codex_recording_window":
            return try await editor.codexRecordingJobs.preview(fields)
        case "start_codex_recording":
            guard !editor.recordingTasks.isRunning else { throw MCPToolError("当前已有本机录制任务。") }
            return try editor.codexRecordingJobs.start(fields, directory: editor.mcpRecordingDirectory,
                                                       canvas: editor.draft.renderCanvas, document: editor.mcpDraftURL)
        case "get_codex_recording", "cancel_codex_recording":
            try fields.only("projectId", "jobId")
            guard let id = try fields.uuid("jobId", required: true) else { throw MCPToolError("缺少 jobId。") }
            return try editor.codexRecordingJobs.status(id, in: editor.mcpRecordingDirectory, cancel: name == "cancel_codex_recording")
        case "list_recording_windows":
            try fields.only("projectId")
            return ["windows": try await ScreenRecordingTasks.windows()]
        case "preview_recording_window":
            try fields.only("projectId", "windowId", "bundleId", "windowTitle")
            return try await ScreenRecordingTasks.preview(fields)
        case "start_recording_task":
            guard !editor.codexRecordingJobs.isRunning else { throw MCPToolError("当前已有后台 Codex 实录任务。") }
            try fields.only("projectId", "windowId", "bundleId", "windowTitle", "pageURL", "launchApplication",
                            "description", "durationSeconds", "maximumWidth", "showCursor", "includeAudio", "actions")
            return try editor.recordingTasks.start(fields, directory: editor.mcpRecordingDirectory,
                                                   canvas: editor.draft.renderCanvas)
        case "get_recording_task", "stop_recording_task":
            try fields.only("projectId", "jobId")
            guard let id = try fields.uuid("jobId", required: true) else { throw MCPToolError("缺少 jobId。") }
            return try editor.recordingTasks.status(id, stop: name == "stop_recording_task")
        case "undo":
            try fields.only("projectId")
            guard editor.canUndo else { throw MCPToolError("没有可撤销的操作。") }
            editor.undo()
            return try project(editor)
        case "batch_edit":
            try fields.only("projectId", "operations")
            guard let operations = fields.values["operations"] as? [[String: Any]], (1...100).contains(operations.count) else {
                throw MCPToolError("operations 必须包含 1 至 100 项编辑。")
            }
            return try await transact(operations, editor: editor, deadline: deadline)
        default:
            let output = try await transact([["name": name, "arguments": fields.values]], editor: editor, deadline: deadline)
            guard var result = (output["results"] as? [[String: Any]])?.first else { return output }
            result["revision"] = editor.mcpRevision
            return result
        }
    }

    private static func transact(_ operations: [[String: Any]], editor: Editor,
                                 deadline: ContinuousClock.Instant) async throws -> [String: Any] {
        let revision = editor.mcpRevision
        var draft = editor.draft
        var results: [[String: Any]] = []
        for (index, operation) in operations.enumerated() {
            do {
                try MCPFields(operation).only("name", "arguments")
                guard let name = operation["name"] as? String,
                      let values = operation["arguments"] as? [String: Any] else {
                    throw MCPToolError("每项需要 name 和 arguments。")
                }
                let fields = MCPFields(values)
                if let id = try fields.uuid("projectId"), id != editor.mcpProjectID {
                    throw MCPToolError("批次中的 projectId 与当前草稿不一致。")
                }
                let asset = try await prepareAsset(name, fields: fields, in: draft, deadline: deadline)
                if name == "separate_ai_sound" {
                    try fields.only("projectId", "clipId", "picturePath", "cues")
                    let item = try clip(fields, in: draft)
                    let root = DraftStore(url: editor.mcpDraftURL).generatedMediaDirectory.resolvingSymlinksInPath().standardizedFileURL
                    func file(_ path: String?) throws -> URL {
                        guard let path, path.hasPrefix("/") else { throw MCPToolError("请提供草稿 AI 视频目录内的文件。") }
                        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
                        guard url.path.hasPrefix(root.path + "/") else { throw MCPToolError("文件须在当前草稿的 AI 视频目录中。") }
                        return url
                    }
                    let url = try file(fields.string("picturePath", required: true))
                    let picture = try await MCPMediaAccess.inspect(url, as: .video, reusing: [], deadline: deadline)
                    guard let entries = fields.values["cues"] as? [[String: Any]], (1...512).contains(entries.count) else {
                        throw MCPToolError("请提供这个素材的独立音效及其帧位。")
                    }
                    var cues: [GeneratedSoundCue] = []
                    for entry in entries {
                        let cue = MCPFields(entry)
                        try cue.only("frame", "path")
                        guard let frame = try cue.integer("frame"), (0...100_000_000).contains(frame) else { throw MCPToolError("音效帧位无效。") }
                        let sound = try await MCPMediaAccess.inspect(file(cue.string("path", required: true)), as: .audio, reusing: [], deadline: deadline)
                        cues.append(GeneratedSoundCue(offsetTicks: frame * picture.canvas.frameTicks, asset: sound))
                    }
                    try draft.separateAISound(for: item.id, picture: picture, cues: cues)
                    results.append(["clipId": item.id.uuidString, "soundCount": cues.count])
                } else if name == "import_clip_lut" {
                    try fields.only("projectId", "clipId", "path")
                    let item = try clip(fields, in: draft)
                    guard draft.track(for: item.id)?.kind == .video else { throw MCPToolError("请选择画面片段。") }
                    guard let path = try fields.string("path", required: true), path.hasPrefix("/") else {
                        throw MCPToolError("请提供本地 .cube 文件的绝对路径。")
                    }
                    let lut = try await MCPMediaAccess.readLUT(URL(fileURLWithPath: path), deadline: deadline)
                    draft.editVideo(item.id) { $0.grade.lut = lut }
                    results.append(["clip": try describe(clip(fields, in: draft), in: draft)])
                } else {
                    results.append(try edit(name, fields: fields, draft: &draft, asset: asset, editor: editor))
                }
            } catch {
                if operations.count == 1 { throw error }
                throw MCPToolError("第 \(index + 1) 项 \(error.localizedDescription)")
            }
        }
        guard ContinuousClock.now < deadline else {
            throw MCPToolError("这条 MCP 请求已过期，编辑尚未提交。")
        }
        guard revision == editor.mcpRevision, !editor.mcpClosed else {
            throw MCPToolError("操作期间草稿已修改或关闭，请重新读取。")
        }
        try editor.commitTimelineEdit(draft)
        return ["revision": editor.mcpRevision, "results": results]
    }

    private static func prepareAsset(_ name: String, fields: MCPFields, in draft: Draft,
                                     deadline: ContinuousClock.Instant) async throws -> Media? {
        guard ["add_video", "add_audio", "add_image", "add_sound_effect"].contains(name) else { return nil }
        let soundEffect = name == "add_sound_effect"
        let kind: Media.Kind = name == "add_video" ? .video : name == "add_image" ? .image : .audio
        let asset: Media
        if let id = try fields.uuid("mediaId", required: soundEffect) {
            guard fields.values["path"] == nil else { throw MCPToolError("请选择 mediaId 或 path。") }
            if soundEffect && !draft.soundEffectIDs.contains(id) {
                throw MCPToolError("找不到已导入的音效，请先调用 list_sound_effects。")
            }
            guard let source = draft.media.first(where: { $0.id == id }), let url = source.url else {
                throw MCPToolError("找不到可读取的素材。")
            }
            asset = try await MCPMediaAccess.inspect(url, as: kind, existing: source, reusing: [], deadline: deadline)
        } else {
            guard let path = try fields.string("path", required: true), path.hasPrefix("/") else {
                throw MCPToolError("请提供本地素材的绝对路径。")
            }
            let url = URL(fileURLWithPath: path)
            asset = try await MCPMediaAccess.inspect(url, as: kind, reusing: draft.media.filter { $0.aiSegmentNumber == nil },
                                                    deadline: deadline)
        }
        guard asset.kind == kind else { throw MCPToolError("素材类型与工具不匹配。") }
        return asset
    }

    private static func edit(_ name: String, fields: MCPFields, draft: inout Draft,
                             asset: Media?, editor: Editor) throws -> [String: Any] {
        let grid = draft.frameGrid
        let step = grid.frameTicks
        var clipID: UUID?
        var aiID: UUID?
        var result: [String: Any] = [:]
        switch name {
        case "add_video", "add_audio", "add_image":
            try fields.only("projectId", "segmentId", "startFrame", "offsetFrames", "durationFrames", "sourceStartFrame",
                            "sourceInFrame", "sourceOutFrameExclusive", "trackId", "aboveTrackId", "path", "mediaId",
                            "includeAudio", "properties")
            guard let asset else { throw MCPToolError("找不到素材。") }
            let item = try insert(asset, fields: fields, draft: &draft)
            if let properties = try fields.fields("properties") {
                try draft.setMCPClipProperties(item.id, fields: properties, localTime: 0)
            }
            clipID = item.id
        case "add_sound_effect":
            try fields.only("projectId", "mediaId", "startFrame", "durationFrames", "sourceStartFrame",
                            "trackId", "aboveTrackId", "properties")
            _ = try frame(fields, "startFrame", step: step)
            guard let asset else { throw MCPToolError("找不到音效素材。") }
            let item = try insert(asset, fields: fields, draft: &draft, soundEffect: true)
            if let properties = try fields.fields("properties") {
                try draft.setMCPClipProperties(item.id, fields: properties, localTime: 0)
            }
            clipID = item.id
        case "duplicate_video_range":
            try fields.only("projectId", "fromTrackId", "startFrame", "endFrameExclusive", "atFrame", "aboveTrackId", "properties")
            let start = try frame(fields, "startFrame", step: step)
            let end = try frame(fields, "endFrameExclusive", step: step)
            guard start < end, let track = try fields.uuid("fromTrackId") ?? draft.tracks.first(where: \.isPrimary)?.id else {
                throw MCPToolError("请指定有效的视频轨和帧范围。")
            }
            let position = try fields.integer("atFrame").map { $0 * step } ?? start
            let clips = try draft.duplicateVisualRange(from: track, range: start..<end, at: position,
                                                       above: fields.uuid("aboveTrackId"))
            guard !clips.isEmpty else { throw MCPToolError("该范围内没有可复制的视频画面。") }
            if let properties = try fields.fields("properties") {
                for piece in clips { try draft.setMCPClipProperties(piece.id, fields: properties, localTime: 0) }
            }
            result["clips"] = try clips.map { original in
                try describe(draft.placements.first(where: { $0.id == original.id }) ?? original, in: draft)
            }
        case "add_text":
            try fields.only("projectId", "segmentId", "startFrame", "offsetFrames", "durationFrames", "trackId", "aboveTrackId", "text", "style")
            let text = try fields.string("text", required: true) ?? ""
            let length = try interval(fields, in: draft, defaultDuration: 3 * Int64(EditTime.scale)).duration
            let asset = Media(url: nil, start: 0, duration: length, canvas: draft.renderCanvas, hasAudio: false, kind: .text)
            let item = try insert(asset, fields: fields, draft: &draft)
            var style = try fields.fields("style")?.values ?? [:]
            style["content"] = text
            try draft.setMCPClipProperties(item.id, fields: MCPFields(["text": style]), localTime: 0)
            clipID = item.id
        case "create_ai_segment", "update_ai_segment":
            try fields.only("projectId", "segmentId", "title", "prompt", "startFrame", "endFrame", "clearStart", "clearEnd")
            let id = name == "create_ai_segment" ? draft.addAIVideoSegment() : try segment(fields, in: draft).id
            let item = try segment(id, in: draft)
            let start = try fields.integer("startFrame")
            let end = try fields.integer("endFrame")
            let clearStart = try fields.flag("clearStart") ?? false
            let clearEnd = try fields.flag("clearEnd") ?? false
            guard !(clearStart && start != nil), !(clearEnd && end != nil) else {
                throw MCPToolError("不能同时填写并清空同一个边界。")
            }
            try draft.setAIFrameRange(start: clearStart ? nil : start ?? item.startFrame,
                                      end: clearEnd ? nil : end ?? item.endFrame, for: id)
            if let title = try fields.string("title") { draft.setAITitle(title, for: id) }
            if let prompt = try fields.string("prompt") { draft.setAIPrompt(prompt, for: id) }
            aiID = id
        case "adopt_ai_video":
            try fields.only("projectId", "clipId", "title", "prompt")
            let item = try clip(fields, in: draft)
            try draft.adoptCodexVideo(item.id, title: fields.string("title"), prompt: fields.string("prompt"))
            aiID = item.id
        case "remove_ai_segment":
            try fields.only("projectId", "segmentId")
            let item = try segment(fields, in: draft)
            draft.removeAIVideoSegment(item.id)
            result["removedId"] = item.id.uuidString
        case "set_clip_properties":
            try fields.only("projectId", "clipId", "frame", "properties")
            let item = try clip(fields, in: draft)
            guard let properties = try fields.fields("properties") else { throw MCPToolError("缺少 properties。") }
            try draft.setMCPClipProperties(item.id, fields: properties,
                                           localTime: (try fields.integer("frame") ?? 0) * step)
            clipID = item.id
        case "set_keyframe", "set_keyframe_curve":
            try fields.only("projectId", "clipId", "property", "frame", "endFrame", "enabled", "preset", "bezier")
            let item = try clip(fields, in: draft)
            let property = try fields.string("property", required: true) ?? ""
            let start = try frame(fields, "frame", step: step)
            if name == "set_keyframe" {
                try draft.editMCPKeyframe(item.id, property: property, time: start, end: nil,
                                          enabled: try fields.flag("enabled") ?? true, curve: nil)
            } else {
                try draft.editMCPKeyframe(item.id, property: property, time: start, end: frame(fields, "endFrame", step: step),
                                          enabled: nil, curve: curve(fields))
            }
            clipID = item.id
        case "move_clip":
            try fields.only("projectId", "clipId", "startFrame", "trackId", "aboveTrackId", "linked")
            let item = try clip(fields, in: draft)
            let track = draft.track(for: item.id)!
            let start = try frame(fields, "startFrame", step: step)
            let destination = try fields.values["trackId"] == nil && fields.values["aboveTrackId"] == nil
                ? TimelineDrop.Destination.track(track.id) : dropTarget(fields, kind: track.kind, in: draft)
            if try fields.flag("linked") == true {
                let ids = draft.alignedCounterparts(for: [item.id]).union([item.id])
                if ids.count > 1 {
                    let offset = start - item.position
                    let moved = destination == .track(track.id) ? draft.editGroup(ids, anchor: item.id, offset: offset)
                        : draft.moveGroup(ids, anchor: item.id, to: destination, offset: offset)
                    guard moved else {
                        throw MCPToolError("片段无法移动到指定位置。")
                    }
                    clipID = item.id
                    break
                }
            }
            guard draft.move(item.id, to: TimelineDrop(destination: destination, position: start)) != nil else {
                throw MCPToolError("片段无法移到指定轨道。")
            }
            clipID = item.id
        case "trim_clip":
            try fields.only("projectId", "clipId", "edge", "targetFrame", "offsetFrames", "ripple", "linked")
            let item = try clip(fields, in: draft)
            let edge = try clipEdge(fields)
            let origin = edge == .leading ? item.position : item.end
            let offset = try fields.integer("offsetFrames", in: -100_000_000...100_000_000)
            guard (offset == nil) != (fields.values["targetFrame"] == nil) else {
                throw MCPToolError("请使用 targetFrame 或 offsetFrames。")
            }
            let target = try offset.map { origin + $0 * step } ?? frame(fields, "targetFrame", step: step)
            let delta = target - origin
            let linked = try fields.flag("linked") ?? false
            let ids = linked ? draft.alignedCounterparts(for: [item.id]).union([item.id]) : [item.id]
            var changed: Bool
            if try fields.flag("ripple") == true, edge == .leading ? delta < 0 : delta > 0 {
                let action: TimelineBoundaryGesture = edge == .leading
                    ? .extendHead(anchor: item.id, selected: ids, linked: linked, stopAtGap: false)
                    : .extendTail(anchor: item.id, selected: ids, linked: linked, stopAtGap: false)
                changed = draft.editBoundary(action, offset: delta)
            } else if ids.count > 1 {
                changed = draft.editGroup(ids, anchor: item.id, offset: delta, edge: edge)
            } else {
                changed = draft.trim(item.id, edge: edge, to: target) != nil
            }
            guard changed else { throw MCPToolError("无法继续修剪，请检查原素材边界和相邻片段。") }
            clipID = item.id
        case "roll_edit":
            try fields.only("projectId", "clipId", "targetFrame", "linked")
            let item = try clip(fields, in: draft)
            let offset = try frame(fields, "targetFrame", step: step) - item.position
            guard draft.editBoundary(.roll(right: item.id, linked: try fields.flag("linked") ?? false), offset: offset) else {
                throw MCPToolError("此处没有可移动的接缝，或片段已到达素材边界。")
            }
            clipID = item.id
        case "split_clip":
            try fields.only("projectId", "clipId", "frame", "linked")
            let item = try clip(fields, in: draft)
            let position = try frame(fields, "frame", step: step)
            let ids = try fields.flag("linked") == true ? draft.alignedCounterparts(for: [item.id]).union([item.id]) : [item.id]
            let tails = draft.split(at: position, only: ids)
            guard let tail = tails[item.id] else { throw MCPToolError("切点必须在片段内部。") }
            result["newClipIds"] = tails.values.map(\.uuidString).sorted()
            clipID = tail
        case "remove_clip":
            try fields.only("projectId", "clipId", "linked")
            let item = try clip(fields, in: draft)
            let ids = try fields.flag("linked") == true ? draft.alignedCounterparts(for: [item.id]).union([item.id]) : [item.id]
            guard draft.remove(ids) else { throw MCPToolError("找不到片段。") }
            result["removedIds"] = ids.map(\.uuidString).sorted()
        default: throw MCPToolError("不支持在批次中执行 \(name)。")
        }
        if let aiID { return try describe(segment(aiID, in: draft), editor: editor, draft: draft) }
        if let clipID, let item = draft.placements.first(where: { $0.id == clipID }) {
            let sampleAt = ["set_clip_properties", "set_keyframe", "set_keyframe_curve"].contains(name)
                ? (try fields.integer("frame") ?? 0) * step : 0
            result["clip"] = try describe(item, in: draft, localTime: sampleAt)
        }
        return result
    }

    private static func frame(_ fields: MCPFields, _ name: String, step: Int64) throws -> Int64 {
        guard let value = try fields.integer(name) else { throw MCPToolError("缺少 \(name)。") }
        return value * step
    }

    private static func clipEdge(_ fields: MCPFields) throws -> TimelineClipEdge {
        switch try fields.string("edge", required: true) {
        case "leading": return .leading
        case "trailing": return .trailing
        default: throw MCPToolError("edge 须为 leading 或 trailing。")
        }
    }

    private static func curve(_ fields: MCPFields) throws -> KeyframeCurve {
        let preset = try fields.string("preset"), custom = try fields.fields("bezier")
        if let preset, custom == nil, let named = KeyframePreset(rawValue: preset) { return named.curve }
        if let custom, preset == nil {
            try custom.only("x1", "y1", "x2", "y2")
            if let x1 = try custom.number("x1", in: 0...1), let y1 = try custom.number("y1", in: -4...4),
               let x2 = try custom.number("x2", in: 0...1), let y2 = try custom.number("y2", in: -4...4) {
                return KeyframeCurve(x1: x1, y1: y1, x2: x2, y2: y2)
            }
        }
        throw MCPToolError("请指定曲线预设，或提供完整的 bezier 参数。")
    }

    private static func interval(_ fields: MCPFields, in draft: Draft, defaultDuration: Int64) throws -> (start: Int64, duration: Int64, above: UUID?) {
        let step = draft.frameGrid.frameTicks
        let duration = try fields.integer("durationFrames", in: 1...100_000_000).map { $0 * step }
        if fields.values["segmentId"] != nil {
            guard fields.values["startFrame"] == nil else { throw MCPToolError("片段内放置请使用 offsetFrames。") }
            let segment = try segment(fields, in: draft)
            guard let start = segment.startFrame, let end = segment.endFrame else {
                throw MCPToolError("该 AI 片段尚未设置帧范围。")
            }
            let offset = try fields.integer("offsetFrames") ?? 0
            let available = (end - start + 1 - offset) * step
            guard available > 0, duration.map({ $0 <= available }) ?? true else { throw MCPToolError("超出 AI 片段范围。") }
            return ((start + offset) * step, duration ?? min(defaultDuration, available), draft.track(for: segment.id)?.id)
        }
        guard fields.values["offsetFrames"] == nil else { throw MCPToolError("offsetFrames 需要 segmentId。") }
        return ((try fields.integer("startFrame") ?? 0) * step, duration ?? defaultDuration, nil)
    }

    private static func insert(_ asset: Media, fields: MCPFields, draft: inout Draft, soundEffect: Bool = false) throws -> PlacedClip {
        let kind = asset.kind.trackKind
        let grid = draft.frameGrid
        let legacyIn = try fields.integer("sourceStartFrame")
        let inFrame = try fields.integer("sourceInFrame")
        let outFrame = try fields.integer("sourceOutFrameExclusive")
        guard !(legacyIn != nil && (inFrame != nil || outFrame != nil)) else {
            throw MCPToolError("源素材帧与项目帧参数不能混用。")
        }
        let offset = legacyIn.map { $0 * grid.frameTicks } ?? (inFrame ?? 0) * asset.canvas.frameTicks
        let end = outFrame.map { $0 * asset.canvas.frameTicks } ?? asset.duration
        let window = try interval(fields, in: draft, defaultDuration: end - offset)
        guard end <= asset.duration, window.duration > 0, offset + window.duration <= end else {
            throw MCPToolError("素材入点、出点或时长超出可用范围。")
        }
        let destination: TimelineDrop.Destination
        if soundEffect && fields.values["trackId"] == nil && fields.values["aboveTrackId"] == nil {
            let end = window.start + window.duration
            let lane = draft.audioTracks.first { track in
                !track.placements.isEmpty && track.placements.allSatisfy { draft.soundEffectIDs.contains($0.clip.mediaID) } &&
                    !track.placements(intersecting: window.start...end).contains { $0.position < end && $0.end > window.start }
            }
            destination = lane.map { .track($0.id) } ?? .newTrack(before: nil)
        } else {
            destination = try dropTarget(fields, kind: kind, in: draft, defaultAbove: kind == .audio ? nil : window.above)
        }
        let drop = TimelineDrop(destination: destination, position: window.start)
        guard let item = try draft.insertExcerpt(asset, sourceOffset: offset, duration: window.duration,
                                                 includeAudio: fields.flag("includeAudio") ?? true, at: drop) else {
            throw MCPToolError("无法插入片段，检查可用时长和轨道。")
        }
        if (soundEffect || window.above != nil), item.position != window.start {
            throw MCPToolError("目标轨道在指定帧范围内没有空位。")
        }
        _ = draft.restoreToLibrary([asset.id])
        return item
    }

    private static func dropTarget(_ fields: MCPFields, kind: TimelineTrack.Kind, in draft: Draft,
                                   defaultAbove: UUID? = nil) throws -> TimelineDrop.Destination {
        let track = try fields.uuid("trackId"), before = try fields.uuid("aboveTrackId")
        guard track == nil || before == nil else { throw MCPToolError("trackId 和 aboveTrackId 只能使用一个。") }
        if let track {
            guard draft.allTracks.contains(where: { $0.id == track && $0.kind == kind }) else {
                throw MCPToolError("轨道类型与片段不匹配。")
            }
            return .track(track)
        }
        let lanes = kind == .audio ? draft.audioTracks : draft.tracks
        if let before = before ?? defaultAbove ?? lanes.first?.id {
            guard lanes.contains(where: { $0.id == before }) else { throw MCPToolError("找不到目标轨道。") }
            return .newTrack(before: before)
        }
        return .newTrack(before: nil)
    }

    private static func clip(_ fields: MCPFields, in draft: Draft) throws -> PlacedClip {
        let id = try fields.uuid("clipId", required: true)
        guard let item = draft.placements.first(where: { $0.id == id }) else { throw MCPToolError("找不到片段。") }
        return item
    }

    private static func segment(_ fields: MCPFields, in draft: Draft) throws -> AIVideoSegment {
        guard let id = try fields.uuid("segmentId", required: true) else { throw MCPToolError("缺少 segmentId。") }
        return try segment(id, in: draft)
    }

    private static func segment(_ id: UUID, in draft: Draft) throws -> AIVideoSegment {
        guard let item = draft.aiVideoSegments.first(where: { $0.id == id }) else { throw MCPToolError("找不到 AI 片段。") }
        return item
    }

    private static func kindName(_ kind: TimelineTrack.Kind) -> String {
        switch kind {
        case .video: "video"
        case .audio: "audio"
        case .text: "text"
        }
    }

    private static func editingGuide(_ guide: DraftGuidance) -> [String: Any] {
        var details: [String: Any] = ["tool": "get_editing_guide",
                                      "skills": DraftGuidance.Skill.allCases.compactMap { skill in
            guide.skill(skill).map { ["name": skill.rawValue, "path": $0.path] }
        }]
        details["readmePath"] = guide.readme?.path
        details["handbookPath"] = guide.handbook?.path
        return details
    }

    private static func soundEffects(_ fields: MCPFields, editor: Editor) throws -> [String: Any] {
        try fields.only("projectId", "query", "offset", "limit")
        let query = try fields.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = Int(try fields.integer("offset") ?? 0)
        let limit = Int(try fields.integer("limit", in: 1...200) ?? 50)
        let draft = editor.draft
        let folders = draft.soundEffectFolders.sorted { $0.url.path.count > $1.url.path.count }
        let matches = draft.libraryMedia.filter { asset in
            asset.kind == .audio && draft.soundEffectIDs.contains(asset.id) &&
                (query.isEmpty || asset.name.localizedStandardContains(query) || asset.url?.path.localizedStandardContains(query) == true)
        }
        let page = matches.dropFirst(offset).prefix(limit).map { asset in
            var effect: [String: Any] = ["mediaId": asset.id.uuidString, "name": asset.name, "fileName": asset.fileName,
                                         "durationTicks": asset.duration, "durationSeconds": Double(asset.duration) / Double(EditTime.scale)]
            if let file = asset.url {
                effect["path"] = file.path
                for folder in folders {
                    guard let category = folder.category(for: file) else { continue }
                    effect["category"] = folder.categoryName(for: category)
                    break
                }
            }
            return effect
        }
        var response: [String: Any] = ["projectId": editor.mcpProjectID.uuidString, "revision": editor.mcpRevision,
                                       "total": matches.count, "offset": offset, "effects": page]
        if offset + page.count < matches.count { response["nextOffset"] = offset + page.count }
        return response
    }

    private static func project(_ editor: Editor) throws -> [String: Any] {
        let draft = editor.draft
        return ["projectId": editor.mcpProjectID.uuidString, "name": draft.name,
                "projectPath": editor.mcpDraftURL.path, "revision": editor.mcpRevision,
                "editingGuide": editingGuide(DraftGuidance(document: editor.mcpDraftURL)),
                "canvas": try json(draft.renderCanvas), "ticksPerSecond": EditTime.scale,
                "durationTicks": draft.duration, "endFrameExclusive": draft.frameGrid.atOrAfter(draft.duration) / draft.frameGrid.frameTicks,
                "frameRate": ["numerator": EditTime.scale, "denominator": draft.frameGrid.frameTicks],
                "playheadFrame": editor.timelineTime / draft.frameGrid.frameTicks,
                "selectedClipIds": editor.selectedClipIDs.map(\.uuidString).sorted(),
                "tracks": draft.allTracks.map { track in
                    ["id": track.id.uuidString, "kind": kindName(track.kind), "primary": track.isPrimary,
                     "clips": track.placements.map { summary($0, track: track, editor: editor) }] as [String: Any]
                },
                "media": draft.media.filter { $0.kind != .text }.map { asset in
                    var info: [String: Any] = ["id": asset.id.uuidString, "name": asset.name, "kind": asset.kind.rawValue,
                                              "startTicks": asset.start, "durationTicks": asset.duration,
                                              "frameTicks": asset.canvas.frameTicks, "hasAudio": asset.hasAudio]
                    info["path"] = asset.url?.path
                    return info
                },
                "aiSegments": try draft.aiVideoSegments.map { try describe($0, editor: editor) }]
    }

    private static func summary(_ item: PlacedClip, track: TimelineTrack, editor: Editor) -> [String: Any] {
        ["id": item.id.uuidString,
         "name": item.clip.textStyle?.label ?? item.clip.aiTitle ?? editor.media(for: item.clip.mediaID)?.name ?? "",
         "mediaId": item.clip.mediaID.uuidString, "trackId": track.id.uuidString, "kind": kindName(track.kind),
         "startTicks": item.position, "endTicks": item.end, "sourceStartTicks": item.clip.start,
         "sourceEndTicksExclusive": item.clip.start + item.clip.sourceDuration,
         "startFrame": item.position / editor.draft.frameGrid.frameTicks,
         "endFrameExclusive": editor.draft.frameGrid.atOrAfter(item.end) / editor.draft.frameGrid.frameTicks]
    }

    private static func describe(_ item: PlacedClip, in draft: Draft, localTime: Int64 = 0) throws -> [String: Any] {
        let track = draft.track(for: item.id)!
        let step = draft.frameGrid.frameTicks
        let clip = item.clip
        var info: [String: Any] = [
            "id": item.id.uuidString, "trackId": track.id.uuidString, "kind": kindName(track.kind),
            "mediaId": clip.mediaID.uuidString, "startFrame": item.position / step,
            "endFrameExclusive": draft.frameGrid.atOrAfter(item.end) / step,
            "sourceStartTicks": clip.start, "sourceDurationTicks": clip.sourceDuration, "durationTicks": clip.duration,
            "linkedClipIds": draft.alignedCounterparts(for: [item.id]).map(\.uuidString).sorted()]
        if let title = clip.aiTitle { info["title"] = title }
        if let text = clip.textStyle {
            info["text"] = ["content": text.content, "fontSize": text.fontSize, "fontFamily": text.fontFamily,
                            "shadow": text.shadow, "shadowStrength": text.shadowStrength, "bold": text.bold,
                            "boldStrength": text.boldStrength, "scale": text.transform.scale, "opacity": text.opacity,
                            "x": text.transform.x, "y": -text.transform.y, "speechCaption": text.isSpeechCaption]
        }
        if track.isAudio {
            let audio = clip.audio ?? ClipAudio()
            info["audio"] = ["volume": try json(audio.volume),
                             "fadeInFrames": Double(audio.fadeDuration(leading: true, within: clip.duration)) / Double(step),
                             "fadeOutFrames": Double(audio.fadeDuration(leading: false, within: clip.duration)) / Double(step)]
        }
        if track.kind == .video {
            let settings = clip.videoAdjustments ?? VideoAdjustments()
            let grade = settings.grade
            var color: [String: Any] = ["enabled": grade.enabled]
            if let lut = grade.lut { color["lut"] = ["name": lut.name, "dimension": lut.dimension] }
            for p in GradeParameter.allCases { color[p.rawValue] = try json(grade[p]) }
            info["color"] = color
            var geometry = settings
            geometry.grade = ColorGrade()
            var video = try json(geometry) as? [String: Any] ?? [:]
            video.removeValue(forKey: "perspective")
            if let media = draft.media.first(where: { $0.id == clip.mediaID }) {
                info["perspective"] = try describePerspective(settings, canvas: draft.renderCanvas, source: media.canvas,
                                                              time: localTime)
            }
            if video["blur"] == nil { video["blur"] = try json(settings.blur) }
            var opacity = video["opacity"] as? [String: Any] ?? ["base": 100, "keys": []]
            opacity["value"] = settings.opacityPercent(at: localTime)
            video["opacity"] = opacity
            info["video"] = video
        }
        if draft.media.first(where: { $0.id == clip.mediaID })?.kind.isStill == false {
            info["speed"] = try json(clip.speed?.rate ?? Keyframed(1.0))
            info["changesPitch"] = clip.changesPitch
        }
        return info
    }

    private static func describePerspective(_ settings: VideoAdjustments, canvas: Canvas, source: Canvas, time: Int64) throws -> [String: Any] {
        let size = CGSize(width: source.width, height: source.height)
        let output = CGSize(width: canvas.width, height: canvas.height)
        func point(_ pin: PerspectivePin, at time: Int64) -> [String: Double] {
            let geometry = settings.perspectiveGeometry(at: time, source: size, canvas: output)
            let p = geometry.point(pin, offset: settings.perspective[pin].value(at: time))
            return ["x": p.x, "y": p.y]
        }
        var result: [String: Any] = ["frame": time / canvas.frameTicks, "coordinateSpace": "canvasPixelsTopLeft"]
        for axis in TiltAxis.allCases {
            let track = settings.perspective[axis]
            result[axis.rawValue] = ["value": track.value(at: time), "keys": try json(track.keys)] as [String: Any]
        }
        for pin in PerspectivePin.allCases {
            let keys: [[String: Any]] = try settings.perspective[pin].keys.map { key in
                var info: [String: Any] = ["time": key.time, "value": point(pin, at: key.time)]
                if let curve = key.outgoing { info["outgoing"] = try json(curve) }
                return info
            }
            result[pin.rawValue] = ["value": point(pin, at: time), "keys": keys] as [String: Any]
        }
        return result
    }

    private static func describe(_ item: AIVideoSegment, editor: Editor, draft: Draft? = nil) throws -> [String: Any] {
        let snapshot = draft ?? editor.draft
        let source = snapshot.aiMedia(for: item.id)
        let status = item.status(media: source, isGenerating: editor.generatingAIVideos.contains(item.id),
                                 hasFailed: editor.aiVideoFailures[item.id] != nil)
        var info = try json(item) as? [String: Any] ?? [:]
        info["name"] = item.name
        info["status"] = status.rawValue
        info["message"] = editor.aiVideoMessage(for: item.id)
        info["resultPath"] = source?.url?.path
        info["mode"] = source?.aiVideoMode?.rawValue
        if let job = codexVideoTask(item.id, in: snapshot, editor: editor) {
            info["codexTask"] = job
        }
        return info
    }

    private static func codexVideoTask(_ id: UUID, in draft: Draft, editor: Editor) -> [String: Any]? {
        let state = editor.codexVideoTaskState[id]
        if let state, state != .completed {
            var job: [String: Any] = ["status": state.rawValue]
            job["message"] = editor.aiVideoStatus[id]
            return job
        }
        guard let saved = draft.aiCodexTaskOutput(for: id),
              let asset = draft.media.first(where: { $0.id == saved.mediaID }), let path = asset.url?.path else { return nil }
        return ["status": "completed", "title": saved.title, "resultPath": path, "resultMediaId": asset.id.uuidString]
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }
}
