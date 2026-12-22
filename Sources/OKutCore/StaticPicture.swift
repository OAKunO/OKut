import Foundation
import CoreText
import CoreImage
import ImageIO

package struct TextCenterSnap: Equatable {
    package private(set) var x = false
    package private(set) var y = false

    package init() {}

    /// Translation and target are preview points. Keep each guide active beyond its capture distance.
    package mutating func translation(_ proposed: CGSize, toward center: CGSize) -> CGSize {
        x = abs(proposed.width - center.width) <= (x ? 12 : 7)
        y = abs(proposed.height - center.height) <= (y ? 12 : 7)
        return CGSize(width: x ? center.width : proposed.width, height: y ? center.height : proposed.height)
    }
}

public struct TextTransform: Codable, Hashable, Sendable {
    public static let scaleRange = VideoAdjustments.scaleRange
    public static let positionRange = VideoAdjustments.positionRange

    public let x: Double
    public let y: Double
    public let scale: Double

    public init(x: Double = 0, y: Double = 0, scale: Double = 100) {
        let position = Self.positionRange
        self.x = x.isFinite ? min(position.upperBound, max(position.lowerBound, x)) : 0
        self.y = y.isFinite ? min(position.upperBound, max(position.lowerBound, y)) : 0
        let range = Self.scaleRange
        self.scale = scale.isFinite ? min(range.upperBound, max(range.lowerBound, scale)) : 100
    }

    public func translated(by delta: CGSize) -> Self {
        Self(x: x + delta.width, y: y + delta.height, scale: scale)
    }

    /// Scale relative to the opposite handle, given in canvas coordinates with a top-left origin.
    public func resized(by factor: Double, from anchor: CGPoint, in canvas: CGSize) -> Self {
        let newScale = Self(scale: scale * factor).scale
        let ratio = newScale / scale
        let dx = canvas.width / 2 - anchor.x
        let dy = canvas.height / 2 - anchor.y
        return Self(x: (dx + x) * ratio - dx, y: (dy + y) * ratio - dy, scale: newScale)
    }

    fileprivate var ratio: Double { scale / 100 }

    fileprivate func mapping(in canvas: CGSize, verticalDirection: Double) -> CGAffineTransform {
        CGAffineTransform(a: ratio, b: 0, c: 0, d: ratio,
                          tx: canvas.width / 2 * (1 - ratio) + x,
                          ty: canvas.height / 2 * (1 - ratio) + y * verticalDirection)
    }
}

public struct TextStyle: Codable, Hashable, Sendable {
    package static let shadowStrengthRange = 0.0...100.0
    package static let boldStrengthRange = 0.0...100.0
    private static let defaultFontName = "PingFangSC-Medium"
    private static let defaultShadowStrength = 100.0
    // Older drafts use up to 300 in the stored field. Keep its scale on disk.
    private static let shadowStorageMultiplier = 3.0
    private static let defaultBoldStrength = 40.0

    public var content = "默认文本"
    public var fontFamily = ""
    public var fontSize = 72
    public var shadow = false
    private var shadowAmount: Double?
    private var boldEnabled: Bool?
    private var boldAmount: Double?
    private var opacityAmount: Double?
    private var placement: TextTransform?
    var captionTiming: CaptionTiming?

    public init() {}

    static func speechCaptionPreset(for canvas: Canvas) -> Self {
        var style = Self()
        let shortEdge = Double(min(canvas.width, canvas.height))
        style.fontSize = Int(min(1000, max(6, (155 * shortEdge / 2160).rounded())))
        style.shadow = true
        // Canvas Y grows downwards. The inspector displays this offset with the opposite sign.
        style.transform = TextTransform(y: 780 * Double(canvas.height) / 2160)
        return style
    }

    package var needsAppearanceLayer: Bool {
        (bold && boldStrength > 0 && boldStrength != Self.defaultBoldStrength)
            || (shadow && shadowStrength > 0 && shadowStrength != Self.defaultShadowStrength)
    }

    package var isSpeechCaption: Bool { captionTiming != nil }

    public var opacity: Double {
        get { Self.effectStrength(opacityAmount, baseline: 100, in: VideoAdjustments.opacityRange) }
        set {
            let value = Self.effectStrength(newValue, baseline: 100, in: VideoAdjustments.opacityRange)
            opacityAmount = value == 100 ? nil : value
        }
    }

    package var shadowStrength: Double {
        get {
            Self.effectStrength(shadowAmount.map { $0 / Self.shadowStorageMultiplier },
                                baseline: Self.defaultShadowStrength, in: Self.shadowStrengthRange)
        }
        set {
            let value = Self.effectStrength(newValue, baseline: Self.defaultShadowStrength, in: Self.shadowStrengthRange)
            shadowAmount = value * Self.shadowStorageMultiplier
        }
    }

    package var bold: Bool {
        get { boldEnabled == true }
        set { boldEnabled = newValue ? true : nil }
    }

    package var boldStrength: Double {
        get { Self.effectStrength(boldAmount, baseline: Self.defaultBoldStrength, in: Self.boldStrengthRange) }
        set { boldAmount = Self.effectStrength(newValue, baseline: Self.defaultBoldStrength, in: Self.boldStrengthRange) }
    }

    private static func effectStrength(_ amount: Double?, baseline: Double, in range: ClosedRange<Double>) -> Double {
        guard let amount, amount.isFinite else { return baseline }
        return min(range.upperBound, max(range.lowerBound, amount))
    }

    public var transform: TextTransform {
        get {
            guard let placement else { return TextTransform() }
            return TextTransform(x: placement.x, y: placement.y, scale: placement.scale)
        }
        set { placement = newValue == TextTransform() ? nil : newValue }
    }

    mutating func applyFormattingChanges(from before: Self, to after: Self) {
        if before.fontFamily != after.fontFamily { fontFamily = after.fontFamily }
        if before.fontSize != after.fontSize { fontSize = after.fontSize }
        if before.shadow != after.shadow { shadow = after.shadow }
        if before.shadowStrength != after.shadowStrength { shadowStrength = after.shadowStrength }
        if before.bold != after.bold { bold = after.bold }
        if before.boldStrength != after.boldStrength { boldStrength = after.boldStrength }
        if before.opacity != after.opacity { opacity = after.opacity }

        let start = before.transform, end = after.transform
        if start != end {
            let current = transform
            transform = TextTransform(x: start.x == end.x ? current.x : end.x,
                                      y: start.y == end.y ? current.y : end.y,
                                      scale: start.scale == end.scale ? current.scale : end.scale)
        }
    }

    public var label: String {
        let firstLine = content.split(whereSeparator: \.isNewline).first ?? ""
        return firstLine.trimmingCharacters(in: .whitespaces).isEmpty ? "文本" : String(firstLine.prefix(80))
    }

    /// Text ink bounds in canvas pixels, with the origin at the top left.
    public func bounds(in size: CGSize) -> CGRect? {
        appearance.inkBounds(in: size).map { previewRect($0, in: size) }
    }

    fileprivate func previewRect(_ rect: CGRect, in size: CGSize) -> CGRect {
        let topLeft = CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height)
        return topLeft.applying(transform.mapping(in: size, verticalDirection: 1))
    }

    var appearance: Appearance {
        Appearance(content: content, fontFamily: fontFamily, fontSize: fontSize,
                   shadowStrength: shadow ? shadowStrength / 100 : 0,
                   boldStroke: bold ? boldStrength * 0.10 : 0)
    }

    func place(_ raster: CIImage, in size: CGSize) -> CIImage {
        raster.transformed(by: transform.mapping(in: size, verticalDirection: -1))
            .applyingClipOpacity(opacity)
    }

    struct Appearance: Hashable {
        let content: String
        let fontFamily: String
        let fontSize: Int
        let shadowStrength: Double
        let boldStroke: Double
        private var pointSize: CGFloat { CGFloat(min(1000, max(6, fontSize))) }

        fileprivate func layout(in size: CGSize) -> Layout? {
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let fontName = fontFamily.isEmpty ? TextStyle.defaultFontName : fontFamily
            let font = CTFontCreateWithName(fontName as CFString, pointSize, nil)
            var alignment = CTTextAlignment.center
            let paragraph = withUnsafePointer(to: &alignment) {
                var settings = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)
                return CTParagraphStyleCreate(&settings, 1)
            }
            var attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
            ]
            if boldStroke > 0 {
                // Core Text interprets a negative stroke percentage as fill plus stroke.
                attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -boldStroke
            }
            let string = NSAttributedString(string: content, attributes: attributes)
            let setter = CTFramesetterCreateWithAttributedString(string)
            let width = floor(size.width * 0.88)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                                                                       CGSize(width: width, height: size.height), nil)
            let height = min(size.height, ceil(measured.height) + 2)
            guard width > 0, height > 0 else { return nil }
            let region = CGRect(x: 0, y: 0, width: width, height: height)
            let path = CGPath(rect: region, transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(), path, nil)
            guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return nil }
            var origins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            var glyphs = CGRect.null
            for (line, point) in zip(lines, origins) {
                let lineBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                let bounds = lineBounds.isEmpty ? CTLineGetBoundsWithOptions(line, []) : lineBounds
                if !bounds.isEmpty { glyphs = glyphs.union(bounds.offsetBy(dx: point.x, dy: point.y)) }
            }
            guard !glyphs.isEmpty, !glyphs.isNull else { return nil }
            let origin = CGPoint(x: (size.width - width) / 2, y: (size.height - height) / 2)
            let strokeRadius = pointSize * boldStroke / 200
            return Layout(frame: frame, ink: glyphs.insetBy(dx: -strokeRadius, dy: -strokeRadius), origin: origin)
        }

        fileprivate func inkBounds(in size: CGSize) -> CGRect? {
            layout(in: size).map { $0.ink.offsetBy(dx: $0.origin.x, dy: $0.origin.y) }
        }

        func raster(in size: CGSize, detail: Double, centerOnInk: Bool = false) -> CIImage? {
            guard let layout = layout(in: size), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let shadowPadding = shadowStrength > 0 ? ceil(pointSize * 0.26) : 0
            let padding = shadowPadding + 2
            let bounds = layout.ink.insetBy(dx: -padding, dy: -padding).integral
            let resolution = min(detail, sqrt(24_000_000 / (bounds.width * bounds.height)))
            guard let context = CGContext(data: nil, width: Int(ceil(bounds.width * resolution)),
                                          height: Int(ceil(bounds.height * resolution)), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.scaleBy(x: resolution, y: resolution)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.setLineJoin(.round)
            if shadowStrength > 0 {
                let pixels = pointSize * resolution
                // A tight pass darkens the edge; a softer offset pass adds depth below it.
                context.setShadow(offset: .zero, blur: pixels * 0.066,
                                  color: CGColor(gray: 0, alpha: 0.99 * shadowStrength))
                CTFrameDraw(layout.frame, context)
                context.setShadow(offset: CGSize(width: pixels * 0.047, height: -pixels * 0.070),
                                  blur: pixels * 0.067, color: CGColor(gray: 0, alpha: 0.96 * shadowStrength))
            }
            CTFrameDraw(layout.frame, context)
            let origin = centerOnInk ? CGPoint(x: -layout.ink.midX, y: -layout.ink.midY) : layout.origin
            return context.makeImage().map {
                let map = CGAffineTransform(scaleX: 1 / resolution, y: 1 / resolution)
                    .concatenating(CGAffineTransform(translationX: bounds.minX + origin.x,
                                                     y: bounds.minY + origin.y))
                return CIImage(cgImage: $0).transformed(by: map)
            }
        }
    }

    fileprivate struct Layout {
        let frame: CTFrame
        let ink: CGRect
        let origin: CGPoint
    }
}

/// Cache the current glyph bounds per lane for hit testing and drag handles.
@MainActor package final class PreviewTextBounds {
    private var size = CGSize.zero
    private var lanes: [UUID: (appearance: TextStyle.Appearance, ink: CGRect?)] = [:]

    package init() {}

    package func bounds(on track: UUID, style: TextStyle, canvas: CGSize) -> CGRect? {
        if size != canvas { lanes.removeAll(); size = canvas }
        let appearance = style.appearance
        if lanes[track]?.appearance != appearance {
            lanes[track] = (appearance, appearance.inkBounds(in: canvas))
        }
        return lanes[track]?.ink.map { style.previewRect($0, in: canvas) }
    }
}

enum StillImage {
    static func load(_ url: URL, limit: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return thumbnail(source, limit: limit)
    }

    private static func thumbnail(_ source: CGImageSource, limit: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ] as CFDictionary)
    }

    static func dimensions(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
              thumbnail(source, limit: 160) != nil else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}
