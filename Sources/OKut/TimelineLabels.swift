import AppKit
import CoreText
import SwiftUI

/// Timeline labels use fixed fonts. Rasterize each distinct label once at the window's backing scale.
@MainActor final class TimelineLabels {
    static let shared = TimelineLabels()

    enum Face: Int {
        case ruler, title, audio, duration, audioDuration

        var font: NSFont {
            switch self {
            case .ruler: .monospacedSystemFont(ofSize: 10, weight: .medium)
            case .duration, .audioDuration: .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            case .title, .audio: .systemFont(ofSize: 10, weight: .semibold)
            }
        }

        var color: Color {
            switch self {
            case .ruler: Style.muted
            case .title: Style.ink
            case .audio, .audioDuration: Style.audioInk
            case .duration: Style.secondary
            }
        }
    }

    final class Label {
        let width: CGFloat
        private let image: Image
        private let size: CGSize
        private let inset: CGFloat

        init(_ bitmap: CGImage, width: CGFloat, scale: CGFloat) {
            self.width = width
            image = Image(decorative: bitmap, scale: scale)
            size = CGSize(width: CGFloat(bitmap.width) / scale, height: CGFloat(bitmap.height) / scale)
            inset = 1 / scale
        }

        func draw(in context: GraphicsContext, x: CGFloat, midY: CGFloat) {
            context.draw(image, in: CGRect(x: x - inset, y: midY - size.height / 2,
                                           width: size.width, height: size.height))
        }
    }

    private let entries = NSCache<NSString, Label>()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private init() {
        entries.totalCostLimit = 8 * 1024 * 1024
        entries.countLimit = 1024
    }

    func label(_ text: String, face: Face, scale: CGFloat, maxWidth: CGFloat? = nil) -> Label? {
        if let maxWidth, let full = label(text, face: face, scale: scale), full.width <= maxWidth { return full }
        let widthLimit = maxWidth.map { floor($0 * scale) / scale }
        let key = "\(face.rawValue)/\(scale)/\(widthLimit ?? -1)/\(text)" as NSString
        if let cached = entries.object(forKey: key) { return cached }
        let attributes: [NSAttributedString.Key: Any] = [.font: face.font, .foregroundColor: NSColor(face.color)]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        if let widthLimit {
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            guard let truncated = CTLineCreateTruncatedLine(line, widthLimit, .middle, ellipsis) else { return nil }
            line = truncated
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let w = max(1, Int(ceil(width * scale)) + 2), h = max(1, Int(ceil((ascent + descent) * scale)) + 2)
        guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.textPosition = CGPoint(x: 1 / scale, y: (CGFloat(h) / scale - ascent + descent) / 2)
        CTLineDraw(line, bitmap)
        guard let image = bitmap.makeImage() else { return nil }
        let label = Label(image, width: width, scale: scale)
        entries.setObject(label, forKey: key, cost: image.bytesPerRow * h)
        return label
    }
}
