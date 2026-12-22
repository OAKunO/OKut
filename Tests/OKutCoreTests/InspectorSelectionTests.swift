import OKutCore
import XCTest

final class InspectorSelectionTests: XCTestCase {
    private let source = Media(url: URL(fileURLWithPath: "/tmp/clip.mov"), start: 0,
                               duration: 60_000, canvas: .standard, hasAudio: true)

    func testCommonAndMixedValuesChangeOnlyOneFieldOnSelectedClips() throws {
        var draft = Draft()
        let ids = (0..<4).map { _ in draft.append(source) }
        for (i, id) in ids.enumerated() {
            draft.editVideo(id) { s in
                s.rotation.edit(Double(5 * i), at: 0)
                s.position.edit(.init(x: Double(i), y: 123), at: 0)
            }
        }
        let selected = Set(ids.prefix(3))
        func pick() throws -> InspectorSelection { try XCTUnwrap(InspectorSelection(selected, in: draft)) }
        let group = try pick()
        XCTAssertEqual(group.numericField { $0.clip.videoAdjustments!.width.value(at: 0) }.value, 100)
        XCTAssertFalse(group.numericField { $0.clip.videoAdjustments!.width.value(at: 0) }.mixed)
        XCTAssertTrue(group.numericField { $0.clip.videoAdjustments!.rotation.value(at: 0) }.mixed)
        let untouched = draft.placements.first { $0.id == ids[3] }
        let sound = draft.audioTracks
        draft.editVideo(ids[1]) { $0.opacity.edit(40, at: 0) }
        XCTAssertTrue(try pick().numericField { $0.clip.videoAdjustments?.opacityPercent(at: 0) ?? 100 }.mixed)
        XCTAssertTrue(draft.editInspectorClips(group) { clip, _ in clip.updatePicture { $0.opacity.edit(56, at: 0) } })
        XCTAssertEqual(try pick().clips.map { $0.clip.videoAdjustments?.sample(at: 0).opacity }, [56, 56, 56])
        XCTAssertTrue(draft.editInspectorClips(group) { clip, _ in clip.updatePicture { $0.scale(width: true, to: 120, at: 0) } })
        XCTAssertEqual(try pick().clips.map { $0.clip.videoAdjustments!.rotation.base }, [0, 5, 10])
        XCTAssertTrue(draft.editInspectorClips(group) { clip, _ in clip.updatePicture { $0.rotation.edit(5, at: 0) } })
        let updated = try pick()
        XCTAssertFalse(updated.numericField { $0.clip.videoAdjustments!.rotation.base }.mixed)
        XCTAssertEqual(updated.clips.map { $0.clip.videoAdjustments!.position.base.x }, [0, 1, 2])
        XCTAssertEqual(updated.clips.map { $0.clip.videoAdjustments!.width.base }, [120, 120, 120])
        XCTAssertEqual(draft.audioTracks, sound)
        XCTAssertEqual(draft.placements.first { $0.id == ids[3] }, untouched)
        XCTAssertNil(InspectorSelection([ids[0], sound[0].placements[0].id], in: draft))
        XCTAssertNil(InspectorSelection([ids[1], UUID()], in: draft))
    }

    func testAudioMuteAndTextStylesKeepFadesAndIndividualCaptionContents() throws {
        var draft = Draft()
        _ = draft.append(source)
        _ = draft.append(source)
        let audio = draft.audioTracks[0].placements
        draft.editAudio(audio[0].id) { $0.setFade(leading: true, length: 5000, within: 60_000) }
        draft.editAudio(audio[1].id) { $0.volume.edit(0, at: 0) }
        let ids = Set(audio.map(\.id))
        let group = try XCTUnwrap(InspectorSelection(ids, in: draft))
        XCTAssertTrue(group.numericField { ClipGain.decibels(linear: ($0.clip.audio ?? ClipAudio()).volume.base) }.mixed)
        XCTAssertTrue(draft.editInspectorClips(group) { clip, _ in clip.updateAudio { $0.volume.edit(0, at: 0) } })
        let after = try XCTUnwrap(InspectorSelection(ids, in: draft))
        XCTAssertFalse(after.numericField { ClipGain.decibels(linear: $0.clip.audio!.volume.base) }.mixed)
        XCTAssertEqual(after.clips[0].clip.audio!.fadeDuration(leading: true, within: 60_000), 5000)
        let a = draft.addText(at: 0), b = draft.addText(at: a.end)
        draft.editText(b.id) { $0.content = "第二句"; $0.opacity = 80 }
        let captions = try XCTUnwrap(InspectorSelection([a.id, b.id], in: draft))
        XCTAssertTrue(captions.field { $0.clip.textStyle!.content }.mixed)
        XCTAssertTrue(captions.numericField { $0.clip.textStyle!.opacity }.mixed)
        XCTAssertTrue(draft.editInspectorClips(captions) { clip, _ in clip.updateText { $0.fontSize = 90; $0.opacity = 60 } })
        let updated = try XCTUnwrap(InspectorSelection(captions.ids, in: draft))
        XCTAssertEqual(updated.clips.map { $0.clip.textStyle!.content }, captions.clips.map { $0.clip.textStyle!.content })
        XCTAssertEqual(updated.clips.map { $0.clip.textStyle!.fontSize }, [90,90])
        XCTAssertEqual(updated.clips.map { $0.clip.textStyle!.opacity }, [60,60])
    }
}
