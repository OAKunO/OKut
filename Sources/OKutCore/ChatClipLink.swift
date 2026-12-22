import Foundation

/// A placement on the timeline as it appeared when the user sent a message.
package struct ChatClipLink: Codable, Identifiable, Equatable, Sendable {
    package enum Kind: String, Codable, CaseIterable, Sendable { case video, audio, text, image }

    package let id: UUID
    package let kind: Kind
    package let name: String
    package let trackID: UUID
    package let trackName: String
    package let startFrame: Int64
    package let endFrame: Int64  // Inclusive, like the AI segment editor.
}

extension Draft {
    package func chatClipLinks(for selection: Set<UUID>) -> [ChatClipLink] {
        guard !selection.isEmpty else { return [] }
        let assets = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let primary = tracks.prefix { !$0.isPrimary }.filter { $0.kind == .video }.count
        let grid = frameGrid
        var video = 0, audio = 0, text = 0
        var links: [ChatClipLink] = []
        for track in allTracks {
            let trackName: String
            switch track.kind {
            case .video:
                trackName = track.isPrimary ? "主轨" : (video < primary ? "上层 \(primary - video)" : "下层 \(video - primary)")
                video += 1
            case .audio:
                audio += 1
                trackName = "A\(audio)"
            case .text:
                text += 1
                trackName = "文本轨 \(text)"
            }
            for item in track.placements where selection.contains(item.id) {
                let asset = assets[item.clip.mediaID]
                let kind: ChatClipLink.Kind
                switch track.kind {
                case .audio: kind = .audio
                case .text: kind = .text
                case .video: kind = asset?.kind == .image ? .image : .video
                }
                let name = item.clip.textStyle?.content ?? item.clip.aiTitle ?? asset?.fileName ?? ""
                links.append(ChatClipLink(id: item.id, kind: kind,
                                          name: name.isEmpty ? (kind == .text ? "空文本" : "未命名片段") : name,
                                          trackID: track.id, trackName: trackName,
                                          startFrame: grid.atOrBefore(item.position) / grid.frameTicks,
                                          endFrame: grid.lastFrame(of: item.end) / grid.frameTicks))
            }
        }
        // Stable sort keeps the timeline's vertical order when placements start together.
        return links.sorted { $0.startFrame < $1.startFrame }
    }
}
