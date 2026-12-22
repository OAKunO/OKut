import OKutCore
import SwiftUI
import UniformTypeIdentifiers

enum Style {
    static let speechCaptionIcon = "mic.fill"
    static let audioLane = Color(red: 0.949, green: 0.966, blue: 0.940)
    static let audioFill = Color(red: 0.864, green: 0.924, blue: 0.846)
    static let audioHeader = Color(red: 0.803, green: 0.885, blue: 0.783)
    static let audioStroke = Color(red: 0.656, green: 0.757, blue: 0.642)
    static let audioWave = Color(red: 0.296, green: 0.489, blue: 0.320)
    static let audioInk = Color(red: 0.212, green: 0.360, blue: 0.234)
    static let textFill = Color(red: 0.925, green: 0.891, blue: 0.962)
    static let textAccent = Color(red: 0.496, green: 0.348, blue: 0.647)
    static let aiVideoFill = Color(red: 0.984, green: 0.903, blue: 0.934)
    static let aiVideoHeader = Color(red: 0.974, green: 0.824, blue: 0.884)
    static let aiVideoStroke = Color(red: 0.849, green: 0.560, blue: 0.680)
    static let aiVideoAccent = Color(red: 0.613, green: 0.239, blue: 0.397)
    static let paper = Color(red: 0.996, green: 0.991, blue: 0.978)
    static let white = Color(red: 1, green: 0.999, blue: 0.995)
    static let cream = Color(red: 0.972, green: 0.959, blue: 0.932)
    static let surface = Color(red: 0.987, green: 0.980, blue: 0.960)
    static let line = Color(red: 0.907, green: 0.890, blue: 0.854)
    static let lineStrong = Color(red: 0.871, green: 0.846, blue: 0.798)
    static let handle = Color(red: 0.782, green: 0.740, blue: 0.672)
    static let trimGrip = Color(white: 0.38)
    static let timelineDragOpacity = 0.35
    static let trimPreviewOpacity = 0.84
    static let trimPreviewUnderlay = Color.white.opacity(0.38)
    static let ink = Color(red: 0.157, green: 0.135, blue: 0.107)
    static let secondary = Color(red: 0.400, green: 0.359, blue: 0.306)
    static let muted = Color(red: 0.469, green: 0.421, blue: 0.350)
    static let warm = Color(red: 0.960, green: 0.876, blue: 0.691)
    static let softGold = Color(red: 0.984, green: 0.941, blue: 0.836)
    static let gold = Color(red: 0.623, green: 0.373, blue: 0.125)
    static let warning = Color(red: 0.658, green: 0.249, blue: 0.160)

    static let compoundFill = Color(red: 0.86, green: 0.92, blue: 0.98)
    static let compoundHeader = Color(red: 0.75, green: 0.86, blue: 0.96)
    static let compoundStroke = Color(red: 0.50, green: 0.66, blue: 0.81)
    static let compoundAccent = Color(red: 0.15, green: 0.34, blue: 0.54)

    enum VideoTint {
        case standard, aiVideo, compound

        init(_ media: Media?) {
            if media?.isCompound == true { self = .compound }
            else if media?.aiSegmentNumber != nil { self = .aiVideo }
            else { self = .standard }
        }
    }

    static func timelineColors(for kind: TimelineTrack.Kind, videoTint: VideoTint = .standard)
        -> (fill: Color, accent: Color) {
        switch kind {
        case .video:
            switch videoTint {
            case .standard: return (softGold, gold)
            case .aiVideo: return (aiVideoFill, aiVideoAccent)
            case .compound: return (compoundFill, compoundAccent)
            }
        case .text: return (textFill, textAccent)
        case .audio: return (audioFill, audioWave)
        }
    }

    static func timecode(_ ticks: Int64, canvas: OKutCore.Canvas) -> String {
        let totalFrames = max(0, ticks) / canvas.frameTicks
        let nominalFPS = max(1, Int64(canvas.frameRate.rounded()))
        let seconds = totalFrames / nominalFPS
        let frames = totalFrames % nominalFPS
        return String(format: "%02lld:%02lld:%02lld:%02lld", seconds / 3600, (seconds / 60) % 60, seconds % 60, frames)
    }

    static func duration(_ ticks: Int64) -> String {
        let millis = Int64((EditTime.seconds(ticks) * 1000).rounded())
        let seconds = millis / 1000
        let decimals = millis % 1000
        if seconds >= 3600 { return String(format: "%lld:%02lld:%02lld.%03lld", seconds / 3600, (seconds / 60) % 60, seconds % 60, decimals) }
        return String(format: "%02lld:%02lld.%03lld", seconds / 60, seconds % 60, decimals)
    }
}

extension View {
    func workspacePanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return background(Style.white)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Style.line.opacity(0.8), lineWidth: 1).allowsHitTesting(false) }
    }
}

struct WarmButtonStyle: ButtonStyle {
    var prominent = false
    var horizontalPadding: CGFloat = 11
    var fill = Style.surface
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(enabled ? Style.ink : Style.muted)
            .lineLimit(1)
            .padding(.horizontal, horizontalPadding)
            .frame(height: 30)
            .background(prominent && enabled ? Style.warm : fill, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(prominent && enabled ? Style.warm : Style.line, lineWidth: 1) }
            .opacity(configuration.isPressed ? 0.73 : (enabled ? 1 : 0.78))
    }
}

struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(enabled ? Style.secondary : Style.handle)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(configuration.isPressed ? Style.cream : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct PanelTitle<Content: View>: View {
    let title: String
    var icon: String
    @ViewBuilder var trailing: Content

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Style.muted)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Style.ink)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 15)
        .frame(height: 39)
    }
}

struct PanelTabs<Item: RawRepresentable & Hashable>: View where Item.RawValue == String {
    let items: [Item]
    let active: Item
    let select: (Item) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items, id: \.self) { item in
                Button { select(item) } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11, weight: active == item ? .semibold : .medium))
                        .foregroundStyle(active == item ? Style.ink : Style.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 25)
                        .background(active == item ? Style.softGold : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active == item ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 15)
        .padding(.top, 10)
    }
}

struct FileFrame: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Style.softGold)
                .rotationEffect(.degrees(-9))
                .frame(width: 53, height: 43)
                .offset(x: -4, y: 2)
            RoundedRectangle(cornerRadius: 10)
                .fill(Style.paper)
                .strokeBorder(Style.lineStrong, lineWidth: 1)
                .frame(width: 53, height: 43)
                .rotationEffect(.degrees(7))
                .offset(x: 4, y: -2)
            Image(systemName: "film")
                .font(.system(size: 21, weight: .regular))
                .foregroundStyle(Style.gold)
                .offset(x: 3)
        }
        .frame(width: 66, height: 56)
        .accessibilityHidden(true)
    }
}

struct Thumb: View {
    let image: CGImage?
    var fallbackIcon = "film"

    var body: some View {
        GeometryReader { geometry in
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            } else {
                Style.cream
                    .overlay {
                        Image(systemName: fallbackIcon)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Style.handle)
                    }
            }
        }
        .accessibilityHidden(true)
    }
}

extension View {
    func mediaFileDrop(isTargeted: Binding<Bool>, receive: @escaping ([URL], CGPoint) -> Void) -> some View {
        onDrop(of: [.fileURL], isTargeted: isTargeted) { providers, location in
            let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
            guard !files.isEmpty else { return false }
            let group = DispatchGroup()
            var urls = [URL?](repeating: nil, count: files.count)
            for (index, provider) in files.enumerated() {
                group.enter()
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    DispatchQueue.main.async {
                        urls[index] = url
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) { receive(urls.compactMap { $0 }, location) }
            return true
        }
    }
}


extension Media.Kind {
    var icon: String {
        switch self {
        case .video: return "film"
        case .aiPlaceholder: return "sparkles"
        case .image: return "photo"
        case .audio: return "waveform"
        case .text: return "text.alignleft"
        }
    }

    var title: String {
        switch self {
        case .video: return "视频"
        case .aiPlaceholder: return "AI 占位"
        case .image: return "图片"
        case .audio: return "音频"
        case .text: return "文本"
        }
    }
}
