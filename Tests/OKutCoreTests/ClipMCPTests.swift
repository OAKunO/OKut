import XCTest
@testable import OKutCore

final class ClipMCPTests: XCTestCase {
    func testOpacityPatchValidationKeyframesAndPersistence() throws {
        var draft = Draft()
        let video = draft.append(Media(url: nil, start: 0, duration: 180_000, canvas: .standard, hasAudio: true))
        let text = draft.addText(at: 0).id
        let audio = try XCTUnwrap(draft.alignedCounterparts(for: [video]).first)
        let legacy = try JSONEncoder().encode(draft)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("opacity"))
        draft = try JSONDecoder().decode(Draft.self, from: legacy)
        func title() -> TextStyle? { draft.placements.first { $0.id == text }?.clip.textStyle }
        func visual() -> VideoAdjustments? { draft.placements.first { $0.id == video }?.clip.videoAdjustments }
        XCTAssertEqual(title()?.opacity, 100)
        XCTAssertEqual((visual() ?? VideoAdjustments()).sample(at: 0).opacity, 100)
        for (id, key) in [(video, "video"), (text, "text")] {
            for value: Any in [-1, 101, true, "70"] {
                XCTAssertThrowsError(try draft.setMCPClipProperties(id, fields: MCPFields([key: ["opacity": value]]), localTime: 0))
            }
        }
        XCTAssertThrowsError(try draft.setMCPClipProperties(audio, fields: MCPFields(["video": ["opacity": 0]]), localTime: 0))
        XCTAssertThrowsError(try draft.setMCPClipProperties(video, fields: MCPFields(["text": ["opacity": 0]]), localTime: 0))
        try draft.setMCPClipProperties(text, fields: MCPFields(["text": ["opacity": 38.5, "shadow": true]]), localTime: 0)
        try draft.editMCPKeyframe(video, property: "opacity", time: 0, end: nil, enabled: true, curve: nil)
        try draft.setMCPClipProperties(video, fields: MCPFields(["video": ["opacity": 0]]), localTime: 60_000)
        XCTAssertEqual(visual()?.sample(at: 30_000).opacity, 50)
        try draft.editMCPKeyframe(video, property: "opacity", time: 0, end: 60_000,
                                  enabled: nil, curve: KeyframePreset.cubicIn.curve)
        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(try XCTUnwrap(visual()).sample(at: 30_000).opacity, 87.5, accuracy: 0.001)
        XCTAssertEqual(visual()?.keyTimes(for: .opacity), [0, 60_000])
        XCTAssertEqual(title()?.opacity, 38.5)
        XCTAssertEqual(title()?.shadow, true)
        try draft.setMCPClipProperties(video, fields: MCPFields(["video": ["reset": true]]), localTime: 0)
        XCTAssertNil(visual())
        try draft.setMCPClipProperties(text, fields: MCPFields(["text": ["opacity": 100]]), localTime: 0)
        XCTAssertEqual(title()?.opacity, 100)
        XCTAssertEqual(title()?.shadow, true)
    }

    func testExcerptRetainsOriginalSourceAndMatchingAudio() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/mcp-video.mp4"), start: 12_000,
                           duration: 180_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let original = draft.append(source)
        let lane = try XCTUnwrap(draft.track(for: original))
        let insertion = TimelineDrop(destination: .newTrack(before: lane.id), position: 20_000)
        let video = try XCTUnwrap(draft.insertExcerpt(source, sourceOffset: 6_000, duration: 60_000, at: insertion))
        let audioID = try XCTUnwrap(draft.alignedCounterparts(for: [video.id]).first)
        let audio = try XCTUnwrap(draft.placements.first(where: { $0.id == audioID }))
        XCTAssertEqual(video.position, 20_000)
        XCTAssertEqual(video.clip.start, 18_000)
        XCTAssertEqual(video.clip.duration, 60_000)
        XCTAssertEqual(audio.clip.start, video.clip.start)
        XCTAssertEqual(audio.clip.duration, video.clip.duration)
        XCTAssertEqual(draft.media, [source])
    }

    func testInspectorPropertiesAndCurvesThroughPatchAPI() throws {
        var draft = Draft()
        let source = Media(url: URL(fileURLWithPath: "/tmp/mcp-video.mp4"), start: 0,
                           duration: 180_000, canvas: .standard, hasAudio: true)
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.alignedCounterparts(for: [video]).first)
        try draft.setMCPClipProperties(video, fields: MCPFields([
            "video": ["lockAspectRatio": true, "scaleWidth": 125, "x": 83, "radius": 12, "blur": 25],
            "chroma": ["enabled": true, "red": 0.2, "green": 0.7, "blue": 0.1, "feather": 0.14],
            "mask": ["shape": "rectangle", "x": 54, "y": 21, "feather": 6]
        ]), localTime: 0)
        try draft.setMCPClipProperties(audio, fields: MCPFields([
            "audio": ["volume": 0.55, "fadeInFrames": 5, "fadeOutFrames": 6]
        ]), localTime: 0)
        for frame: Int64 in [0, 20_000] {
            try draft.editMCPKeyframe(video, property: "scale", time: frame, end: nil, enabled: true, curve: nil)
        }
        for _ in 0..<2 {
            try draft.editMCPKeyframe(video, property: "scale", time: 0, end: 20_000,
                                      enabled: nil, curve: KeyframePreset.cubicInOut.curve)
        }
        try draft.editMCPKeyframe(video, property: "blur", time: 0, end: nil, enabled: true, curve: nil)
        try draft.setMCPClipProperties(video, fields: MCPFields(["video": ["blur": 75]]), localTime: 20_000)
        try draft.editMCPKeyframe(video, property: "blur", time: 0, end: 20_000,
                                  enabled: nil, curve: KeyframePreset.easeInOut.curve)
        let visual = try XCTUnwrap(draft.placements.first(where: { $0.id == video })?.clip.videoAdjustments)
        XCTAssertEqual(visual.sample(at: 0).height, 125)
        XCTAssertEqual(visual.sample(at: 0).position.x, 83)
        XCTAssertEqual(visual.sample(at: 0).corners.bottomRight, 12)
        XCTAssertEqual(visual.chromaKey?.color.green, 0.7)
        XCTAssertEqual(visual.mask?.position(in: CGSize(width: 1920, height: 1080)), PicturePosition(x: 54, y: 21))
        XCTAssertEqual(visual.height.segments.first?.curve, KeyframePreset.cubicInOut.curve)
        XCTAssertEqual(visual.sample(at: 0).blur, 25)
        XCTAssertEqual(visual.sample(at: 20_000).blur, 75)
        XCTAssertEqual(visual.segments(for: .blur).first?.curve, KeyframePreset.easeInOut.curve)
        let sound = try XCTUnwrap(draft.placements.first(where: { $0.id == audio })?.clip.audio)
        XCTAssertEqual(sound.volume.base, 0.55)
        XCTAssertEqual(sound.fadeDuration(leading: true, within: 180_000), 10_000)
        XCTAssertEqual(sound.fadeDuration(leading: false, within: 180_000), 12_000)
        XCTAssertThrowsError(try draft.setMCPClipProperties(video, fields: MCPFields(["speed": ["rate": true]]), localTime: 0))
        XCTAssertThrowsError(try draft.setMCPClipProperties(video, fields: MCPFields(["video": ["blur": 101]]), localTime: 0))
        XCTAssertThrowsError(try draft.editMCPKeyframe(audio, property: "blur", time: 0, end: nil, enabled: true, curve: nil))
    }

    func testGeneratedTitleStaysWithPlacementOnSaveAndRangeChange() throws {
        var draft = Draft()
        let segment = draft.addAIVideoSegment()
        try draft.setAIFrameRange(start: 3, end: 8, for: segment)
        let output = Media(url: URL(fileURLWithPath: "/tmp/mcp-ai-output.mp4"), start: 0,
                           duration: 12_000, canvas: draft.renderCanvas, hasAudio: false)
        _ = try draft.installAIVideo(output, for: segment, mode: .picture, title: "「黑洞首页动画」\n第二行")
        XCTAssertEqual(draft.aiVideoSegments.first?.name, "黑洞首页动画")
        XCTAssertEqual(draft.placements.first?.clip.aiTitle, "黑洞首页动画")
        try draft.setAIFrameRange(start: 6, end: 11, for: segment)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.aiVideoSegments.first?.name, "黑洞首页动画")
        XCTAssertEqual(restored.aiVideoSegments.first?.startFrame, 6)
        XCTAssertEqual(restored.aiMedia(for: segment)?.url, output.url)
    }

    func testAdoptingCodexVideoPreservesThePlacementAndItsLinkedAudio() throws {
        var draft = Draft()
        let source = Media(url: URL(fileURLWithPath: "/tmp/codex-shot.mp4"), start: 8_000,
                           duration: 60_000, canvas: .standard, hasAudio: true)
        let other = draft.append(source)
        let lane = try XCTUnwrap(draft.track(for: other))
        let video = try XCTUnwrap(draft.insertExcerpt(source, sourceOffset: 4_000, duration: 16_000,
                                                      at: TimelineDrop(destination: .newTrack(before: lane.id), position: 2_000)))
        try draft.setMCPClipProperties(video.id, fields: MCPFields(["video": ["scaleWidth": 130, "y": 750]]), localTime: 0)
        try draft.editMCPKeyframe(video.id, property: "position", time: 4_000, end: nil, enabled: true, curve: nil)
        let prior = try XCTUnwrap(draft.placements.first(where: { $0.id == video.id }))
        let audio = draft.alignedCounterparts(for: [video.id])
        XCTAssertEqual(audio.count, 1)

        try draft.adoptCodexVideo(video.id, title: "窗口实录", prompt: "贴入教程正文")
        try draft.adoptCodexVideo(video.id, title: nil, prompt: nil)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let marked = try XCTUnwrap(restored.placements.first(where: { $0.id == video.id }))
        let aiAsset = try XCTUnwrap(restored.aiMedia(for: video.id))
        XCTAssertEqual(restored.aiVideoSegments.count, 1)
        XCTAssertEqual(restored.aiVideoSegments.first?.title, "窗口实录")
        XCTAssertEqual(restored.aiVideoSegments.first?.prompt, "贴入教程正文")
        XCTAssertEqual(aiAsset.url, source.url)
        XCTAssertEqual(aiAsset.aiVideoMode, .codexTask)
        XCTAssertEqual(marked.position, prior.position)
        XCTAssertEqual(marked.clip.start, prior.clip.start)
        XCTAssertEqual(marked.clip.duration, prior.clip.duration)
        XCTAssertEqual(marked.clip.videoAdjustments, prior.clip.videoAdjustments)
        XCTAssertEqual(restored.track(for: video.id)?.id, draft.track(for: video.id)?.id)
        XCTAssertEqual(restored.alignedCounterparts(for: [video.id]), audio)
        XCTAssertEqual(restored.alignedCounterparts(for: audio), [video.id])
        XCTAssertNil(restored.aiMedia(for: other))
        XCTAssertThrowsError(try draft.adoptCodexVideo(XCTUnwrap(audio.first), title: nil, prompt: nil))
    }
}
