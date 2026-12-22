import CoreImage
import CoreImage.CIFilterBuiltins

package struct VideoMaskSettings: Codable, Equatable, Sendable {
    package enum Shape: String, Codable, CaseIterable, Sendable {
        case linear, circle, rectangle, mirror, triangle, text
    }

    package static let positionRange = VideoAdjustments.positionRange
    package static let sizeRange = 1.0...200.0
    package static let rotationRange = -180.0...180.0
    package static let featherRange = 0.0...50.0

    package var shape: Shape
    private var pixelPosition: PicturePosition?
    // Earlier drafts stored the X and Y offsets as percentages of the fitted clip.
    private var x: Double?
    private var y: Double?
    package var width: Double
    package var height = 56.0
    package var rotation = 0.0
    package var feather = 0.0
    package var inverted = false
    package var text = "文字"

    package init(shape: Shape) {
        self.shape = shape
        width = shape == .text || shape == .mirror ? 36 : 56
    }

    package static func referenceSize(source: CGSize, canvas: CGSize) -> CGSize {
        let scale = min(canvas.width / source.width, canvas.height / source.height)
        return CGSize(width: source.width * scale, height: source.height * scale)
    }

    package func position(in size: CGSize) -> PicturePosition {
        if let pixelPosition {
            return PicturePosition(x: Self.clamp(pixelPosition.x, to: Self.positionRange),
                                   y: Self.clamp(pixelPosition.y, to: Self.positionRange))
        }
        let percent = -150.0...150.0
        return PicturePosition(x: size.width * Self.clamp(x ?? 0, to: percent) / 100,
                               y: size.height * Self.clamp(y ?? 0, to: percent) / 100)
    }

    package mutating func setPosition(_ value: PicturePosition) {
        let position = PicturePosition(x: Self.clamp(value.x, to: Self.positionRange),
                                       y: Self.clamp(value.y, to: Self.positionRange))
        pixelPosition = position == PicturePosition() ? nil : position
        x = nil
        y = nil
    }

    func image(in size: CGSize) -> PictureMask {
        let shortSide = min(size.width, size.height)
        let widthRatio = Self.clamp(width, to: Self.sizeRange) / 100
        let heightRatio = Self.clamp(height, to: Self.sizeRange) / 100
        let softness = shortSide * Self.clamp(feather, to: Self.featherRange) / 100
        let width = size.width * widthRatio
        let height = size.height * heightRatio
        let bounds = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
        let image: CIImage
        switch shape {
        case .linear:
            image = Self.edge(at: 0, transition: softness)
        case .mirror:
            let edge = Self.edge(at: -shortSide * widthRatio / 2, transition: softness)
            let opposite = edge.transformed(by: CGAffineTransform(scaleX: 1, y: -1))
            image = Self.clipping(edge, with: opposite)
        case .circle:
            let radius = shortSide * widthRatio / 2
            let filter = CIFilter.roundedRectangleGenerator()
            filter.extent = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
            filter.radius = Float(radius)
            filter.color = .white
            image = Self.softened(filter.outputImage ?? .empty(), by: softness)
        case .rectangle:
            image = Self.softened(CIImage(color: .white).cropped(to: bounds), by: softness)
        case .triangle:
            image = Self.softened(Self.triangle(in: bounds), by: softness)
        case .text:
            let designScale = shortSide / 500
            var style = TextStyle()
            style.content = text
            style.fontSize = Int((500 * widthRatio).rounded())
            let designSize = CGSize(width: size.width / designScale, height: size.height / designScale * 2)
            let glyphs = style.appearance.raster(in: designSize, detail: max(1, designScale), centerOnInk: true) ?? .empty()
            image = Self.softened(glyphs.transformed(by: CGAffineTransform(scaleX: designScale, y: designScale)), by: softness)
        }
        let position = position(in: size)
        let placement = CGAffineTransform(rotationAngle: -Self.clamp(rotation, to: Self.rotationRange) * .pi / 180)
            .concatenating(CGAffineTransform(translationX: position.x, y: position.y))
        let placed = image.transformed(by: placement)
        guard inverted else { return PictureMask(image: placed, referenceSize: size) }
        let inverse = CIFilter.sourceOutCompositing()
        inverse.inputImage = CIImage(color: .white)
        inverse.backgroundImage = placed
        return PictureMask(image: inverse.outputImage ?? placed, referenceSize: size)
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value.isFinite ? value : 0))
    }

    private static func edge(at y: CGFloat, transition: CGFloat) -> CIImage {
        let half = max(0.5, transition / 2)
        let gradient = CIFilter.linearGradient()
        gradient.point0 = CGPoint(x: 0, y: y - half)
        gradient.point1 = CGPoint(x: 0, y: y + half)
        gradient.color0 = .clear
        gradient.color1 = .white
        return gradient.outputImage ?? .empty()
    }

    private static func softened(_ image: CIImage, by width: CGFloat) -> CIImage {
        width > 0 && !image.extent.isEmpty ? image.applyingGaussianBlur(sigma: width / 3) : image
    }

    private static func triangle(in bounds: CGRect) -> CIImage {
        let resolution = min(2, 2048 / max(bounds.width, bounds.height))
        let width = Int(ceil(bounds.width * resolution))
        let height = Int(ceil(bounds.height * resolution))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .empty() }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.move(to: CGPoint(x: 0, y: 0))
        context.addLine(to: CGPoint(x: width, y: 0))
        context.addLine(to: CGPoint(x: Double(width) / 2, y: Double(height)))
        context.closePath()
        context.fillPath()
        guard let bitmap = context.makeImage() else { return .empty() }
        return CIImage(cgImage: bitmap)
            .transformed(by: CGAffineTransform(scaleX: bounds.width / Double(width), y: bounds.height / Double(height)))
            .transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
    }

    fileprivate static func clipping(_ foreground: CIImage, with mask: CIImage) -> CIImage {
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = foreground
        blend.backgroundImage = .empty()
        blend.maskImage = mask
        return blend.outputImage ?? foreground
    }
}

struct PictureMask: Sendable {
    let image: CIImage
    let referenceSize: CGSize

    func apply(to layer: CIImage, in bounds: CGRect) -> CIImage {
        let scale = CGAffineTransform(scaleX: bounds.width / referenceSize.width, y: bounds.height / referenceSize.height)
        let mask = image.transformed(by: scale).cropped(to: bounds)
        return VideoMaskSettings.clipping(layer, with: mask).cropped(to: bounds)
    }
}
