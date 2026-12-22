import AVFoundation
import CoreImage

/// Samples visible pixels in a keyed source or a rendered compound before canvas transforms.
package struct PreviewForegroundHitArea: Sendable {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let limit = 256
    private static let visibleAlpha: UInt8 = 32

    private let width: Int
    private let height: Int
    private let alpha: [UInt8]
    package let bounds: CGRect

    package static func load(media: Media, time: Int64, chroma: ChromaKeySettings?,
                             mask: VideoMaskSettings?, canvas: CGSize) async -> Self? {
        guard let url = media.url else { return nil }
        let bitmap: CGImage?
        if media.kind == .image {
            bitmap = StillImage.load(url, limit: limit)
        } else {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: limit, height: limit)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            bitmap = try? await generator.image(at: EditTime.cm(time)).image
        }
        guard let bitmap, !Task.isCancelled else { return nil }
        let source = CGSize(width: media.canvas.width, height: media.canvas.height)
        let pictureMask = mask?.image(in: VideoMaskSettings.referenceSize(source: source, canvas: canvas))
        return Self(image: CIImage(cgImage: bitmap), chroma: chroma, mask: pictureMask)
    }

    init?(image: CIImage, chroma: ChromaKeySettings?, mask: PictureMask? = nil) {
        let frame = image.extent
        guard !frame.isInfinite, frame.width >= 1, frame.height >= 1 else { return nil }
        let width = Int(frame.width), height = Int(frame.height)
        let bounds = CGRect(x: -Double(width) / 2, y: -Double(height) / 2, width: Double(width), height: Double(height))
        let centered = image.transformed(by: CGAffineTransform(translationX: bounds.minX - frame.minX, y: bounds.minY - frame.minY))
        let keyed = chroma.map { ChromaKeyLookup(settings: $0).apply(to: centered) } ?? centered
        let foreground = mask?.apply(to: keyed, in: bounds) ?? keyed
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            Self.context.render(foreground, toBitmap: $0.baseAddress!, rowBytes: width * 4, bounds: bounds,
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        let alpha = stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for (index, value) in alpha.enumerated() where value >= Self.visibleAlpha {
            let x = index % width, y = index / width
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        self.width = width
        self.height = height
        self.alpha = alpha
        self.bounds = CGRect(x: Double(minX) / Double(width), y: Double(minY) / Double(height),
                             width: Double(maxX - minX + 1) / Double(width), height: Double(maxY - minY + 1) / Double(height))
    }

    package func contains(_ point: CGPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        let x = min(width - 1, Int(point.x * Double(width)))
        let y = min(height - 1, Int(point.y * Double(height)))
        return alpha[y * width + x] >= Self.visibleAlpha
    }
}
