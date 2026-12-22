import Foundation

package enum TimelineBoundaryGesture: Equatable {
    case extendHead(anchor: UUID, selected: Set<UUID>, linked: Bool, stopAtGap: Bool = true)
    case extendTail(anchor: UUID, selected: Set<UUID>, linked: Bool, stopAtGap: Bool = true)
    case roll(right: UUID, linked: Bool)

    var stopsAtGap: Bool {
        switch self {
        case let .extendHead(_, _, _, stop), let .extendTail(_, _, _, stop): return stop
        case .roll: return false
        }
    }

    package func applies(to offset: Int64) -> Bool {
        switch self {
        case .extendHead: return offset < 0
        case .extendTail: return offset > 0
        case .roll: return true
        }
    }
}

/// Built once at mouse-down. The same frame delta drives the outlines and the final trim.
package struct TimelineBoundaryEdit: Equatable {
    struct Change: Equatable {
        let edge: TimelineClipEdge?
        enum Movement: Equatable {
            case linear(Int64)
            case afterInsertions(Int)
        }
        let movement: Movement
        var recoveredTail: Int64 = 0
        struct FollowingClip: Equatable {
            let gap: Int64
            let insertions: Int
        }
        var captionNeighbor: FollowingClip?
    }

    package struct Trim: Equatable {
        package let clip: PlacedClip
        package let edge: TimelineClipEdge
        package var cut: Int64 { edge == .leading ? clip.position : clip.end }
    }

    package let gesture: TimelineBoundaryGesture
    package let origin: Int64
    let limits: ClosedRange<Int64>
    // One gap per insertion. Parallel trims share the smallest available gap.
    let insertionGaps: [Int64]
    let changes: [UUID: Change]
    package let affectedIDs: Set<UUID>
    package let trimsByTrack: [UUID: [Trim]]

    init(_ gesture: TimelineBoundaryGesture, origin: Int64, limits: ClosedRange<Int64>, changes: [UUID: Change],
         trimsByTrack: [UUID: [Trim]], insertionGaps: [Int64] = []) {
        self.gesture = gesture
        self.origin = origin
        self.limits = limits
        self.insertionGaps = insertionGaps
        self.changes = changes
        affectedIDs = Set(changes.keys)
        self.trimsByTrack = trimsByTrack
    }

    package func cumulativeShifts(for offset: Int64) -> [Int64] {
        guard !insertionGaps.isEmpty else { return [] }
        var shifts: [Int64] = [0]
        var total: Int64 = 0
        for gap in insertionGaps {
            total += max(0, abs(offset) - gap)
            shifts.append(total)
        }
        return shifts
    }

    package func trimOffset(for id: UUID, offset: Int64, shifts: [Int64]) -> Int64 {
        guard offset != 0, let change = changes[id] else { return 0 }
        let requested = offset + change.recoveredTail
        guard let neighbor = change.captionNeighbor, case .afterInsertions(let own) = change.movement else {
            return requested
        }
        // An automatic caption can fill the space up to the next title's final position.
        let room = neighbor.gap + shifts[neighbor.insertions] - shifts[own]
        return min(requested, max(0, room))
    }

    func position(of clip: PlacedClip, change: Change, offset: Int64, shifts: [Int64]) -> Int64 {
        switch change.movement {
        case .linear(let factor):
            return clip.position + factor * offset
        case .afterInsertions(let count):
            // The original content follows the inserted overflow. A recovered head starts earlier.
            return clip.position + shifts[count] + (change.edge == .leading ? offset : 0)
        }
    }

    package func bounds(of clip: PlacedClip, offset: Int64) -> Range<Int64>? {
        guard let change = changes[clip.id] else { return nil }
        let shifts = cumulativeShifts(for: offset)
        let start = position(of: clip, change: change, offset: offset, shifts: shifts)
        let trim = trimOffset(for: clip.id, offset: offset, shifts: shifts)
        let duration = clip.clip.duration + (change.edge == .leading ? -trim : change.edge == .trailing ? trim : 0)
        return start..<(start + duration)
    }
}

extension PlacedClip {
    func sourceTrimOffsets(edge: TimelineClipEdge, media: Media, grid: FrameGrid) -> ClosedRange<Int64> {
        let removable = max(0, clip.duration - grid.frameTicks)
        let timing = clip.speed == nil ? nil : clip.timeMap
        switch edge {
        case .leading:
            let available = min(0, media.start - clip.start)
            let first = timing.map { Int64($0.timelinePosition(at: Double(available)).rounded(.up)) } ?? available
            return (media.kind.isStill ? -Int64.max / 4 : first)...removable
        case .trailing:
            let available = max(clip.sourceDuration, media.duration - (clip.start - media.start))
            let last = timing.map { Int64($0.timelinePosition(at: Double(available)).rounded(.down)) } ?? available
            return -removable...(media.kind.isStill ? Int64.max / 4 : max(0, last - clip.duration))
        }
    }
}

extension TimelineTrack {
    /// A fractional source tail can leave a sub-frame gap before the next frame-aligned clip.
    package func seam(at clip: PlacedClip, edge: TimelineClipEdge, grid: FrameGrid) -> (left: PlacedClip, right: PlacedClip)? {
        let time = edge == .leading ? clip.position : clip.end
        let neighbors = placements(intersecting: max(0, time - grid.frameTicks)...(time + grid.frameTicks))
        guard let index = neighbors.firstIndex(where: { $0.id == clip.id }) else { return nil }
        let right = edge == .leading ? index : index + 1
        guard right > 0, right < placements.count else { return nil }
        let a = placements[right - 1], b = placements[right]
        guard a.end == b.position || grid.atOrAfter(a.end) == b.position else { return nil }
        return (a, b)
    }
}

extension Draft {
    package func boundaryEdit(for gesture: TimelineBoundaryGesture) -> TimelineBoundaryEdit? {
        switch gesture {
        case let .extendHead(anchor, selected, linked, _):
            return rippleExtension(gesture, edge: .leading, anchor: anchor, selected: selected, linked: linked)
        case let .extendTail(anchor, selected, linked, _):
            return rippleExtension(gesture, edge: .trailing, anchor: anchor, selected: selected, linked: linked)
        case let .roll(right, linked):
            return rollingEdit(gesture, right: right, linked: linked)
        }
    }

    private func rollingEdit(_ gesture: TimelineBoundaryGesture, right id: UUID, linked: Bool) -> TimelineBoundaryEdit? {
        let grid = frameGrid
        guard let track = track(for: id), let right = track.placements.first(where: { $0.id == id }),
              let pair = track.seam(at: right, edge: .leading, grid: grid) else { return nil }
        var pairs = [(track.id, pair)]
        if linked {
            func linkedSide(_ a: PlacedClip, _ b: PlacedClip) -> Bool {
                guard let link = a.clip.audioVideoLink else { return false }
                return link == b.clip.audioVideoLink && a.clip.mediaID == b.clip.mediaID
            }
            for lane in allTracks where lane.isAudio != track.isAudio {
                let nearby = lane.placements(intersecting: right.position...right.position)
                if let tail = nearby.first(where: { $0.position == right.position }),
                   let other = lane.seam(at: tail, edge: .leading, grid: grid),
                   linkedSide(pair.left, other.left) || linkedSide(pair.right, other.right) {
                    pairs.append((lane.id, other))
                }
            }
        }
        var lower = Int64.min, upper = Int64.max
        var changes: [UUID: TimelineBoundaryEdit.Change] = [:]
        var trimsByTrack: [UUID: [TimelineBoundaryEdit.Trim]] = [:]
        for (trackID, (left, right)) in pairs {
            trimsByTrack[trackID] = [.init(clip: left, edge: .trailing), .init(clip: right, edge: .leading)]
            for (clip, edge) in [(left, TimelineClipEdge.trailing), (right, .leading)] {
                guard let source = media.first(where: { $0.id == clip.clip.mediaID }) else { return nil }
                let range = clip.sourceTrimOffsets(edge: edge, media: source, grid: grid)
                lower = max(lower, range.lowerBound)
                upper = min(upper, range.upperBound)
                changes[clip.id] = .init(edge: edge, movement: .linear(edge == .leading ? 1 : 0))
            }
        }
        return TimelineBoundaryEdit(gesture, origin: right.position, limits: lower...upper,
                                    changes: changes, trimsByTrack: trimsByTrack)
    }

    /// Find an automatic title which ended at its own audio cut. Comparing the
    /// saved source and relative positions also identifies older drafts in which
    /// the user already extended the sound, but the title was left behind.
    private func linkedCaptionTails(for audio: [(insertion: Int, clip: PlacedClip)])
        -> [UUID: (insertion: Int, recovered: Int64)] {
        guard !audio.isEmpty else { return [:] }
        let grid = frameGrid
        let owners = Dictionary(uniqueKeysWithValues: audio.map { ($0.clip.id, $0) })
        let saved = Dictionary(uniqueKeysWithValues: (speechCut?.applied ?? []).map { ($0.placement.id, $0.placement) })
        var result: [UUID: (insertion: Int, recovered: Int64)] = [:]
        for lane in tracks where lane.kind == .text {
            for (index, title) in lane.placements.enumerated() {
                guard let timing = title.clip.textStyle?.captionTiming else { continue }
                let candidates: [(insertion: Int, clip: PlacedClip)]
                if let id = timing.audioClipID {
                    candidates = owners[id].map { [$0] } ?? []
                } else if speechCut?.generatedCaptionIDs?.contains(title.id) == true {
                    // A mixed caption's source clock is the original mix. Infer a
                    // shared cut only when the saved title and audio ended together.
                    candidates = audio.filter { owner in
                        guard let old = saved[owner.clip.id], let oldTitle = saved[title.id] else { return false }
                        return abs(old.end - oldTitle.end) < grid.frameTicks
                    }
                } else { continue }
                for (insertion, owner) in candidates {
                    let gap = owner.end - title.end
                    guard title.position >= owner.position - grid.frameTicks, title.position < owner.end,
                          index + 1 == lane.placements.count || lane.placements[index + 1].position >= owner.end else { continue }
                    if abs(gap) < grid.frameTicks {
                        result[title.id] = (insertion, 0)
                    } else if gap > 0, let old = saved[owner.id], let oldTitle = saved[title.id],
                              old.clip.start == owner.clip.start, old.clip.speed == owner.clip.speed,
                              abs(oldTitle.end - old.end) < grid.frameTicks,
                              oldTitle.position - old.position == title.position - owner.position,
                              oldTitle.clip.duration == title.clip.duration {
                        result[title.id] = (insertion, gap)
                    }
                }
            }
        }
        return result
    }

    private func rippleExtension(_ gesture: TimelineBoundaryGesture, edge: TimelineClipEdge, anchor: UUID,
                                 selected: Set<UUID>, linked: Bool) -> TimelineBoundaryEdit? {
        let lanes = allTracks
        guard selected.contains(anchor) else { return nil }
        let groups = lanes.map { lane in
            lane.placements.filter { selected.contains($0.id) }.map { TimelineBoundaryEdit.Trim(clip: $0, edge: edge) }
        }
        guard groups.reduce(0, { $0 + $1.count }) == selected.count,
              let anchors = groups.first(where: { $0.contains { $0.clip.id == anchor } }),
              let origin = anchors.first(where: { $0.clip.id == anchor })?.cut else { return nil }

        // Parallel selections share an insertion. Successive clips in one lane are separate insertions.
        let sharedCuts: [Int64] = (0..<(groups.map(\.count).max() ?? 0)).compactMap { index in
            if index < anchors.count { return anchors[index].cut }
            return groups.compactMap { index < $0.count ? $0[index].cut : nil }.min()
        }
        var changes: [UUID: TimelineBoundaryEdit.Change] = [:]
        var insertionGaps = Array(repeating: Int64.max, count: sharedCuts.count)
        let selectedAudio = zip(lanes, groups).filter { $0.0.isAudio }.flatMap { _, group in
            group.enumerated().map { (insertion: $0.offset, clip: $0.element.clip) }
        }
        let captionTails = linked && edge == .trailing ? linkedCaptionTails(for: selectedAudio) : [:]
        var trimsByTrack: [UUID: [TimelineBoundaryEdit.Trim]] = [:]
        var available = Int64.max / 4
        let grid = frameGrid
        for (lane, group) in zip(lanes, groups) {
            trimsByTrack[lane.id] = group
            var localCuts = group.map(\.cut)
            if linked { localCuts.append(contentsOf: sharedCuts.dropFirst(group.count)) }
            guard !localCuts.isEmpty else { continue }
            // An explicitly selected, offset audio clip keeps its original sync offset.
            // Other clips on that lane also follow the cut on the anchor's lane when linked.
            let rippleCuts = linked ? zip(localCuts, sharedCuts).map { min($0, $1) }.sorted() : localCuts
            localCuts.sort()
            var localCount = 0, rippleCount = 0
            var previousEnd: Int64 = 0, previousEndShifts = 0
            var previousAutomaticCaption: PlacedClip?
            for (index, clip) in lane.placements.enumerated() {
                while localCount < localCuts.count && localCuts[localCount] <= clip.position { localCount += 1 }
                while rippleCount < rippleCuts.count && rippleCuts[rippleCount] <= clip.position { rippleCount += 1 }
                let selectedHere = selected.contains(clip.id)
                let caption = selectedHere ? nil : captionTails[clip.id]
                let isTrimmed = selectedHere || caption != nil
                let recovered = caption?.recovered ?? 0
                if caption != nil { trimsByTrack[lane.id, default: []].append(.init(clip: clip, edge: .trailing)) }
                let shifts = selectedHere ? localCount - (edge == .leading ? 1 : 0) : (caption?.insertion ?? rippleCount)
                if let previousAutomaticCaption {
                    changes[previousAutomaticCaption.id]?.captionNeighbor = .init(
                        gap: clip.position - previousAutomaticCaption.end, insertions: shifts)
                }
                previousAutomaticCaption = caption == nil ? nil : clip
                // Only clips being explicitly extended can require an insertion.
                if selectedHere {
                    guard let source = media.first(where: { $0.id == clip.clip.mediaID }) else { return nil }
                    let limits = clip.sourceTrimOffsets(edge: edge, media: source, grid: grid)
                    available = min(available, edge == .leading ? -limits.lowerBound : limits.upperBound)
                    if edge == .leading {
                        let gap = grid.atOrBefore(clip.position - previousEnd)
                        insertionGaps[shifts] = min(insertionGaps[shifts], gap)
                    } else if index + 1 < lane.placements.count {
                        let gap = grid.atOrBefore(lane.placements[index + 1].position - clip.end)
                        insertionGaps[shifts] = min(insertionGaps[shifts], gap)
                    }
                }
                if previousEndShifts > shifts {
                    let gap = max(0, clip.position - previousEnd)
                    available = min(available, gap / Int64(previousEndShifts - shifts))
                }
                if isTrimmed || shifts > 0 {
                    let count = shifts + (edge == .leading && isTrimmed ? 1 : 0)
                    changes[clip.id] = .init(edge: isTrimmed ? edge : nil, movement: .afterInsertions(count), recoveredTail: recovered)
                }
                previousEnd = clip.end + recovered
                previousEndShifts = shifts + (isTrimmed ? 1 : 0)
            }
        }
        // Keep the first reachable contact fixed for the whole drag. Touching lanes already share
        // an insertion; an open-ended tail has no neighbour to stop at.
        if gesture.stopsAtGap, let gap = insertionGaps.lazy.filter({ $0 > 0 }).min() {
            available = min(available, gap)
        }
        let limits = edge == .leading ? -available...0 : 0...available
        return TimelineBoundaryEdit(gesture, origin: origin, limits: limits, changes: changes, trimsByTrack: trimsByTrack, insertionGaps: insertionGaps)
    }
}
