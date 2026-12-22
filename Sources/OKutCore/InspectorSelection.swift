import Foundation

package struct InspectorSelection {
    package let kind: TimelineTrack.Kind
    package let ids: Set<UUID>
    package let clips: [PlacedClip]

    package init?(_ ids: Set<UUID>, in draft: Draft) {
        guard ids.count > 1 else { return nil }
        var kind: TimelineTrack.Kind?
        var clips: [PlacedClip] = []
        for lane in draft.allTracks {
            for item in lane.placements where ids.contains(item.id) {
                if let kind, kind != lane.kind { return nil }
                kind = lane.kind
                clips.append(item)
            }
        }
        guard let kind, clips.count == ids.count else { return nil }
        self.ids = ids
        self.kind = kind
        self.clips = clips
    }

    /// The first item supplies a starting point for scrubbing a field with several values.
    package func field<T: Equatable>(_ read: (PlacedClip) -> T) -> (value: T, mixed: Bool) {
        let first = read(clips[0])
        return (first, clips.dropFirst().contains { read($0) != first })
    }

    package func numericField(_ read: (PlacedClip) -> Double) -> (value: Double, mixed: Bool) {
        let first = read(clips[0])
        let mixed = clips.dropFirst().contains {
            let number = read($0)
            return number != first && abs(number - first) > 1e-9
        }
        return (first, mixed)
    }
}
