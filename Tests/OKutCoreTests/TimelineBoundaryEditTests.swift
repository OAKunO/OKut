@testable import OKutCore
import XCTest

final class TimelineBoundaryEditTests: XCTestCase {
    private let frame: Int64 = 2_000
    private let source = Media(url: URL(fileURLWithPath: "/tmp/boundary.mov"), start: 12_000,
                               duration: 240_000, canvas: .standard, hasAudio: true)
    private let music = Media(url: URL(fileURLWithPath: "/tmp/boundary.m4a"), start: 0,
                              duration: 240_000, canvas: .standard, hasAudio: true, kind: .audio)
    private func item(_ id: UUID, in draft: Draft) throws -> PlacedClip {
        try XCTUnwrap(draft.placements.first { $0.id == id })
    }

    func testCaptionTailUsesGapWithoutMovingNextCaption() throws {
        var draft = Draft()
        let sound = try item(draft.append(music), in: draft)
        let speech = SpeechAlignment(units: [
            .init(character: "甲", time: 2 * frame..<20 * frame),
            .init(character: "。", time: nil),
            .init(character: "乙", time: 20 * frame..<40 * frame)
        ])
        let first = try draft.addSpeechCaptions(speech, to: sound).first
        let lane = try XCTUnwrap(draft.track(for: first.id))
        let second = try XCTUnwrap(lane.placements.last)
        XCTAssertEqual(lane.placements.count, 2)
        XCTAssertEqual(first.end, second.position)
        let later = draft.addText(at: 50 * frame)

        let roll = TimelineBoundaryGesture.roll(right: second.id, linked: false)
        XCTAssertTrue(draft.editBoundary(roll, offset: -4 * frame))
        XCTAssertEqual(try item(first.id, in: draft).end, 16 * frame)
        XCTAssertEqual(try item(second.id, in: draft).position, 16 * frame)
        XCTAssertEqual(try item(later.id, in: draft), later)
        XCTAssertTrue(draft.editBoundary(roll, offset: 8 * frame))
        let rolled = try item(second.id, in: draft)
        XCTAssertEqual(try item(first.id, in: draft).end, 24 * frame)
        XCTAssertEqual(rolled.position, 24 * frame)
        XCTAssertEqual(rolled.end, second.end)
        XCTAssertEqual(rolled.clip.textStyle?.captionTiming?.units.first?.start, -4 * frame)

        let head = TimelineBoundaryGesture.extendHead(anchor: second.id, selected: [second.id], linked: false)
        let tail = TimelineBoundaryGesture.extendTail(anchor: second.id, selected: [second.id], linked: false)
        XCTAssertTrue(draft.editBoundary(head, offset: -3 * frame))
        XCTAssertTrue(draft.editBoundary(tail, offset: 5 * frame))
        let extended = try item(second.id, in: draft)
        XCTAssertEqual(extended.position, rolled.position)
        XCTAssertEqual(extended.end, second.end + 8 * frame)
        XCTAssertEqual(extended.clip.textStyle?.captionTiming?.units.first?.start, -frame)
        XCTAssertEqual(extended.clip.textStyle?.captionTiming?.units.first?.sourceStart,
                       second.clip.textStyle?.captionTiming?.units.first?.sourceStart)
        XCTAssertEqual(try item(later.id, in: draft).position, later.position + 3 * frame)
        XCTAssertEqual(try item(sound.id, in: draft), sound)
    }

    func testStandaloneAudioRollsBothWaysAndRipplesWithinItsLane() throws {
        var draft = Draft()
        let first = draft.append(music)
        let right = try XCTUnwrap(draft.split(first, at: 40 * frame))
        let original = try item(right, in: draft)
        let after = draft.append(music)
        let later = try XCTUnwrap(draft.move(after, to: original.end + 6 * frame))
        let roll = TimelineBoundaryGesture.roll(right: right, linked: false)
        XCTAssertTrue(draft.editBoundary(roll, offset: -6 * frame))
        XCTAssertTrue(draft.editBoundary(roll, offset: 10 * frame))
        XCTAssertEqual(try item(first, in: draft).end, 44 * frame)
        XCTAssertEqual(try item(right, in: draft).position, 44 * frame)
        XCTAssertEqual(try item(right, in: draft).clip.start, 44 * frame)
        XCTAssertEqual(try item(right, in: draft).end, original.end)
        XCTAssertEqual(try item(after, in: draft), later)

        XCTAssertTrue(draft.editBoundary(.extendTail(anchor: first, selected: [first], linked: false), offset: 4 * frame))
        XCTAssertTrue(draft.editBoundary(.extendHead(anchor: right, selected: [right], linked: false), offset: -6 * frame))
        let extended = try item(right, in: draft)
        XCTAssertEqual(extended.position, 48 * frame)
        XCTAssertEqual(extended.clip.start, 38 * frame)
        XCTAssertEqual(extended.end, original.end + 10 * frame)
        XCTAssertEqual(try item(after, in: draft).position - extended.end, 6 * frame)
        XCTAssertFalse(draft.editBoundary(.extendTail(anchor: right, selected: [right], linked: false), offset: frame))
    }

    func testHeadDragFillsGapBeforeAnotherDragCanRipple() throws {
        for asset in [source, music] {
            for linked in [false, true] {
                var draft = Draft()
                let left = draft.append(asset)
                let leftIDs = linked ? draft.alignedCounterparts(for: [left]).union([left]) : [left]
                let tails = draft.split(at: 30 * frame, only: leftIDs)
                let right = try XCTUnwrap(tails[left])
                let selected = Set(tails.values)
                for id in selected {
                    _ = try XCTUnwrap(draft.trim(id, edge: .leading, to: 40 * frame))
                }
                let later = draft.append(asset)
                let before = draft
                let gesture = TimelineBoundaryGesture.extendHead(anchor: right, selected: selected, linked: linked)
                let plan = try XCTUnwrap(draft.boundaryEdit(for: gesture))
                let held = TimelinePlacement(position: 32 * frame, guide: 32 * frame)
                let sticky = TimelineSnapping(playhead: 32 * frame, rulerStep: 60 * frame, tolerance: 4 * frame,
                                              held: held, releaseTolerance: 6 * frame)
                for distance: Int64 in [4, 10, 15, 100, 2] {
                    XCTAssertEqual(draft.boundaryPlacement(plan, offset: -distance * frame, snapping: nil).offset,
                                   -min(distance, 10) * frame)
                }
                let delta = draft.boundaryPlacement(plan, offset: -12 * frame, snapping: sticky).offset
                XCTAssertEqual(delta, -10 * frame)
                XCTAssertTrue(draft.editBoundary(gesture, offset: -12 * frame, snapping: sticky))
                for clip in before.placements {
                    let result = try item(clip.id, in: draft)
                    if selected.contains(clip.id) {
                        XCTAssertEqual(result.position, 30 * frame)
                        XCTAssertEqual(result.end, clip.end)
                        XCTAssertEqual(result.clip.start, clip.clip.start + delta)
                        XCTAssertEqual(plan.bounds(of: clip, offset: delta), result.position..<result.end)
                    } else {
                        XCTAssertEqual(result, clip)
                    }
                }
                XCTAssertTrue(draft.editBoundary(gesture, offset: -5 * frame))
                for id in selected {
                    let result = try item(id, in: draft), original = try item(id, in: before)
                    XCTAssertEqual(result.position, 30 * frame)
                    XCTAssertEqual(result.end, original.end + 5 * frame)
                    XCTAssertEqual(result.clip.start, original.clip.start - 15 * frame)
                }
                for id in leftIDs { XCTAssertEqual(try item(id, in: draft), try item(id, in: before)) }
                XCTAssertEqual(try item(later, in: draft).position, try item(later, in: before).position + 5 * frame)
            }
        }
    }

    func testStillAndTitleHeadStopAtOneFrameGapAndAtTimelineStart() throws {
        for kind: Media.Kind in [.text, .image] {
            var draft = Draft()
            let still = Media(url: nil, start: 0, duration: 10 * frame, canvas: .standard, hasAudio: false, kind: .image)
            let left = kind == .text ? draft.addText(at: 0).id : draft.append(still)
            let first = try item(left, in: draft)
            let right = kind == .text ? draft.addText(at: first.end + frame).id : draft.append(still)
            if kind == .image { _ = try XCTUnwrap(draft.move(right, to: first.end + frame)) }
            let old = try item(right, in: draft)
            let drag = TimelineBoundaryGesture.extendHead(anchor: right, selected: [right], linked: false)
            XCTAssertTrue(draft.editBoundary(drag, offset: -5 * frame))
            XCTAssertEqual(try item(left, in: draft), first)
            XCTAssertEqual(try item(right, in: draft).position, first.end)
            XCTAssertEqual(try item(right, in: draft).end, old.end)
            XCTAssertTrue(draft.editBoundary(drag, offset: -4 * frame))
            XCTAssertEqual(try item(right, in: draft).end, old.end + 4 * frame)
            draft.remove([left], rippleSingleTrack: false)
            let beforeZero = try item(right, in: draft)
            XCTAssertTrue(draft.editBoundary(drag, offset: -beforeZero.position - 5 * frame))
            XCTAssertEqual(try item(right, in: draft).position, 0)
            XCTAssertEqual(try item(right, in: draft).end, beforeZero.end)
            XCTAssertTrue(draft.editBoundary(drag, offset: -5 * frame))
            XCTAssertEqual(try item(right, in: draft).end, beforeZero.end + 5 * frame)
        }
    }

    func testTailDragStopsAtContactAndNextDragPushes() throws {
        for asset in [source, music] {
            for linked in [false, true] {
                var draft = Draft()
                let a = draft.append(asset)
                let selected = linked ? draft.alignedCounterparts(for: [a]).union([a]) : [a]
                var following: [UUID] = []
                for id in selected {
                    let b = try XCTUnwrap(draft.split(id, at: 30 * frame))
                    _ = try XCTUnwrap(draft.move(b, to: 40 * frame))
                    following.append(b)
                }
                let gesture = TimelineBoundaryGesture.extendTail(anchor: a, selected: selected, linked: linked)
                let initial = try XCTUnwrap(draft.boundaryEdit(for: gesture))
                let snap = TimelineSnapping(playhead: 44 * frame, rulerStep: 60 * frame, tolerance: 2 * frame)
                for request: Int64 in [6, 10, 14, 100, 7] {
                    let result = draft.boundaryPlacement(initial, offset: request * frame, snapping: nil)
                    XCTAssertEqual(result.offset, min(request, 10) * frame)
                }
                XCTAssertEqual(draft.boundaryPlacement(initial, offset: 14 * frame, snapping: snap).offset, 10 * frame)
                let held = TimelinePlacement(position: 38 * frame, guide: 38 * frame)
                let sticky = TimelineSnapping(playhead: 38 * frame, rulerStep: 60 * frame, tolerance: 3 * frame,
                                              held: held, releaseTolerance: 5 * frame)
                XCTAssertEqual(draft.boundaryPlacement(initial, offset: 11 * frame, snapping: sticky).offset, 10 * frame)
                XCTAssertTrue(draft.editBoundary(gesture, offset: 14 * frame, snapping: snap))
                for id in selected { XCTAssertEqual(try item(id, in: draft).end, 40 * frame) }
                for id in following { XCTAssertEqual(try item(id, in: draft).position, 40 * frame) }
                XCTAssertTrue(draft.editBoundary(gesture, offset: 4 * frame))
                for id in selected { XCTAssertEqual(try item(id, in: draft).end, 44 * frame) }
                for id in following { XCTAssertEqual(try item(id, in: draft).position, 44 * frame) }
            }
        }
    }

    func testTitleAndStillTailStopAtOneFrameGapThenRipple() throws {
        for kind: Media.Kind in [.text, .image] {
            var draft = Draft()
            let still = Media(url: nil, start: 0, duration: 10 * frame, canvas: .standard, hasAudio: false, kind: .image)
            let a = kind == .text ? draft.addText(at: 0).id : draft.append(still)
            let original = try item(a, in: draft)
            let b = kind == .text ? draft.addText(at: original.end + frame).id : draft.append(still)
            if kind == .image { _ = try XCTUnwrap(draft.move(b, to: original.end + frame)) }
            let next = try item(b, in: draft)
            let drag = TimelineBoundaryGesture.extendTail(anchor: a, selected: [a], linked: false)
            XCTAssertTrue(draft.editBoundary(drag, offset: 8 * frame))
            XCTAssertEqual(try item(a, in: draft).end, next.position)
            XCTAssertEqual(try item(b, in: draft), next)
            XCTAssertTrue(draft.editBoundary(drag, offset: 7 * frame))
            XCTAssertEqual(try item(b, in: draft).position, next.position + 7 * frame)
        }
    }

    func testExplicitRippleConsumesGapAndPushesOnlyOverflow() throws {
        for linked in [false, true] {
            var d = Draft()
            let a = d.append(source)
            let audio = d.audioTracks[0].placements[0].id
            let b = try XCTUnwrap(d.split(a, at: 40 * frame))
            let sound = try XCTUnwrap(d.split(audio, at: 40 * frame))
            _ = try XCTUnwrap(d.move(b, to: 48 * frame))
            _ = try XCTUnwrap(d.move(sound, to: 48 * frame))
            let c = d.append(source)
            let title = d.addText(at: 40 * frame)
            let song = try XCTUnwrap(d.insert([music], at: .init(destination: .newTrack(before: nil), position: 0)))
            let laterSong = try XCTUnwrap(d.insert([music], at: .init(destination: .track(d.track(for: song.id)!.id), position: song.end)))
            let old = d
            let ids: Set<UUID> = linked ? [a, audio] : [a]
            let gesture = TimelineBoundaryGesture.extendTail(anchor: a, selected: ids, linked: linked, stopAtGap: false)
            let plan = try XCTUnwrap(d.boundaryEdit(for: gesture))
            for frames: Int64 in [6, 8, 11] {
                d = old
                let request = frames * frame + frame / 4
                let delta = d.boundaryPlacement(plan, offset: request, snapping: nil).offset
                let overflow = max(0, frames - 8) * frame
                XCTAssertEqual(delta, frames * frame)
                XCTAssertTrue(d.editBoundary(gesture, offset: request))
                let beforeA = try item(a, in: old), afterA = try item(a, in: d)
                XCTAssertEqual(afterA.position, beforeA.position)
                XCTAssertEqual(afterA.clip.start, beforeA.clip.start)
                XCTAssertEqual(afterA.end, beforeA.end + delta)
                let beforeB = try item(b, in: old), afterB = try item(b, in: d)
                XCTAssertEqual(afterB.clip, beforeB.clip)
                XCTAssertEqual(afterB.position, beforeB.position + overflow)
                XCTAssertEqual(try item(c, in: d).position, try item(c, in: old).position + overflow)
                XCTAssertEqual(try item(audio, in: d).end, try item(audio, in: old).end + (linked ? delta : 0))
                for id in [sound, title.id, laterSong.id] {
                    XCTAssertEqual(try item(id, in: d).position, try item(id, in: old).position + (linked ? overflow : 0))
                }
                XCTAssertEqual(try item(song.id, in: d), song)
                for original in old.placements {
                    let result = try item(original.id, in: d)
                    let preview = plan.bounds(of: original, offset: delta) ?? (original.position..<original.end)
                    XCTAssertEqual(preview, result.position..<result.end)
                }
            }
        }
    }

    func testConsecutiveTailInsertsAccumulateAndUseShortestAvailableSource() throws {
        var d = Draft()
        let a = d.append(source)
        let b = try XCTUnwrap(d.split(a, at: 20 * frame))
        let c = try XCTUnwrap(d.split(b, at: 115 * frame))
        let beforeA = try item(a, in: d), beforeB = try item(b, in: d), beforeC = try item(c, in: d)
        let gesture = TimelineBoundaryGesture.extendTail(anchor: a, selected: [a, b], linked: false)
        let plan = try XCTUnwrap(d.boundaryEdit(for: gesture))
        let delta = d.boundaryPlacement(plan, offset: 20 * frame, snapping: nil).offset
        XCTAssertEqual(delta, 5 * frame)
        let preview = plan.previewSource(for: beforeA, edge: .trailing, visibleEdge: beforeA.end + 20 * frame, media: source)
        XCTAssertEqual(preview.end, beforeA.end + delta)
        XCTAssertEqual(preview.clip.start, beforeA.clip.start)
        XCTAssertEqual(preview.position, beforeA.position)
        XCTAssertTrue(d.editBoundary(gesture, offset: 20 * frame))
        XCTAssertEqual(try item(a, in: d).end, beforeA.end + delta)
        XCTAssertEqual(try item(b, in: d).position, beforeB.position + delta)
        XCTAssertEqual(try item(b, in: d).end, beforeB.end + 2 * delta)
        XCTAssertEqual(try item(c, in: d).position, beforeC.position + 2 * delta)
        XCTAssertFalse(d.editBoundary(gesture, offset: frame))
    }

    func testLastTailCanGrowWithoutPushingOtherLinkedTracks() throws {
        var draft = Draft()
        let video = draft.append(source)
        _ = try XCTUnwrap(draft.trim(video, edge: .trailing, to: 40 * frame))
        let title = draft.addText(at: 42 * frame)
        let audio = draft.audioTracks
        let gesture = TimelineBoundaryGesture.extendTail(anchor: video, selected: [video], linked: true)
        XCTAssertTrue(draft.editBoundary(gesture, offset: 12 * frame))
        XCTAssertEqual(try item(video, in: draft).end, 52 * frame)
        XCTAssertEqual(try item(title.id, in: draft), title)
        XCTAssertEqual(draft.audioTracks, audio)
    }

    func testSuccessiveLinkedTailsUseTheirOwnSmallestAvailableGaps() throws {
        var draft = Draft()
        let first = draft.append(source), audio = draft.audioTracks[0].placements[0].id
        let middle = try XCTUnwrap(draft.split(first, at: 30 * frame))
        let midAudio = try XCTUnwrap(draft.split(audio, at: 30 * frame))
        let last = try XCTUnwrap(draft.split(middle, at: 60 * frame))
        let lastAudio = try XCTUnwrap(draft.split(midAudio, at: 60 * frame))
        for id in [first, audio] { _ = try XCTUnwrap(draft.trim(id, edge: .trailing, to: 27 * frame)) }
        for id in [middle, midAudio] { _ = try XCTUnwrap(draft.trim(id, edge: .trailing, to: 55 * frame)) }
        _ = try XCTUnwrap(draft.move(lastAudio, to: 57 * frame))
        let selected: Set<UUID> = [first, audio, middle, midAudio]
        let gesture = TimelineBoundaryGesture.extendTail(anchor: first, selected: selected, linked: true)
        XCTAssertTrue(draft.editBoundary(gesture, offset: 4 * frame))
        for id in [middle, midAudio] {
            XCTAssertEqual(try item(id, in: draft).position, 30 * frame)
            XCTAssertEqual(try item(id, in: draft).end, 57 * frame)
        }
        XCTAssertEqual(try item(last, in: draft).position, 60 * frame)
        XCTAssertEqual(try item(lastAudio, in: draft).position, 57 * frame)
    }

    func testRippleAcrossLayersAtOriginalHeadIncludingAlignedTitlesButNotCrossingMusic() throws {
        for linked in [false, true] {
            var d = Draft()
            let a = d.append(source)
            let audio = d.audioTracks[0].placements[0].id
            let b = try XCTUnwrap(d.split(a, at: 20 * frame))
            let sound = try XCTUnwrap(d.split(audio, at: 20 * frame))
            let c = d.append(source)
            let title = d.addText(at: 20 * frame)
            let laterTitle = d.addText(at: title.end)
            let song = try XCTUnwrap(d.insert([music], at: .init(destination: .newTrack(before: nil), position: 0)))
            let laterSong = try XCTUnwrap(d.insert([music], at: .init(destination: .track(d.track(for: song.id)!.id), position: song.end)))
            let old = d
            let ids: Set<UUID> = linked ? [b, sound] : [b]
            let edit = TimelineBoundaryGesture.extendHead(anchor: b, selected: ids, linked: linked)
            XCTAssertTrue(d.editBoundary(edit, offset: -10 * frame))
            let head = try item(b, in: d)
            XCTAssertEqual(head.position, 20 * frame)
            XCTAssertEqual(head.clip.start, source.start + 10 * frame)
            XCTAssertEqual(head.end, try item(b, in: old).end + 10 * frame)
            XCTAssertEqual(try item(a, in: d), try item(a, in: old))
            XCTAssertEqual(try item(c, in: d).position, try item(c, in: old).position + 10 * frame)
            XCTAssertEqual(try item(sound, in: d).clip.start, try item(sound, in: old).clip.start - (linked ? 10 * frame : 0))
            for clip in [title, laterTitle, laterSong] {
                XCTAssertEqual(try item(clip.id, in: d).position, clip.position + (linked ? 10 * frame : 0))
            }
            XCTAssertEqual(try item(song.id, in: d), song)
            XCTAssertTrue(d.editBoundary(edit, offset: -100 * frame))
            XCTAssertEqual(try item(b, in: d).clip.start, source.start)
            XCTAssertFalse(d.editBoundary(edit, offset: -frame))
        }
    }

    func testManualSelectionSharesShortestHandleAndPreservesStaggerAtTimeZero() throws {
        var d = Draft()
        let a = d.append(source), audio = d.audioTracks[0].placements[0].id
        let b = try XCTUnwrap(d.split(a, at: 10 * frame))
        let sound = try XCTUnwrap(d.split(audio, at: 6 * frame))
        d.remove([a,audio])
        _ = d.move(b, to: 0)
        _ = d.move(sound, to: 3 * frame)
        let edit = TimelineBoundaryGesture.extendHead(anchor: b, selected: [b,sound], linked: false)
        let preview = try XCTUnwrap(d.boundaryEdit(for: edit))
        let delta = d.boundaryPlacement(preview, offset: -10 * frame, snapping: nil).offset
        XCTAssertEqual(delta, -6 * frame)
        XCTAssertTrue(d.editBoundary(edit, offset: -10 * frame))
        XCTAssertEqual(try item(b, in: d).position, 0)
        XCTAssertEqual(try item(sound, in: d).position, 3 * frame)
        XCTAssertEqual(try item(b, in: d).clip.start, source.start + 4 * frame)
        XCTAssertEqual(try item(sound, in: d).clip.start, source.start)
    }

    func testRollBothWaysUsesSharedBoundsAndLeavesDownstreamInPlace() throws {
        var d = Draft()
        let a = d.append(source), audio = d.audioTracks[0].placements[0].id
        let b = try XCTUnwrap(d.split(a, at: 40 * frame))
        let sound = try XCTUnwrap(d.split(audio, at: 40 * frame))
        _ = d.trim(audio, edge: .leading, to: 36 * frame)
        let later = d.append(source)
        let title = d.addText(at: 40 * frame)
        let duration = d.duration
        let end = try item(b, in: d).end
        let edit = TimelineBoundaryGesture.roll(right: b, linked: true)
        let plan = try XCTUnwrap(d.boundaryEdit(for: edit))
        XCTAssertEqual(plan.trimsByTrack.count, 2)
        for trims in plan.trimsByTrack.values {
            XCTAssertEqual(trims.map(\.edge), [.trailing, .leading])
            XCTAssertEqual(trims.map(\.cut), [40 * frame, 40 * frame])
        }
        XCTAssertTrue(d.editBoundary(edit, offset: -12 * frame))
        XCTAssertEqual(try item(b, in: d).position, 37 * frame)
        XCTAssertEqual(try item(sound, in: d).position, 37 * frame)
        XCTAssertEqual(try item(audio, in: d).clip.duration, frame)
        XCTAssertFalse(d.editBoundary(edit, offset: -frame))
        XCTAssertTrue(d.editBoundary(edit, offset: 200 * frame))
        XCTAssertEqual(try item(sound, in: d).clip.duration, frame)
        XCTAssertEqual(try item(b, in: d).end, end)
        XCTAssertEqual(try item(a, in: d).end, end - frame)
        XCTAssertEqual(try item(title.id, in: d), title)
        XCTAssertEqual(try item(later, in: d).position, end)
        XCTAssertEqual(d.duration, duration)
    }

    func testNoSoundCutRollsPictureOnlyAndRoundingPreservesSubframeGap() throws {
        var d = Draft()
        let a = d.append(source)
        let music = d.audioTracks[0].placements[0]
        let b = try XCTUnwrap(d.split(a, at: 40 * frame))
        let edit = TimelineBoundaryGesture.roll(right: b, linked: true)
        XCTAssertTrue(d.editBoundary(edit, offset: -5 * frame - frame / 4))
        XCTAssertEqual(try item(b, in: d).position, 35 * frame)
        XCTAssertEqual(d.audioTracks[0].placements, [music])
        _ = d.move(b, to: 60 * frame)
        XCTAssertNil(d.boundaryEdit(for: edit))
        let partial = Media(url: source.url, start: 0, duration: 31 * frame + 250, canvas: .standard, hasAudio: false)
        var other = Draft()
        let left = other.append(partial)
        let right = other.append(partial)
        _ = other.trim(right, edge: .leading, to: 40 * frame)
        _ = other.move(right, to: 32 * frame)
        XCTAssertTrue(other.editBoundary(.roll(right: right, linked: false), offset: -2 * frame))
        XCTAssertEqual(try item(right, in: other).position - item(left, in: other).end, frame - 250)
    }

    func testExplicitHeadRippleUsesFrontGapAndOnlyPushesOverflowWithLinkedTracks() throws {
        var original = Draft()
        let first = original.append(source)
        let firstAudio = original.audioTracks[0].placements[0].id
        let video = try XCTUnwrap(original.split(first, at: 20 * frame))
        let audio = try XCTUnwrap(original.split(firstAudio, at: 20 * frame))
        for id in [video, audio] { _ = try XCTUnwrap(original.trim(id, edge: .leading, to: 30 * frame)) }
        let following = original.append(source)
        let title = original.addText(at: 32 * frame)
        let start = try item(video, in: original)
        let gesture = TimelineBoundaryGesture.extendHead(anchor: video, selected: [video, audio], linked: true, stopAtGap: false)
        for frames: Int64 in [4, 10, 13] {
            var draft = original
            let plan = try XCTUnwrap(draft.boundaryEdit(for: gesture))
            let offset = -frames * frame
            let overflow = max(0, frames - 10) * frame
            XCTAssertTrue(draft.editBoundary(gesture, offset: offset))
            let changed = try item(video, in: draft)
            XCTAssertEqual(changed.position, start.position + offset + overflow)
            XCTAssertEqual(changed.end, start.end + overflow)
            XCTAssertEqual(changed.clip.start, start.clip.start + offset)
            XCTAssertEqual(try item(audio, in: draft).position, changed.position)
            XCTAssertEqual(try item(audio, in: draft).end, changed.end)
            XCTAssertEqual(try item(first, in: draft), try item(first, in: original))
            for id in [following, title.id, original.audioTracks[0].placements.last!.id] {
                XCTAssertEqual(try item(id, in: draft).position, try item(id, in: original).position + overflow)
            }
            for old in original.placements {
                let expected = plan.bounds(of: old, offset: offset) ?? (old.position..<old.end)
                let actual = try item(old.id, in: draft)
                XCTAssertEqual(actual.position..<actual.end, expected)
            }
        }
    }

    func testSuccessiveSelectedHeadsConsumeTheirOwnGapsIncludingAtTimelineStart() throws {
        var draft = Draft()
        let first = draft.append(source)
        let second = try XCTUnwrap(draft.split(first, at: 40 * frame))
        _ = try XCTUnwrap(draft.trim(first, edge: .leading, to: 12 * frame))
        _ = try XCTUnwrap(draft.trim(second, edge: .leading, to: 42 * frame))
        let last = draft.append(source)
        let old = draft
        let gesture = TimelineBoundaryGesture.extendHead(anchor: second, selected: [first, second], linked: false)
        XCTAssertTrue(draft.editBoundary(gesture, offset: -8 * frame))
        XCTAssertEqual(try item(first, in: draft).position, 10 * frame)
        XCTAssertEqual(try item(second, in: draft).position, 40 * frame)
        XCTAssertEqual(try item(second, in: draft).end, try item(second, in: old).end)
        XCTAssertEqual(try item(last, in: draft), try item(last, in: old))
        XCTAssertTrue(draft.editBoundary(gesture, offset: -6 * frame))
        XCTAssertEqual(try item(first, in: draft).position, 4 * frame)
        XCTAssertEqual(try item(first, in: draft).end, 40 * frame)
        XCTAssertEqual(try item(second, in: draft).position, 40 * frame)
        XCTAssertEqual(try item(second, in: draft).end, try item(second, in: old).end + 6 * frame)
        XCTAssertEqual(try item(last, in: draft).position, try item(last, in: old).position + 6 * frame)
        XCTAssertEqual(draft.audioTracks, old.audioTracks)
    }

    func testTwoSelectedHeadsOnSameLaneAccumulateOncePerInsertion() throws {
        var d = Draft()
        let a = d.append(source)
        let b = try XCTUnwrap(d.split(a, at: 10 * frame))
        let c = try XCTUnwrap(d.split(b, at: 30 * frame))
        let title = d.addText(at: 30 * frame)
        let before = try item(c, in: d)
        XCTAssertTrue(d.editBoundary(.extendHead(anchor: b, selected: [b,c], linked: true), offset: -4 * frame))
        XCTAssertEqual(try item(b, in: d).position, 10 * frame)
        XCTAssertEqual(try item(c, in: d).position, before.position + 4 * frame)
        XCTAssertEqual(try item(c, in: d).end, before.end + 8 * frame)
        XCTAssertEqual(try item(title.id, in: d).position, title.position + 8 * frame)
    }

    func testLinkedRippleWithinStaggeredSelectionStopsBeforeOverlappingSound() throws {
        var d = Draft()
        let a = d.append(source), audio = d.audioTracks[0].placements[0].id
        let b = try XCTUnwrap(d.split(a, at: 10 * frame))
        let otherSound = try XCTUnwrap(d.split(audio, at: 12 * frame))
        let gap = try XCTUnwrap(d.split(otherSound, at: 16 * frame))
        let selectedSound = try XCTUnwrap(d.split(gap, at: 20 * frame))
        d.remove([gap])
        let edit = TimelineBoundaryGesture.extendHead(anchor: b, selected: [b, selectedSound], linked: true)
        XCTAssertTrue(d.editBoundary(edit, offset: -8 * frame))
        XCTAssertEqual(try item(b, in: d).clip.start, source.start + 6 * frame)
        XCTAssertEqual(try item(audio, in: d).position, 0)
        XCTAssertEqual(try item(otherSound, in: d).position, 16 * frame)
        XCTAssertEqual(try item(otherSound, in: d).end, try item(selectedSound, in: d).position)
        XCTAssertEqual(try item(selectedSound, in: d).position, 20 * frame)
        XCTAssertFalse(d.editBoundary(edit, offset: -frame))
    }

    func testDoubleSpeedHeadUsesSourceFramesAtFractionalFrameRate() throws {
        var d = Draft()
        let f: Int64 = 1001
        d.setCustomCanvas(Canvas(width: 640, height: 360, frameTicks: f))
        let a = d.append(source)
        let b = try XCTUnwrap(d.split(a, at: 12 * f))
        XCTAssertTrue(d.editSpeed(b) { $0.rate.edit(2, at: 0) })
        let before = try item(b, in: d)
        let edit = TimelineBoundaryGesture.extendHead(anchor: b, selected: [b], linked: false)
        let plan = try XCTUnwrap(d.boundaryEdit(for: edit))
        let offset = d.boundaryPlacement(plan, offset: -9 * f, snapping: nil).offset
        XCTAssertEqual(offset, -6 * f)
        let strip = plan.previewSource(for: before, edge: .leading, visibleEdge: 0, media: source)
        XCTAssertEqual(strip.position, before.position + offset)
        XCTAssertEqual(strip.clip.start, source.start)
        XCTAssertEqual(strip.end, before.end)
        let zoomedStrip = plan.previewSource(for: before, edge: .leading, visibleEdge: before.position - 2 * f, media: source)
        XCTAssertEqual(zoomedStrip.clip.start, before.clip.start - 4 * f)
        XCTAssertEqual(zoomedStrip.end, before.end)
        XCTAssertEqual(try item(b, in: d), before)
        XCTAssertTrue(d.editBoundary(edit, offset: -9 * f))
        let after = try item(b, in: d)
        XCTAssertEqual(after.position, before.position)
        XCTAssertEqual(after.clip.start, source.start)
        XCTAssertEqual(after.end, before.end + 6 * f)
        XCTAssertEqual(plan.bounds(of: before, offset: offset), after.position..<after.end)
    }
}
