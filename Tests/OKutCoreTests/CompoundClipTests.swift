import Foundation
import XCTest
@testable import OKutCore

final class CompoundClipTests: XCTestCase {
    private let camera = Media(url: URL(fileURLWithPath: "/tmp/shot.mov"), start: 2000,
                               duration: 60_000, canvas: .standard, hasAudio: true)

    private func render(_ plan: CompoundSelection, hasAudio: Bool) -> Media {
        Media(url: URL(fileURLWithPath: "/tmp/复合片段 1.mov"), start: 0, duration: plan.source.duration,
              canvas: plan.source.renderCanvas, hasAudio: hasAudio)
    }

    func testNonAdjacentSelectionKeepsGapsLayersAndUnselectedPlacements() throws {
        var draft = Draft()
        let prefix = draft.append(camera)
        let first = draft.append(camera)
        let middle = draft.append(camera)
        let last = draft.append(camera)
        let tail = draft.append(camera)
        let title = draft.addText(at: 60_000)
        _ = draft.trim(title.id, edge: .trailing, to: 120_000)
        XCTAssertTrue(draft.editText(title.id) { $0.content = "片头" })
        let ids = Set([first, last, title.id]).union(draft.alignedCounterparts(for: [first, last]))
        let others = draft.placements.filter { !ids.contains($0.id) }
        let plan = try XCTUnwrap(draft.compoundSelection(ids))
        XCTAssertEqual(plan.start, 60_000)
        XCTAssertEqual(plan.source.duration, 180_000)
        XCTAssertEqual(plan.source.tracks.first?.placements.first?.clip.textStyle?.content, "片头")
        XCTAssertEqual(plan.source.tracks.last?.placements.map(\.position), [0, 120_000])
        XCTAssertEqual(plan.source.tracks.last?.placements.map(\.clip.start), [2000, 2000])
        let compound = try XCTUnwrap(draft.replaceWithCompound(plan, rendered: render(plan, hasAudio: true)))
        XCTAssertEqual(compound.position, plan.start)
        XCTAssertEqual(compound.end, 240_000)
        XCTAssertEqual(draft.clipCount, others.count + 1)
        XCTAssertEqual(draft.placements.filter { $0.id != compound.id }, others)
        XCTAssertTrue([prefix, middle, tail].allSatisfy { draft.track(for: $0) != nil })
        XCTAssertNotEqual(draft.track(for: compound.id)?.id, draft.track(for: middle)?.id)
        XCTAssertEqual(draft.nextCompoundName, "复合片段 2")

        var reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(reopened.media, draft.media)
        let item = try XCTUnwrap(reopened.media.first { $0.id == compound.clip.mediaID })
        XCTAssertTrue(item.isCompound)
        let audioCount = reopened.audioTracks.flatMap(\.placements).count
        let right = try XCTUnwrap(reopened.split(compound.id, at: 120_000))
        let reused = reopened.append(item)
        let audible = Set(reopened.playbackAudioTracks.flatMap(\.placements).map(\.id))
        XCTAssertTrue(Set([compound.id, right, reused]).isSubset(of: audible))
        XCTAssertEqual(reopened.audioTracks.flatMap(\.placements).count, audioCount)
        let clipboard = try XCTUnwrap(reopened.copyClips([compound.id, right]))
        var target = Draft()
        let pasted = target.paste(clipboard, at: 0)
        XCTAssertEqual(pasted.count, 2)
        XCTAssertEqual(Set(target.playbackAudioTracks.flatMap(\.placements).map(\.id)), Set(pasted.map(\.id)))
    }

    func testVideoOnlyLeavesAudioSeparateAndReusesSelectedVideoLane() throws {
        var draft = Draft()
        let first = draft.append(camera)
        let second = draft.append(camera)
        let originalLane = draft.track(for: first)?.id
        let audio = draft.audioTracks
        XCTAssertNil(draft.compoundSelection([]))
        XCTAssertNil(draft.compoundSelection(Set(audio.flatMap(\.placements).map(\.id))))
        let plan = try XCTUnwrap(draft.compoundSelection([first, second]))
        XCTAssertTrue(plan.source.playbackAudioTracks.isEmpty)
        let compound = try XCTUnwrap(draft.replaceWithCompound(plan, rendered: render(plan, hasAudio: false)))
        XCTAssertEqual(draft.tracks.count, 1)
        XCTAssertEqual(draft.track(for: compound.id)?.id, originalLane)
        XCTAssertEqual(draft.audioTracks, audio)
        XCTAssertEqual(draft.playbackAudioTracks, audio)
    }

    func testSingleKeyframedClipUsesItsOriginalEditsOnlyInsideTheRender() throws {
        var draft = Draft()
        let neighbor = draft.append(camera)
        let shot = draft.append(camera)
        XCTAssertTrue(draft.editVideo(shot) { settings in
            settings.toggleKeys(for: [.position], at: 0)
            settings.position.edit(PicturePosition(x: 180, y: -40), at: 48_000)
        })
        let original = try XCTUnwrap(draft.placements.first { $0.id == shot })
        let audio = draft.audioTracks
        let plan = try XCTUnwrap(draft.compoundSelection([shot]))
        XCTAssertEqual(plan.start, original.position)
        let input = try XCTUnwrap(plan.source.placements.first)
        XCTAssertEqual(input.position, 0)
        XCTAssertEqual(input.clip, original.clip)
        let result = try XCTUnwrap(draft.replaceWithCompound(plan, rendered: render(plan, hasAudio: false)))
        XCTAssertNotEqual(result.clip.mediaID, original.clip.mediaID)
        XCTAssertNil(result.clip.videoAdjustments)
        XCTAssertEqual(result.position, original.position)
        XCTAssertEqual(result.end, original.end)
        XCTAssertEqual(draft.audioTracks, audio)
        XCTAssertNotNil(draft.track(for: neighbor))

        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let movie = try XCTUnwrap(reopened.media.first { $0.id == result.clip.mediaID })
        XCTAssertTrue(movie.isCompound)
        XCTAssertNotNil(reopened.compoundSelection([result.id]))
    }

    func testChangesToSelectedInputsDuringRenderPreserveNewEdit() throws {
        var draft = Draft()
        let video = draft.append(camera)
        let title = draft.addText(at: 0)
        let plan = try XCTUnwrap(draft.compoundSelection([video, title.id]))
        XCTAssertTrue(draft.editText(title.id) { $0.content = "修改后" })
        let current = draft.placements
        XCTAssertNil(draft.replaceWithCompound(plan, rendered: render(plan, hasAudio: false)))
        XCTAssertEqual(draft.placements, current)
        XCTAssertFalse(draft.media.contains(where: \.isCompound))
    }
}
