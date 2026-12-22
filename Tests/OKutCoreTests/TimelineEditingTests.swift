import OKutCore
import XCTest

final class TimelineEditingTests: XCTestCase {
    private let source = Media(url: URL(fileURLWithPath: "/tmp/clip.mov"), start: 18_000,
                               duration: 180_060, canvas: .standard, hasAudio: true)

    func testCleaningLegacyEmptyLanesPreservesClipsAndReattachesSurvivingAudio() throws {
        var original = Draft()
        let id = original.append(source)
        _ = original.move(id, to: 60_000)
        let main = original.tracks[0], empty = UUID(), caption = UUID()
        let encoded = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var audio = try XCTUnwrap(object["audioTracks"] as? [[String: Any]])
        audio[0]["sourceVideoTrackID"] = empty.uuidString
        audio.append(["id": UUID().uuidString, "sourceVideoTrackID": main.id.uuidString, "isPrimary": false, "placements": []])
        object["audioTracks"] = audio
        var visual = try XCTUnwrap(object["tracks"] as? [[String: Any]])
        visual.insert(["id": empty.uuidString, "isPrimary": false, "placements": []], at: 0)
        visual.insert(["id": caption.uuidString, "isPrimary": false, "isTextTrack": true, "placements": []], at: 1)
        object["tracks"] = visual
        var loaded = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: object))
        loaded.speechCut = SpeechCutSession(input: .timeline(loaded.speechCutTimeline))
        XCTAssertTrue(loaded.clearEmptyTracks())
        XCTAssertEqual(loaded.tracks, [main])
        XCTAssertEqual(loaded.audioTracks, original.audioTracks)
        XCTAssertTrue(loaded.canResumeSpeechCut(try XCTUnwrap(loaded.speechCut)))
        XCTAssertFalse(loaded.clearEmptyTracks())
    }

    func testDeleteTrackOnlyRemovesTargetLaneAndItsClips() throws {
        var draft = Draft()
        _ = draft.append(source)
        _ = draft.append(source)
        let primary = draft.tracks[0]
        let audio = draft.audioTracks[0]
        let text = draft.addText(at: 90_000)
        let textLane = try XCTUnwrap(draft.track(for: text.id))
        var copy = draft
        XCTAssertTrue(copy.removeTrack(audio.id))
        XCTAssertTrue(copy.audioTracks.isEmpty)
        XCTAssertEqual(copy.tracks, draft.tracks)
        XCTAssertFalse(copy.removeTrack(audio.id))
        XCTAssertTrue(draft.removeTrack(textLane.id))
        XCTAssertNil(draft.track(for: text.id))
        XCTAssertFalse(draft.media.contains { $0.id == text.clip.mediaID })
        XCTAssertEqual(draft.tracks, [primary])
        XCTAssertTrue(draft.removeTrack(primary.id))
        XCTAssertEqual(draft.tracks.count, 1)
        XCTAssertTrue(draft.tracks[0].isPrimary)
        XCTAssertTrue(draft.tracks[0].placements.isEmpty)
        XCTAssertEqual(draft.audioTracks, [audio])
        XCTAssertTrue(draft.media.contains { $0.id == source.id })
        XCTAssertFalse(draft.removeTrack(primary.id))
    }

    func testDeletePrimaryPromotesNeighbourAndSurvivesReopen() throws {
        var draft = Draft()
        let primary = draft.tracks[0].id
        let above = draft.append(source), below = draft.append(source)
        _ = draft.append(source)
        _ = try XCTUnwrap(draft.move(above, to: TimelineDrop(destination: .newTrack(before: primary), position: 60_000)))
        _ = try XCTUnwrap(draft.move(below, to: TimelineDrop(destination: .newTrack(before: nil), position: 120_000)))
        let title = draft.addText(at: 20_000)
        let upper = try XCTUnwrap(draft.track(for: above))
        let lower = try XCTUnwrap(draft.track(for: below))
        let originalAudio = draft.audioTracks[0]
        XCTAssertTrue(draft.removeTrack(primary))
        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(reopened.tracks.filter(\.isPrimary).map(\.id), [lower.id])
        XCTAssertEqual(reopened.track(for: above), upper)
        XCTAssertEqual(reopened.track(for: below)?.placements, lower.placements)
        XCTAssertNotNil(reopened.track(for: title.id))
        XCTAssertEqual(reopened.audioTracks[0].placements, originalAudio.placements)
        XCTAssertEqual(reopened.audioTracks[0].sourceVideoTrackID, lower.id)
        XCTAssertTrue(draft.removeTrack(upper.id))
        XCTAssertEqual(draft.tracks.filter(\.isPrimary).map(\.id), [lower.id])
        XCTAssertEqual(draft.audioTracks, reopened.audioTracks)
    }

    func testCloseLeadingPrimaryGapWithAndWithoutLinkedTracks() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        _ = try XCTUnwrap(draft.move(video, to: 60_000))
        _ = try XCTUnwrap(draft.move(audio, to: 60_000))
        let title = draft.addText(at: 60_000)
        let gap = try XCTUnwrap(draft.primaryGap(at: 15_000))
        XCTAssertEqual(gap, 0..<60_000)
        XCTAssertEqual(draft.primaryGap(at: 0), gap)
        XCTAssertNil(draft.primaryGap(at: 60_000))
        let original = draft
        for linked in [false, true] {
            draft = original
            XCTAssertEqual(draft.closePrimaryGap(gap, linked: linked), 60_000)
            XCTAssertEqual(draft.placements.first(where: { $0.id == video })?.position, 0)
            XCTAssertEqual(draft.placements.first(where: { $0.id == audio })?.position, linked ? 0 : 60_000)
            XCTAssertEqual(draft.placements.first(where: { $0.id == title.id })?.position, linked ? 0 : 60_000)
            XCTAssertNil(draft.primaryGap(at: 0))
        }
    }

    func testAutoCloseAfterTrimAndDeleteCompactsExistingGapsInOnePass() throws {
        let asset = Media(url: source.url, start: 0, duration: 60_000, canvas: .standard, hasAudio: true)
        var original = Draft()
        let videos = (0..<4).map { _ in original.append(asset) }
        let sounds = try XCTUnwrap(original.audioTracks.first).placements.map(\.id)
        let title = original.addText(at: 180_000)
        XCTAssertTrue(original.remove([videos[1], sounds[1]]))
        for id in [videos[0], sounds[0]] { _ = try XCTUnwrap(original.trim(id, edge: .leading, to: 20_000)) }
        for id in [videos[2], sounds[2]] { _ = try XCTUnwrap(original.trim(id, edge: .trailing, to: 150_000)) }
        for linked in [true, false] {
            var draft = original
            XCTAssertEqual(draft.closePrimaryGaps(linked: linked), [0..<20_000, 60_000..<120_000, 150_000..<180_000])
            XCTAssertEqual(draft.track(for: videos[0])?.placements.map(\.position), [0, 40_000, 70_000])
            XCTAssertEqual(draft.audioTracks[0].placements.map(\.position), linked ? [0, 40_000, 70_000] : [20_000, 120_000, 180_000])
            XCTAssertEqual(draft.track(for: title.id)?.placements.first?.position, linked ? 70_000 : 180_000)
            XCTAssertEqual(draft.clips, original.clips)
            XCTAssertTrue(draft.closePrimaryGaps(linked: linked).isEmpty)
            let saved = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
            XCTAssertEqual(saved.placements, draft.placements)
        }
    }

    func testAutoCloseSkipsBlockedSpaceAndContinuesWithLaterGaps() throws {
        let asset = Media(url: source.url, start: 0, duration: 60_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let first = draft.append(asset)
        let second = draft.append(asset)
        let third = draft.append(asset)
        _ = try XCTUnwrap(draft.move(third, to: 240_000))
        _ = try XCTUnwrap(draft.move(second, to: 120_000))
        let leading = draft.addText(at: 80_000)
        _ = try XCTUnwrap(draft.trim(leading.id, edge: .trailing, to: 140_000))
        let middle = draft.addText(at: 160_000)
        _ = try XCTUnwrap(draft.trim(middle.id, edge: .trailing, to: 180_000))
        _ = draft.addText(at: 246_000)
        XCTAssertEqual(draft.closePrimaryGaps(linked: true), [100_000..<120_000, 180_000..<240_000])
        XCTAssertEqual(draft.track(for: first)?.placements.map(\.position), [0, 100_000, 160_000])
        XCTAssertEqual(draft.track(for: leading.id)?.placements.map(\.position), [80_000, 140_000, 166_000])
        XCTAssertTrue(draft.closePrimaryGaps(linked: true).isEmpty)
    }

    func testUnselectedSplitChoosesTheShortSideAndFullyContainedClips() throws {
        for choosesLeft in [true, false] {
            var draft = Draft()
            let video = draft.append(source)
            let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
            _ = try XCTUnwrap(draft.move(video, to: 20_000))
            _ = try XCTUnwrap(draft.move(audio, to: 20_000))
            let caption = draft.addText(at: 30_000)
            _ = try XCTUnwrap(draft.trim(caption.id, edge: .trailing, to: 178_000))
            let inside = draft.addText(at: choosesLeft ? 22_000 : 180_000)
            _ = try XCTUnwrap(draft.trim(inside.id, edge: .trailing, to: inside.position + 12_000))
            let crossedEdge = draft.addText(at: choosesLeft ? 0 : 180_000)
            if choosesLeft { _ = try XCTUnwrap(draft.trim(crossedEdge.id, edge: .trailing, to: 90_000)) }

            let cut: Int64 = choosesLeft ? 60_000 : 160_000
            let tails = draft.split(at: cut)
            let picked = try XCTUnwrap(draft.shorterSplitSelection(at: cut, tails: tails))
            let expected = try [video, audio, caption.id].map { choosesLeft ? $0 : try XCTUnwrap(tails[$0]) }
            XCTAssertEqual(picked.anchor, expected[0])
            XCTAssertEqual(picked.ids, Set(expected + [inside.id]))
        }
    }

    func testFullTimelineSplitUsesLongestActualCutEvenOffMainTrack() throws {
        var draft = Draft()
        let video = draft.append(source)
        let voice = Media(url: URL(fileURLWithPath: "/tmp/voice.m4a"), start: 0, duration: 360_000,
                          canvas: .standard, hasAudio: true, kind: .audio)
        let longAudio = try XCTUnwrap(draft.insert([voice], at: .init(destination: .newTrack(before: nil), position: 0)))
        let tails = draft.split(at: 180_000)
        XCTAssertNil(tails[video])
        let picked = try XCTUnwrap(draft.shorterSplitSelection(at: 180_000, tails: tails))
        XCTAssertEqual(picked.anchor, longAudio.id)
        XCTAssertEqual(picked.ids, [longAudio.id])
    }

    func testClosePrimaryGapWithAndWithoutLinkedTracks() throws {
        var draft = Draft()
        let left = draft.append(source)
        let leftAudio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let right = draft.append(source)
        let rightAudio = try XCTUnwrap(draft.audioTracks.first?.placements.last?.id)
        _ = try XCTUnwrap(draft.move(right, to: 240_000))
        _ = try XCTUnwrap(draft.move(rightAudio, to: 240_000))
        let title = draft.addText(at: 240_000)
        let main = try XCTUnwrap(draft.track(for: right))
        let upper = try XCTUnwrap(draft.insert([source], at: .init(destination: .newTrack(before: main.id), position: 260_000)))
        XCTAssertNil(draft.primaryGap(at: -1))
        XCTAssertNil(draft.primaryGap(at: 0))
        XCTAssertNil(draft.primaryGap(at: 180_060))
        XCTAssertNil(draft.primaryGap(at: 240_000))
        XCTAssertNil(draft.primaryGap(at: draft.duration + 2_000))
        let gap = try XCTUnwrap(draft.primaryGap(at: 214_000))
        XCTAssertEqual(gap, 182_000..<240_000)
        let original = draft
        for linked in [false, true] {
            draft = original
            XCTAssertEqual(draft.closePrimaryGap(gap, linked: linked), 58_000)
            let moved = Dictionary(uniqueKeysWithValues: draft.placements.map { ($0.id, $0) })
            for clip in original.placements {
                XCTAssertEqual(moved[clip.id]?.clip, clip.clip)
                let follows = clip.id == right || (linked && clip.position >= 240_000)
                XCTAssertEqual(moved[clip.id]?.position, clip.position - (follows ? 58_000 : 0))
            }
            XCTAssertEqual(moved[left]?.position, 0)
            XCTAssertEqual(moved[leftAudio]?.position, 0)
            XCTAssertEqual(moved[rightAudio]?.position, linked ? 182_000 : 240_000)
            XCTAssertEqual(moved[title.id]?.position, linked ? 182_000 : 240_000)
            XCTAssertEqual(moved[upper.id]?.position, linked ? 202_000 : 260_000)
            XCTAssertNil(draft.primaryGap(at: 214_000))
            XCTAssertEqual(draft.closePrimaryGap(gap, linked: linked), 0)
        }
    }

    func testLinkedGapClosingStopsAtAnEarlierClipOnAnotherTrack() throws {
        var draft = Draft()
        _ = draft.append(source)
        let right = draft.append(source)
        _ = try XCTUnwrap(draft.move(right, to: 360_000))
        let earlier = draft.addText(at: 210_000)
        let later = draft.addText(at: 420_000)
        let gap = try XCTUnwrap(draft.primaryGap(at: 300_000))
        XCTAssertEqual(draft.closePrimaryGap(gap, linked: true), 30_000)
        XCTAssertEqual(draft.placements.first(where: { $0.id == earlier.id }), earlier)
        XCTAssertEqual(draft.placements.first(where: { $0.id == later.id })?.position, earlier.end)
        let rest = try XCTUnwrap(draft.primaryGap(at: 300_000))
        XCTAssertEqual(rest.upperBound, 330_000)
        XCTAssertEqual(draft.closePrimaryGap(rest, linked: true), 0)
        XCTAssertEqual(draft.closePrimaryGap(rest, linked: false), 148_000)
    }

    func testVisibleRangeIncludesPartialClipsAndEndpointsAfterEditsAndReload() throws {
        var draft = Draft()
        let a = draft.addText(at: 0)
        let b = draft.addText(at: 180_000)
        let c = draft.addText(at: 600_000)
        func hits(_ range: ClosedRange<Int64>) -> [UUID] {
            draft.tracks[0].placements(intersecting: range).map(\.id)
        }
        XCTAssertEqual(hits(60_000...80_000), [a.id])
        XCTAssertEqual(hits(180_000...180_000), [a.id, b.id])
        XCTAssertEqual(hits(400_000...550_000), [])
        XCTAssertEqual(hits(650_000...950_000), [c.id])
        XCTAssertEqual(hits(850_000...900_000), [])
        let tail = try XCTUnwrap(draft.split(b.id, at: 240_000))
        XCTAssertTrue(draft.remove([a.id]))
        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(hits(240_000...240_000), [b.id, tail])
        XCTAssertEqual(hits(0...900_000), [b.id, tail, c.id])
        XCTAssertEqual(Draft().tracks[0].placements(intersecting: 0...1).count, 0)
    }

    func testRemovingNonAdjacentClipsClosesBothGapsOnTheSingleTrack() {
        var draft = Draft()
        let silent = Media(url: URL(fileURLWithPath: "/tmp/silent.mov"), start: 18_000,
                           duration: 120_060, canvas: .standard, hasAudio: false)
        let first = draft.append(silent)
        let second = draft.append(silent)
        let third = draft.append(silent)
        let fourth = draft.append(silent)

        XCTAssertTrue(draft.remove([first, third]))
        XCTAssertEqual(draft.placements.map(\.id), [second, fourth])
        XCTAssertEqual(draft.placements.map(\.position), [0, 122_000])
        XCTAssertEqual(draft.placements.map(\.clip.start), [silent.start, silent.start])
        XCTAssertEqual(draft.media, [silent])
        XCTAssertFalse(draft.remove([first, third]))
    }

    func testRemovingClipsAcrossTracksKeepsRemainingPositionsAndSharedText() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let silent = Media(url: URL(fileURLWithPath: "/tmp/silent.mov"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: false)
        let remainingVideo = draft.append(silent)
        let title = draft.addText(at: 0)
        let remainingTitle = try XCTUnwrap(draft.split(title.id, at: 120_000))
        let selections: Set<UUID> = [video, audio, title.id]

        XCTAssertTrue(draft.remove(selections))
        XCTAssertTrue(draft.audioTracks.isEmpty)
        XCTAssertEqual(draft.placements.map(\.id), [remainingTitle, remainingVideo])
        XCTAssertEqual(draft.placements.map(\.position), [120_000, 182_000])
        XCTAssertTrue(draft.media.contains { $0.id == title.clip.mediaID })
        XCTAssertTrue(draft.remove([remainingTitle]))
        XCTAssertFalse(draft.media.contains { $0.id == title.clip.mediaID })
        XCTAssertEqual(draft.tracks.count, 1)
        XCTAssertEqual(draft.media, [source, silent])
    }

    func testLinkedSelectionRequiresTheOriginalPairAndMatchingEdges() throws {
        var draft = Draft()
        let firstVideo = draft.append(source)
        let firstAudio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let upper = TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 0)
        let secondVideo = try XCTUnwrap(draft.insert([source], at: upper)?.id)
        let secondAudio = try XCTUnwrap(draft.audioTracks.last?.placements.first?.id)

        XCTAssertEqual(draft.alignedCounterparts(for: [firstVideo]), [firstAudio])
        XCTAssertEqual(draft.alignedCounterparts(for: [secondAudio]), [secondVideo])
        XCTAssertNotNil(draft.move(firstAudio, to: 12_000))
        XCTAssertTrue(draft.alignedCounterparts(for: [firstVideo]).isEmpty)
        XCTAssertEqual(draft.alignedCounterparts(for: [secondVideo]), [secondAudio])
        XCTAssertNotNil(draft.move(firstAudio, to: 0))
        XCTAssertNotNil(draft.trim(firstAudio, edge: .trailing, to: 120_000))
        XCTAssertTrue(draft.alignedCounterparts(for: [firstAudio]).isEmpty)
        XCTAssertNotNil(draft.trim(firstAudio, edge: .trailing, to: source.duration))
        XCTAssertEqual(draft.alignedCounterparts(for: [firstVideo]), [firstAudio])
    }

    func testLinkedPairsSurviveSplitPasteAndReopening() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let tails = draft.split(at: 60_000, only: [video, audio])
        let videoTail = try XCTUnwrap(tails[video])
        let audioTail = try XCTUnwrap(tails[audio])
        XCTAssertEqual(draft.alignedCounterparts(for: [video]), [audio])
        XCTAssertEqual(draft.alignedCounterparts(for: [audioTail]), [videoTail])

        let clipboard = try XCTUnwrap(draft.copyClips([videoTail, audioTail]))
        let pasted = draft.paste(clipboard, at: 240_000)
        XCTAssertEqual(pasted.count, 2)
        let pastedVideo = try XCTUnwrap(pasted.first { draft.track(for: $0.id)?.isAudio == false })
        let pastedAudio = try XCTUnwrap(pasted.first { draft.track(for: $0.id)?.isAudio == true })
        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(reopened.alignedCounterparts(for: [pastedAudio.id]), [pastedVideo.id])
        XCTAssertEqual(reopened.alignedCounterparts(for: [videoTail]), [audioTail])
    }

    func testOlderDraftsRestoreOnlyUnambiguousAlignedPairs() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let upper = TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 240_000)
        let firstDuplicate = try XCTUnwrap(draft.insert([source], at: upper)?.id)
        let secondDuplicate = try XCTUnwrap(draft.insert([source], at: upper)?.id)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        legacy.removeValue(forKey: "hasAudioVideoLinks")
        for section in ["tracks", "audioTracks"] {
            var tracks = try XCTUnwrap(legacy[section] as? [[String: Any]])
            for track in tracks.indices {
                var placements = try XCTUnwrap(tracks[track]["placements"] as? [[String: Any]])
                for index in placements.indices {
                    var clip = try XCTUnwrap(placements[index]["clip"] as? [String: Any])
                    clip.removeValue(forKey: "audioVideoLink")
                    placements[index]["clip"] = clip
                }
                tracks[track]["placements"] = placements
            }
            legacy[section] = tracks
        }
        let restored = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(restored.alignedCounterparts(for: [video]), [audio])
        XCTAssertTrue(restored.alignedCounterparts(for: [firstDuplicate, secondDuplicate]).isEmpty)
    }

    func testMovingExistingClipCreatesLayersAboveAndBelowWithoutMovingAudio() throws {
        var draft = Draft()
        let id = draft.append(source)
        let primary = draft.tracks[0].id
        let audio = draft.audioTracks[0].placements[0]
        draft.editVideo(id) { $0.rotation.edit(25, at: 0) }
        let above = TimelineDrop(destination: .newTrack(before: primary), position: 16_250)
        XCTAssertEqual(draft.movePlacement(for: id, to: above)?.position, 16_000)
        let moved = try XCTUnwrap(draft.move(id, to: above))
        XCTAssertEqual(moved.clip.id, id)
        XCTAssertEqual(moved.clip.videoAdjustments?.rotation.base, 25)
        XCTAssertEqual(draft.tracks.first?.placements, [moved])
        XCTAssertEqual(draft.tracks.last?.id, primary)
        XCTAssertEqual(draft.audioTracks[0].placements, [audio])

        let below = TimelineDrop(destination: .newTrack(before: nil), position: 16_000)
        XCTAssertNotNil(draft.move(id, to: below))
        XCTAssertEqual(draft.tracks.count, 2)
        XCTAssertEqual(draft.tracks.first?.id, primary)
        XCTAssertEqual(draft.tracks.last?.placements.first?.id, id)
        XCTAssertEqual(draft.audioTracks[0].placements, [audio])
        XCTAssertNil(draft.move(id, to: TimelineDrop(destination: .track(draft.audioTracks[0].id), position: 0)))
    }

    func testAudioCanMoveIntoNewAndExistingAudioTracks() throws {
        var draft = Draft()
        let firstVideo = draft.append(source)
        let secondVideo = draft.append(source)
        let track = draft.audioTracks[0]
        XCTAssertEqual(track.placements.count, 2)
        let first = track.placements[0]
        let second = track.placements[1]

        XCTAssertNotNil(draft.move(first.id, to: TimelineDrop(destination: .newTrack(before: track.id), position: 1_000)))
        XCTAssertEqual(draft.audioTracks.count, 2)
        XCTAssertEqual(draft.audioTracks[0].placements.map(\.id), [first.id])
        XCTAssertEqual(draft.audioTracks[0].sourceVideoTrackID, track.sourceVideoTrackID)
        XCTAssertEqual(draft.audioTracks[1].placements, [second])

        let back = try XCTUnwrap(draft.move(first.id, to: TimelineDrop(destination: .track(track.id), position: second.position)))
        XCTAssertEqual(back.position, draft.frameGrid.atOrAfter(second.end))
        XCTAssertEqual(draft.audioTracks.map(\.id), [track.id])
        XCTAssertEqual(draft.tracks[0].placements.map(\.id), [firstVideo, secondVideo])
    }

    func testTrimmingAndExtendingBothEdgesStopsAtSourceBoundsAndKeepsSeparateAudio() throws {
        var draft = Draft()
        let id = draft.append(source)
        let audio = draft.audioTracks[0].placements[0]
        XCTAssertNotNil(draft.move(id, to: 60_000))

        let leading = try XCTUnwrap(draft.trim(id, edge: .leading, to: 90_400))
        XCTAssertEqual(leading.position, 90_000)
        XCTAssertEqual(leading.clip.start, source.start + 30_000)
        XCTAssertEqual(leading.end, 240_060)
        let trailing = try XCTUnwrap(draft.trim(id, edge: .trailing, to: 120_680))
        XCTAssertEqual(trailing.end, 120_000)
        XCTAssertEqual(trailing.clip.start, leading.clip.start)

        let restoredHead = try XCTUnwrap(draft.trim(id, edge: .leading, to: -5_000))
        XCTAssertEqual(restoredHead.position, 60_000)
        XCTAssertEqual(restoredHead.clip.start, source.start)
        let restoredTail = try XCTUnwrap(draft.trim(id, edge: .trailing, to: 500_000))
        XCTAssertEqual(restoredTail.end, 240_060)
        XCTAssertEqual(restoredTail.clip.duration, source.duration)
        XCTAssertNil(draft.trim(id, edge: .trailing, to: 500_000))
        XCTAssertEqual(draft.audioTracks[0].placements, [audio])
        XCTAssertEqual(draft.trim(id, edge: .trailing, to: 1)?.clip.duration, draft.frameGrid.frameTicks)
    }

    func testTrimDoesNotPushAdjacentClipsAndRespectsSnapping() throws {
        var draft = Draft()
        let head = draft.append(source)
        let tail = try XCTUnwrap(draft.split(head, at: 60_000))
        XCTAssertNil(draft.trim(head, edge: .trailing, to: 120_000))
        XCTAssertNil(draft.trim(tail, edge: .leading, to: 0))

        let snapping = TimelineSnapping(playhead: 104_000, rulerStep: 60_000, tolerance: 3_000)
        XCTAssertEqual(draft.trimPlacement(for: tail, edge: .trailing, to: 103_500, snapping: snapping)?.guide, 104_000)
        XCTAssertEqual(draft.trim(tail, edge: .trailing, to: 103_500, snapping: snapping)?.end, 104_000)
        XCTAssertEqual(draft.tracks[0].placements.first?.end, 60_000)
    }

    func testHiddenKeyframesSurviveTrimmingMovingAndReopening() throws {
        var draft = Draft()
        let id = draft.append(source)
        draft.editVideo(id) { settings in
            settings.toggleKeys(for: [.rotation], at: 0)
            settings.rotation.edit(120, at: 120_000)
            settings.setCurve(KeyframePreset.cubicIn.curve, for: .rotation, on: settings.segments(for: .rotation)[0])
        }
        let original = try XCTUnwrap(draft.tracks[0].placements[0].clip.videoAdjustments)
        let front = try XCTUnwrap(draft.trim(id, edge: .leading, to: 30_000))
        XCTAssertEqual(front.clip.videoAdjustments?.rotation.keys.map(\.time), [-30_000, 90_000])
        _ = draft.trim(id, edge: .trailing, to: 100_000)
        let moved = try XCTUnwrap(draft.move(id, to: 60_000))
        let visible = try XCTUnwrap(moved.clip.videoAdjustments)
        XCTAssertEqual(visible.rotation.value(at: 30_000), original.rotation.value(at: 60_000), accuracy: 0.0001)

        var loaded = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        _ = loaded.trim(id, edge: .leading, to: 30_000)
        let restored = try XCTUnwrap(loaded.trim(id, edge: .trailing, to: 900_000))
        XCTAssertEqual(restored.clip.videoAdjustments, original)
        XCTAssertEqual(restored.clip.duration, source.duration)
    }

    func testMovingASelectionKeepsTrackPositionsAndStopsAtTheFirstCollision() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let main = draft.tracks[0].id
        let blockerID = draft.append(source)
        let audioBlocker = try XCTUnwrap(draft.audioTracks.first?.placements.last?.id)
        let blocker = try XCTUnwrap(draft.move(blockerID, to: 240_000))
        _ = try XCTUnwrap(draft.move(audioBlocker, to: blocker.position))
        _ = try XCTUnwrap(draft.move(audio, to: 40_000))
        let audioTrack = draft.audioTracks[0].id
        let ids: Set<UUID> = [video, audio]

        XCTAssertFalse(draft.editGroup(ids, anchor: audio, offset: -32_000))
        XCTAssertEqual(draft.groupPlacement(for: ids, anchor: video, offset: 55_000)?.offset, 18_000)
        XCTAssertTrue(draft.editGroup(ids, anchor: video, offset: 55_000))
        XCTAssertEqual(draft.track(for: video)?.id, main)
        XCTAssertEqual(draft.track(for: audio)?.id, audioTrack)
        XCTAssertEqual(draft.tracks[0].placements.map(\.position), [18_000, blocker.position])
        XCTAssertEqual(draft.audioTracks[0].placements.map(\.position), [58_000, blocker.position])
        XCTAssertEqual(draft.tracks[0].placements[0].clip.start, source.start)
        XCTAssertEqual(draft.audioTracks[0].placements[0].clip.duration, source.duration)
    }

    func testSixSelectedClipsCanMoveVerticallyToOneNewTrackAndBackFromAnyMember() throws {
        var draft = Draft()
        let ids = (0..<6).map { _ in draft.append(source) }
        draft.editVideo(ids[3]) { $0.rotation.edit(17, at: 0) }
        let original = draft.tracks[0]
        let audio = draft.audioTracks
        let group = Set(ids)
        let snap = TimelineSnapping(playhead: 5_000, rulerStep: 60_000, tolerance: 12_000)
        XCTAssertTrue(draft.moveGroup(group, anchor: ids[3], to: .newTrack(before: original.id), offset: 0, snapping: snap))
        XCTAssertEqual(draft.tracks.count, 2)
        XCTAssertEqual(draft.tracks[0].placements, original.placements)
        XCTAssertEqual(draft.tracks[1].id, original.id)
        XCTAssertTrue(draft.tracks[1].placements.isEmpty)
        XCTAssertTrue(draft.moveGroup(group, anchor: ids[5], to: .track(original.id), offset: 0))
        XCTAssertEqual(draft.tracks, [original])
        XCTAssertEqual(draft.audioTracks, audio)
    }

    func testGroupDropIntoAnExistingTrackFitsAroundUnselectedClipsAndMatchesPreview() throws {
        var draft = Draft()
        let left = draft.append(source)
        let middle = draft.append(source)
        let right = draft.append(source)
        let primary = draft.tracks[0].id
        let original = draft.tracks[0].placements
        let ids: Set<UUID> = [left, right]
        XCTAssertTrue(draft.moveGroup(ids, anchor: right, to: .newTrack(before: primary), offset: 0))
        XCTAssertTrue(draft.moveGroup(ids, anchor: left, to: .track(primary), offset: 0))
        XCTAssertEqual(draft.tracks.map(\.placements), [original])
        XCTAssertTrue(draft.moveGroup(ids, anchor: left, to: .newTrack(before: primary), offset: 0))
        let route = try XCTUnwrap(draft.groupTransfer(for: ids, anchor: left, to: .track(primary)))
        let preview = draft.groupPlacement(route, offset: 12_400, snapping: nil)
        XCTAssertEqual(preview.offset, draft.frameGrid.atOrAfter(original[1].end))
        XCTAssertTrue(draft.moveGroup(ids, anchor: left, to: .track(primary), offset: 12_400))
        let after = try XCTUnwrap(draft.tracks.first(where: \.isPrimary)).placements
        XCTAssertEqual(after.map(\.id), [middle, left, right])
        XCTAssertEqual(after[0], original[1])
        XCTAssertEqual(after[1].position, original[0].position + preview.offset)
        XCTAssertEqual(after[2].position, original[2].position + preview.offset)
    }

    func testGroupWithVideoAudioAndTextRetainsLayerOrderAndTiming() throws {
        var draft = Draft()
        let camera = draft.append(source), overlay = draft.append(source)
        let primary = draft.tracks[0].id
        _ = try XCTUnwrap(draft.move(overlay, to: .init(destination: .newTrack(before: primary), position: 0)))
        let upper = try XCTUnwrap(draft.track(for: overlay)?.id)
        let audioLane = draft.audioTracks[0]
        let sound = audioLane.placements[0]
        let text = draft.addText(at: 16_000)
        let textLane = try XCTUnwrap(draft.track(for: text.id)?.id)
        let selection: Set<UUID> = [camera, overlay, sound.id, text.id]
        let snapshot = draft.allTracks
        XCTAssertFalse(draft.moveGroup(selection, anchor: camera, to: .track(audioLane.id), offset: 0))
        XCTAssertFalse(draft.moveGroup(selection.union([UUID()]), anchor: camera, to: .track(upper), offset: 0))
        XCTAssertEqual(draft.allTracks, snapshot)
        XCTAssertTrue(draft.moveGroup(selection, anchor: camera, to: .track(upper), offset: 0))
        let videoLanes = draft.tracks.filter { $0.kind == .video }
        XCTAssertEqual(videoLanes.map { $0.placements.map(\.id) }, [[overlay], [camera], []])
        XCTAssertEqual(draft.track(for: camera)?.id, upper)
        XCTAssertEqual(draft.track(for: text.id)?.id, textLane)
        XCTAssertEqual(draft.track(for: sound.id), audioLane)
    }

    func testGroupMovePrunesEmptyTextLaneAndPreservesTextAfterReopening() throws {
        var draft = Draft()
        let first = draft.addText(at: 0)
        let second = draft.addText(at: first.end + 8_000)
        let original = try XCTUnwrap(draft.track(for: first.id))
        XCTAssertEqual(draft.track(for: second.id)?.id, original.id)
        let ids: Set<UUID> = [first.id, second.id]
        XCTAssertTrue(draft.moveGroup(ids, anchor: first.id, to: .newTrack(before: original.id), offset: 0))
        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertFalse(reopened.tracks.contains { $0.id == original.id })
        XCTAssertEqual(reopened.tracks.filter { $0.kind == .text }.map(\.placements), [original.placements])
    }

    func testSelectedAudioClipsCanMoveTogetherAndQuantizeOneSharedOffset() throws {
        var draft = Draft()
        _ = draft.append(source)
        _ = draft.append(source)
        let original = draft.audioTracks[0]
        let video = draft.tracks
        let ids = Set(original.placements.map(\.id))
        let anchor = original.placements[1].id
        XCTAssertTrue(draft.moveGroup(ids, anchor: anchor, to: .newTrack(before: nil), offset: 10_400))
        XCTAssertEqual(draft.audioTracks.count, 1)
        let destination = try XCTUnwrap(draft.audioTracks.first)
        XCTAssertTrue(destination.isAudio)
        XCTAssertEqual(destination.sourceVideoTrackID, original.sourceVideoTrackID)
        XCTAssertEqual(destination.placements.map(\.position), original.placements.map { $0.position + 10_000 })
        XCTAssertFalse(draft.audioTracks.contains { $0.id == original.id })
        XCTAssertTrue(draft.editGroup(ids, anchor: anchor, offset: -900_000))
        XCTAssertEqual(draft.audioTracks[0].placements, original.placements)
        XCTAssertEqual(draft.tracks, video)
    }

    func testMovementOfAdjacentSelectedClipsTreatsThemAsOneSelectionForSnapping() throws {
        var draft = Draft()
        let first = draft.append(source)
        let second = draft.append(source)
        let ids: Set<UUID> = [first, second]
        let startOfSecond = try XCTUnwrap(draft.tracks[0].placements.last?.position)
        let snap = TimelineSnapping(playhead: 12_000, rulerStep: 60_000, tolerance: 5000)
        let plan = try XCTUnwrap(draft.groupPlacement(for: ids, anchor: first, offset: 10_000, snapping: snap))
        XCTAssertEqual(plan.anchor.guide, 12_000)
        XCTAssertTrue(draft.editGroup(ids, anchor: first, offset: 10_000, snapping: snap))
        XCTAssertEqual(draft.tracks[0].placements.map(\.position), [12_000, startOfSecond + 12_000])
        XCTAssertEqual(draft.audioTracks[0].placements.map(\.position), [0, startOfSecond])
    }

    func testTrimmingTheSelectionAppliesOneFrameAlignedChangeAndRestoresSourceEdges() throws {
        var draft = Draft()
        let video = draft.append(source)
        draft.editVideo(video) { settings in
            settings.rotation.setKey(at: 0, enabled: true)
            settings.rotation.edit(60, at: 60_000)
        }
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let ids: Set<UUID> = [video, audio]
        XCTAssertTrue(draft.editGroup(ids, anchor: audio, offset: 13_100, edge: .leading))
        XCTAssertEqual(draft.placements.map(\.position), [14_000, 14_000])
        XCTAssertEqual(draft.placements.map(\.clip.start), [32_000, 32_000])
        XCTAssertEqual(draft.placements.map(\.end), [source.duration, source.duration])
        XCTAssertEqual(draft.tracks[0].placements[0].clip.videoAdjustments?.rotation.keys.first?.time, -14_000)

        XCTAssertTrue(draft.editGroup(ids, anchor: video, offset: -5_500, edge: .trailing))
        XCTAssertEqual(draft.placements.map(\.end), [174_060, 174_060])
        XCTAssertTrue(draft.editGroup(ids, anchor: video, offset: 20_000, edge: .trailing))
        XCTAssertTrue(draft.editGroup(ids, anchor: audio, offset: -20_000, edge: .leading))
        XCTAssertEqual(draft.placements.map(\.position), [0, 0])
        XCTAssertEqual(draft.placements.map(\.clip.duration), [source.duration, source.duration])
    }

    func testPlayheadSnapsToVideoAndIndependentAudioEdgesAndHoldsUntilReleased() throws {
        var draft = Draft()
        draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        _ = try XCTUnwrap(draft.move(audio, to: 100_000))
        XCTAssertEqual(draft.playheadSnapPosition(near: 180_800, holding: nil, tolerance: 3000, releaseTolerance: 6000), 180_000)
        XCTAssertEqual(draft.playheadSnapPosition(near: 98_600, holding: nil, tolerance: 3000, releaseTolerance: 6000), 100_000)
        XCTAssertEqual(draft.playheadSnapPosition(near: 279_000, holding: nil, tolerance: 3000, releaseTolerance: 6000), 280_000)
        XCTAssertEqual(draft.playheadSnapPosition(near: 285_000, holding: 280_000, tolerance: 3000, releaseTolerance: 6000), 280_000)
        XCTAssertNil(draft.playheadSnapPosition(near: 286_001, holding: 280_000, tolerance: 3000, releaseTolerance: 6000))
    }

    func testPlayheadChoosesTheNearestVisibleDrawnEdgeOrKeyBeforeQuantizing() throws {
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        _ = try XCTUnwrap(draft.move(audio, to: 100_000))
        let videoTrack = try XCTUnwrap(draft.track(for: video))
        func snap(_ time: Int64, radius: Int64, visible: ClosedRange<Int64>? = nil,
                  keys: [Int64] = [], track: TimelineTrack? = nil) -> Int64? {
            draft.playheadSnapPosition(near: time, holding: nil, tolerance: radius, releaseTolerance: radius,
                                       on: track, visible: visible, keyframes: keys)
        }
        // At overview zoom the same screen radius can cover many project frames.
        XCTAssertEqual(snap(148_000, radius: 40_000, keys: [110_000]), 180_000)
        XCTAssertNil(snap(148_000, radius: 2_000))
        XCTAssertEqual(snap(148_000, radius: 40_000, visible: 100_000...175_000, keys: [110_000]), 110_000)
        XCTAssertEqual(snap(100_500, radius: 1_000), 100_000)
        XCTAssertNil(snap(100_500, radius: 1_000, track: videoTrack))
        // The source tail is drawn at 180060 ticks, but the output cursor is frame aligned.
        XCTAssertEqual(snap(180_065, radius: 10), 180_000)
        XCTAssertNil(snap(180_000, radius: 10))
    }
}
