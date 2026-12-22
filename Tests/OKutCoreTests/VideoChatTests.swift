import XCTest
@testable import OKutCore

final class VideoChatTests: XCTestCase {
    func testPresetAppliesToExistingIntervalsAtomicallyAndRetainsIndependentScaleKeys() throws {
        var draft = Draft()
        let source = Media(url: URL(fileURLWithPath: "/tmp/demo.mov"), start: 0, duration: 60_000,
                           canvas: .standard, hasAudio: true)
        let a = draft.append(source), b = draft.append(source), untouched = draft.append(source)
        for id in [a,b,untouched] {
            draft.editVideo(id) { s in
                for time: Int64 in [0, 12_137, 48_020] { s.width.setKey(at: time, enabled: true) }
                for time: Int64 in [2_000, 30_000] { s.height.setKey(at: time, enabled: true) }
                for time: Int64 in [3_000, 40_000] { s.position.setKey(at: time, enabled: true) }
                s.width.edit(145, at: 12_137)
            }
        }
        let job = ChatCurveEdit(clipIDs: [a,b], channels: [.all], preset: .cubicInOut)
        let result = try job.apply(in: draft, baseline: draft, selection: [b,a])
        XCTAssertEqual(result.changed, 8)
        XCTAssertEqual(result.draft.audioTracks, draft.audioTracks)
        for (before,after) in zip(draft.tracks[0].placements,result.draft.tracks[0].placements) {
            if before.id == untouched { XCTAssertEqual(before, after); continue }
            let left = try XCTUnwrap(before.clip.videoAdjustments), right = try XCTUnwrap(after.clip.videoAdjustments)
            for channel in PictureChannel.allCases {
                XCTAssertEqual(left.keyTimes(for: channel), right.keyTimes(for: channel))
                XCTAssertTrue(right.segments(for: channel).allSatisfy { $0.curve == KeyframePreset.cubicInOut.curve })
            }
            XCTAssertEqual(left.width.keys.map(\.value), right.width.keys.map(\.value))
            XCTAssertEqual(before.position, after.position)
            XCTAssertEqual(before.clip.duration, after.clip.duration)
        }
        XCTAssertEqual(try job.apply(in: result.draft, baseline: result.draft, selection: [b,a]).changed, 0)
        XCTAssertThrowsError(try job.apply(in: draft, baseline: draft, selection: [a]))
        var stale = draft
        stale.editVideo(b) { $0.rotation.edit(20, at: 0) }
        XCTAssertThrowsError(try job.apply(in: stale, baseline: draft, selection: [a,b]))
        let position = ChatCurveEdit(clipIDs: [a], channels: [.position], preset: .easeOut)
        let narrowed = try position.apply(in: draft, baseline: draft, selection: [a,b])
        XCTAssertEqual(narrowed.changed, 1)
        XCTAssertEqual(narrowed.draft.tracks[0].placements[0].clip.videoAdjustments?.width,
                       draft.tracks[0].placements[0].clip.videoAdjustments?.width)
    }

    func testChatLinksCountPlacementsAndKeepTheTimelineAndTextAtSendTime() throws {
        var draft = Draft()
        let source = Media(url: URL(fileURLWithPath: "/tmp/sample.mp4"), start: 0, duration: 60_000,
                           canvas: .standard, hasAudio: true)
        let first = draft.append(source), second = draft.append(source)
        let text = draft.addText(at: 60_000)
        XCTAssertTrue(draft.editText(text.id) { $0.content = "第一行\n第二行" })
        let explicit: Set<UUID> = [first, second, text.id]
        let selection = explicit.union(draft.alignedCounterparts(for: explicit))
        let links = draft.chatClipLinks(for: selection)
        XCTAssertEqual(links.filter { $0.kind == .audio }.map(\.trackName), ["A1", "A1"])
        let video = links.filter { $0.kind == .video }
        XCTAssertEqual(video.map(\.id), [first, second])
        XCTAssertEqual(video.map(\.name), ["sample.mp4", "sample.mp4"])
        XCTAssertEqual(video.map(\.startFrame), [0, 30])
        XCTAssertEqual(video.map(\.endFrame), [29, 59])
        XCTAssertEqual(links.first { $0.id == text.id }?.name, "第一行\n第二行")
        XCTAssertEqual(links.count, 5)
        XCTAssertTrue(draft.chatClipLinks(for: []).isEmpty)
        XCTAssertEqual(draft.chatClipLinks(for: [first, UUID()]).map(\.id), [first])
        XCTAssertTrue(draft.editText(text.id) { $0.content = "已修改" })
        XCTAssertEqual(try JSONDecoder().decode([ChatClipLink].self, from: JSONEncoder().encode(links)), links)
        XCTAssertNotEqual(draft.chatClipLinks(for: selection), links)
    }

    func testSpeechPlanUsesTheSubmittedManuscriptVerbatim() throws {
        let script = String(repeating: "这是录好的原声。\n", count: 400) + "最后一句。"
        var action = plan(.speechCut)
        XCTAssertEqual(try action.manuscript(in: script), script)
        let wrapped = "帮我自动剪口播。\n第一句。\n" + script + "\n字幕用原预设。"
        action.manuscriptStart = "第一句。"
        action.manuscriptEnd = "最后一句。"
        XCTAssertEqual(try action.manuscript(in: wrapped), "第一句。\n" + script)
        action.manuscriptStart = "这是录好的原声"
        XCTAssertThrowsError(try action.manuscript(in: wrapped))
        action.manuscriptStart = "改写后的开头"
        XCTAssertThrowsError(try action.manuscript(in: wrapped))
        XCTAssertThrowsError(try action.placement(in: Draft()))
    }

    func testChatCutUsesLinkedTakeOrTimelineAndAppliesTheCanvasCaptionPreset() throws {
        for (width, height, font, y) in [(3840, 2160, 155, 780.0), (1920, 1080, 78, 390.0)] {
            var original = Draft()
            XCTAssertThrowsError(try original.chatSpeechCut(for: []))
            let canvas = Canvas(width: width, height: height, frameTicks: 2000)
            let take = Media(url: URL(fileURLWithPath: "/tmp/recording.mp4"), start: 0,
                             duration: 120_000, canvas: canvas, hasAudio: true)
            let first = original.append(take), second = original.append(take)
            let pair = original.alignedCounterparts(for: [first]).union([first])
            XCTAssertThrowsError(try original.chatSpeechCut(for: [first, second]))
            for ids: Set<UUID> in [[], pair] {
                var draft = original
                var session = try draft.chatSpeechCut(for: ids)
                switch session.source {
                case .timeline: XCTAssertTrue(ids.isEmpty)
                case .clip(let source): XCTAssertEqual(Set(([source.audio] + source.videos).map(\.placement.id)), ids)
                }
                session.manuscript = "先说。这句。"
                try session.receive(.init(units: [
                    .init(character: "先", time: 8_000..<14_000), .init(character: "嗯", time: 24_000..<32_000),
                    .init(character: "这", time: 48_000..<56_000)
                ]))
                session.selected = [0, 2]
                _ = try draft.applySpeechCut(session)
                let styles = draft.tracks.flatMap(\.placements).compactMap(\.clip.textStyle)
                XCTAssertEqual(styles.map(\.content), ["先", "这"])
                for style in styles {
                    XCTAssertEqual(style.fontSize, font)
                    XCTAssertEqual(style.transform, TextTransform(x: 0, y: y, scale: 100))
                    XCTAssertTrue(style.isSpeechCaption)
                }
                XCTAssertEqual(draft.track(for: second) != nil, !ids.isEmpty)
            }
        }
    }

    func testChatUsageAccumulatesReportedTokensWithoutDoubleCountingCacheHits() throws {
        let plan = try XCTUnwrap(ChatTokenUsage.fromWorkerLine(#"chat-usage:{"input":2701,"cached":1024,"output":59}"#))
        let render = try XCTUnwrap(ChatTokenUsage.fromWorkerLine(#"chat-usage:{"input":802,"cached":0,"output":283}"#))
        var combined = ChatTokenUsage()
        combined.add(plan)
        combined.add(render)
        XCTAssertEqual(combined.total, 3845)
        XCTAssertEqual(combined.cached, 1024)
        XCTAssertEqual(try JSONDecoder().decode(ChatTokenUsage.self, from: JSONEncoder().encode(combined)), combined)
        XCTAssertNil(ChatTokenUsage.fromWorkerLine("drawing-picture"))
    }

    func testMovedProjectOpensArchivedAIMovieWhenItsExternalSourceIsGone() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        let first = temp.appendingPathComponent("Original")
        try fm.createDirectory(at: first, withIntermediateDirectories: true)
        let file = temp.appendingPathComponent("external.mov")
        try Data([1]).write(to: file)
        var draft = Draft()
        let segment = draft.addAIVideoSegment()
        try draft.setAIFrameRange(start: 0, end: 3, for: segment)
        let media = Media(url: file, start: 0, duration: draft.frameGrid.frameTicks * 4, canvas: draft.renderCanvas, hasAudio: false)
        let ai = try draft.installAIVideo(media, for: segment, mode: .picture)
        let store = DraftStore(url: first.appendingPathComponent("OKut.json"))
        try store.save(draft)
        let archive = store.aiWorkspaceDirectory.appendingPathComponent("生成素材").appendingPathComponent(ai.id.uuidString)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: archive.appendingPathComponent("画面.mov"))
        let moved = temp.appendingPathComponent("Moved")
        try fm.moveItem(at: first, to: moved)
        try fm.removeItem(at: file)
        let reopened = DraftStore(url: moved.appendingPathComponent("OKut.json"))
        let loaded = try reopened.load()
        let movie = try XCTUnwrap(loaded.aiMedia(for: segment)?.url)
        XCTAssertTrue(movie.path.hasPrefix(reopened.aiWorkspaceDirectory.path))
        XCTAssertEqual(try Data(contentsOf: movie), Data([1]))
        try reopened.save(loaded)
        XCTAssertEqual(try reopened.load().aiMedia(for: segment)?.url, movie)
    }

    private func plan(_ action: VideoChatPlan.Action, id: UUID? = nil, start: Int64? = nil,
                      end: Int64? = nil, prompt: String = "红色方块") -> VideoChatPlan {
        VideoChatPlan(action: action, segmentID: id, startFrame: start, endFrame: end,
                      mode: .greenScreen, title: "方块", prompt: prompt, message: "")
    }

    func testFollowUpChangesOriginalPlacementAndInheritsOmittedBoundaries() throws {
        let initial = try plan(.create, start: 10, end: 24).placement(in: Draft())
        let change = try plan(.revise, id: initial.id, prompt: "蓝色方块").placement(in: initial.draft)
        XCTAssertEqual(initial.id, change.id)
        XCTAssertEqual(change.draft.aiVideoSegments.count, 1)
        let segment = try XCTUnwrap(change.draft.aiVideoSegments.first)
        XCTAssertEqual(segment.startFrame, 10)
        XCTAssertEqual(segment.endFrame, 24)
        XCTAssertEqual(segment.prompt, "蓝色方块")
        XCTAssertEqual(change.draft.placements.first?.clip.duration, change.draft.frameGrid.frameTicks * 15)
    }

    func testInvalidOrStalePlansNeverProducePlacements() throws {
        let draft = Draft()
        for invalid in [plan(.create, start: 24, end: 10), plan(.create),
                        plan(.revise, id: UUID(), start: 0, end: 9),
                        plan(.create, id: UUID(), start: 0, end: 9), plan(.reply)] {
            XCTAssertThrowsError(try invalid.placement(in: draft))
        }
        XCTAssertTrue(draft.placements.isEmpty)
    }

    func testStoryboardReservesOrderedIndependentShotsWithOneVisualDirection() throws {
        let json = #"""
        {"action":"storyboard","segmentID":null,"startFrame":null,"endFrame":null,"mode":"picture",
         "title":"三段口播","prompt":"统一用深蓝底和白色细线","message":"按三句口播配画面。","shots":[
         {"title":"收束","prompt":"线条合拢","startFrame":20,"endFrame":29,"mode":"picture"},
         {"title":"开场","prompt":"圆环出现","startFrame":0,"endFrame":9,"mode":"picture"},
         {"title":"转折","prompt":"画出箭头","startFrame":10,"endFrame":19,"mode":"greenScreen"}]}
        """#
        let plan = try JSONDecoder().decode(VideoChatPlan.self, from: Data(json.utf8))
        let board = try plan.storyboard(in: Draft())
        XCTAssertEqual(board.shots.map { $0.plan.title }, ["开场", "转折", "收束"])
        XCTAssertEqual(Set(board.shots.map { $0.id }).count, 3)
        XCTAssertEqual(board.shots.map { $0.plan.mode }, [.picture, .greenScreen, .picture])
        XCTAssertEqual(board.shots.map { $0.plan.startFrame }, [0, 10, 20])
        for shot in board.shots {
            let brief = try board.draft.aiVideoBrief(for: shot.id, mode: shot.plan.mode)
            XCTAssertTrue(brief.prompt.contains(plan.prompt))
            XCTAssertTrue(brief.prompt.contains(shot.plan.title))
            XCTAssertEqual(brief.frameCount, 10)
        }
        XCTAssertFalse(board.shots[0].plan.prompt.contains("线条合拢"))
        XCTAssertThrowsError(try plan.placement(in: Draft()))
        let edited = try self.plan(.revise, id: board.shots[1].id, prompt: "改用金色箭头").placement(in: board.draft)
        XCTAssertEqual(edited.draft.aiVideoSegments.count, 3)
        XCTAssertEqual(board.draft.aiMedia(for: board.shots[0].id), edited.draft.aiMedia(for: board.shots[0].id))
    }

    func testInvalidLaterShotRejectsStoryboardBeforeAnyReservation() throws {
        let original = Draft()
        var storyboard = plan(.storyboard)
        storyboard.shots = [.init(title: "开头", prompt: "淡入", startFrame: 0, endFrame: 9, mode: .picture)]
        XCTAssertEqual(try storyboard.storyboard(in: original).shots.count, 1)
        storyboard.shots?.append(.init(title: "结尾", prompt: "淡出", startFrame: 10, endFrame: 8, mode: .picture))
        XCTAssertThrowsError(try storyboard.storyboard(in: original))
        XCTAssertTrue(original.aiVideoSegments.isEmpty)
    }

    func testShotCanUseOnlyItsGoalWithoutAnInventedStyleGuide() throws {
        var board = plan(.storyboard, prompt: "  ")
        board.shots = [.init(title: "手动整理", prompt: "让人感受到逐个整理文件的麻烦。", startFrame: 0, endFrame: 9, mode: .picture),
                       .init(title: "自动整理", prompt: "让人看懂整理只需一步。结尾保留原文「已完成」。", startFrame: 10, endFrame: 19, mode: .picture)]
        let shots = try board.storyboard(in: Draft()).shots
        XCTAssertEqual(shots[0].plan.prompt, "本镜《手动整理》\n让人感受到逐个整理文件的麻烦。")
        XCTAssertTrue(shots[1].plan.prompt.contains("结尾保留原文「已完成」。"))
    }

    func testSourceOnlyStoryboardActuallyAnimatesOriginalAcrossTwentyFrames() throws {
        var draft = Draft()
        let footage = Media(url: URL(fileURLWithPath: "/tmp/test.mov"), start: 0, duration: 120_000,
                            canvas: .standard, hasAudio: true)
        let id = draft.append(footage)
        var board = plan(.storyboard)
        board.shots = []
        board.sourceZooms = [.init(clipID: id, startFrame: 0, endFrame: 19, fromPercent: 106, toPercent: 100)]
        let applied = try board.storyboard(in: draft)
        let changed = try XCTUnwrap(applied.draft.track(for: id)?.placements.first?.clip.videoAdjustments)
        for scale in [changed.width, changed.height] {
            XCTAssertEqual(scale.keys.map(\.time), [0, 19 * draft.frameGrid.frameTicks])
            XCTAssertEqual(scale.keys.map(\.value), [106, 100])
            XCTAssertEqual(scale.keys.first?.outgoing, KeyframePreset.cubicInOut.curve)
        }
        XCTAssertTrue(applied.shots.isEmpty)
        XCTAssertEqual(applied.draft.audioTracks, draft.audioTracks)
        board.sourceZooms = [.init(clipID: id, startFrame: 0, endFrame: Int64.max, fromPercent: 106, toPercent: 100)]
        XCTAssertThrowsError(try board.storyboard(in: draft))
    }

    func testUpperTrackRecordingReceivesScaleAndPositionInClipLocalTime() throws {
        var draft = Draft()
        let asset = Media(url: URL(fileURLWithPath: "/tmp/screen.mp4"), start: 0, duration: 120_000,
                          canvas: .standard, hasAudio: true)
        let primary = draft.append(asset)
        let step = draft.frameGrid.frameTicks
        let drop = TimelineDrop(destination: .newTrack(before: draft.track(for: primary)?.id), position: 10 * step)
        let upper = try XCTUnwrap(draft.insert([asset], at: drop))
        XCTAssertFalse(try XCTUnwrap(draft.track(for: upper.id)).isPrimary)
        var plan = self.plan(.storyboard)
        plan.shots = []
        let focus = PicturePosition(x: 160, y: 90)
        plan.sourceZooms = [
            .init(clipID: upper.id, startFrame: 24, endFrame: 40, fromPercent: 150, toPercent: 116,
                  fromPosition: focus, toPosition: .init()),
            .init(clipID: upper.id, startFrame: 12, endFrame: 24, fromPercent: 116, toPercent: 150,
                  fromPosition: .init(), toPosition: focus)]
        let changed = try plan.storyboard(in: draft).draft
        let settings = try XCTUnwrap(changed.track(for: upper.id)?.placements.first?.clip.videoAdjustments)
        XCTAssertEqual(settings.width.keys.map(\.time), [1, 2, 14, 30].map { Int64($0) * step })
        for (key, percent) in zip(settings.width.keys, [100.0, 116, 150, 116]) {
            XCTAssertEqual(key.value, percent, accuracy: 0.000001)
        }
        XCTAssertEqual(settings.width, settings.height)
        XCTAssertEqual(settings.position.keys.map(\.time), settings.width.keys.map(\.time))
        XCTAssertEqual(settings.position.keys.map(\.value), [.init(), .init(), focus, .init()])
        XCTAssertEqual(settings.position.keys[1].outgoing, KeyframePreset.cubicInOut.curve)
        XCTAssertEqual(settings.width.keys[2].outgoing, KeyframePreset.cubicInOut.curve)
        XCTAssertEqual(changed.track(for: primary), draft.track(for: primary))
        XCTAssertEqual(changed.audioTracks, draft.audioTracks)
        plan.sourceZooms?[0] = .init(clipID: try XCTUnwrap(draft.audioTracks.first?.placements.first?.id),
                                     startFrame: 12, endFrame: 24, fromPercent: 116, toPercent: 150)
        XCTAssertThrowsError(try plan.storyboard(in: draft))
    }

    func testBlurAfterMotionUsesUpdatedGeometryAndOnlyTheRequestedFrames() throws {
        var draft = Draft()
        let asset = Media(url: URL(fileURLWithPath: "/tmp/screen.mp4"), start: 0, duration: 120_000,
                          canvas: .standard, hasAudio: true)
        let id = draft.append(asset)
        var board = plan(.storyboard)
        board.shots = []
        board.sourceZooms = [.init(clipID: id, startFrame: 0, endFrame: 29, fromPercent: 100, toPercent: 150,
                                   fromPosition: .init(), toPosition: .init(x: 150, y: 0))]
        let moved = try board.storyboard(in: draft).draft
        let blur = ChatBlurRegion(clipID: id, startFrame: 10, endFrame: 23, left: 0.15, top: 0.10,
                                  right: 0.55, bottom: 0.50, strength: 45, outside: true)
        let changed = try ChatBlurRegion.apply([blur], in: moved, baseline: moved, selection: [id])
        let layer = try XCTUnwrap(changed.tracks.first?.placements.first)
        let settings = try XCTUnwrap(layer.clip.videoAdjustments)
        let mask = try XCTUnwrap(settings.mask)
        let source = try XCTUnwrap(moved.track(for: id)?.placements.first?.clip.videoAdjustments)
        let step = draft.frameGrid.frameTicks
        XCTAssertNotEqual(layer.id, id)
        XCTAssertEqual(layer.position, 10 * step)
        XCTAssertEqual(layer.clip.duration, 14 * step)
        XCTAssertEqual(settings.width.value(at: 0), source.width.value(at: 10 * step), accuracy: 0.0001)
        XCTAssertEqual(settings.position.value(at: 0).x, source.position.value(at: 10 * step).x, accuracy: 0.0001)
        XCTAssertEqual(settings.position.value(at: 0).y, source.position.value(at: 10 * step).y, accuracy: 0.0001)
        XCTAssertEqual(mask.width, 40, accuracy: 1e-8)
        XCTAssertGreaterThan(mask.position(in: CGSize(width: 1920, height: 1080)).y, 0)
        XCTAssertTrue(mask.inverted)
        XCTAssertEqual(settings.blur.base, 45)
        XCTAssertEqual(changed.track(for: id), moved.track(for: id))
        XCTAssertEqual(changed.audioTracks, moved.audioTracks)
        XCTAssertThrowsError(try ChatBlurRegion.apply([blur], in: moved, baseline: draft, selection: [id]))
        XCTAssertThrowsError(try ChatBlurRegion.apply([blur], in: moved, baseline: moved, selection: []))
    }

    func testNativePortraitUsesSyncedExcerptsLeavesTheGapAndReusesItsLayer() throws {
        var draft = Draft()
        let camera = Media(url: URL(fileURLWithPath: "/tmp/camera.mov"), start: 0, duration: 120_000,
                           canvas: .standard, hasAudio: true)
        let id = draft.append(camera)
        let primary = try XCTUnwrap(draft.track(for: id))
        let screen = Media(url: URL(fileURLWithPath: "/tmp/screen.mov"), start: 0, duration: 20_000,
                           canvas: .standard, hasAudio: false)
        let first = try XCTUnwrap(draft.insert([screen], at: TimelineDrop(destination: .newTrack(before: primary.id), position: 0)))
        let second = try XCTUnwrap(draft.insert([screen], at: TimelineDrop(destination: .newTrack(before: primary.id), position: 60_000)))
        let linked = Set([first.id, second.id])
        let pieces = try CirclePortrait.pieces(in: draft, selection: linked)
        XCTAssertEqual(pieces.map(\.range), [0..<20_000, 60_000..<80_000])
        XCTAssertEqual(try CirclePortrait.pieces(in: draft, selection: [id]), pieces)
        let canvas = CGSize(width: 1920, height: 1080)
        let layout = CirclePortrait.layout(bounds: CGRect(x: 0.4, y: 0.38, width: 0.2, height: 0.3),
                                           faceSize: CGSize(width: 0.2, height: 0.3), source: canvas, canvas: canvas, corner: .bottomLeft)
        let mask = try XCTUnwrap(layout.mask)
        XCTAssertEqual(mask.shape, .circle)
        let center = mask.position(in: canvas), scale = layout.width.base / 100
        let radius = mask.width / 100 * canvas.height * scale / 2
        XCTAssertEqual(canvas.width / 2 + layout.position.base.x + center.x * scale - radius, canvas.height * 0.04, accuracy: 0.01)
        XCTAssertEqual(canvas.height / 2 - layout.position.base.y + center.y * scale - radius, canvas.height * 0.04, accuracy: 0.01)
        let oldTracks = draft.tracks, audio = draft.audioTracks
        XCTAssertTrue(try draft.applyCirclePortraits(pieces, layouts: [layout, layout]))
        let overlays = try XCTUnwrap(draft.tracks.first?.placements)
        XCTAssertEqual(overlays.map(\.clip.start), [0, 60_000])
        XCTAssertTrue(overlays.allSatisfy { $0.clip.mediaID == camera.id && $0.clip.embeddedAudio != true })
        XCTAssertEqual(Array(draft.tracks.dropFirst()), oldTracks)
        XCTAssertEqual(draft.audioTracks, audio)
        var reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertFalse(try reopened.applyCirclePortraits(pieces, layouts: [layout, layout]))
        XCTAssertEqual(try CirclePortrait.pieces(in: reopened, selection: [overlays[0].id]).map(\.background.id), [first.id])
        XCTAssertThrowsError(try CirclePortrait.pieces(in: draft, selection: []))
    }

    func testInterruptedSequencePersistsReceiptsAndIdentifiesEveryRemainingStep() throws {
        var sequence = ChatTaskSequence(["做好运镜", "添加局部模糊", "生成高亮框"])
        sequence.finish("已写入关键帧")
        let saved = try JSONDecoder().decode(ChatTaskSequence.self, from: JSONEncoder().encode(sequence))
        XCTAssertEqual(saved.current, "添加局部模糊")
        let report = saved.report(stopped: "请指定保留清晰的区域")
        for text in ["已写入关键帧", "请指定保留清晰的区域", "尚未执行：生成高亮框"] { XCTAssertTrue(report.contains(text)) }
    }

    func testConcurrentOverlaysOnlyExemptTheKnownSiblingFromInputValidation() throws {
        let original = try plan(.create, start: 10, end: 24).placement(in: Draft())
        let sibling = try plan(.create, start: 10, end: 24).placement(in: original.draft)
        let range = try original.draft.aiVideoBrief(for: original.id, mode: .greenScreen).range
        XCTAssertFalse(sibling.draft.aiVideoInputsMatch(original.draft, in: range))
        XCTAssertTrue(sibling.draft.aiVideoInputsMatch(original.draft, in: range, excluding: [sibling.id]))
        var edited = sibling.draft
        try edited.setAIFrameRange(start: 12, end: 22, for: original.id)
        XCTAssertFalse(edited.aiVideoInputsMatch(original.draft, in: range, excluding: [sibling.id]))
    }
}
