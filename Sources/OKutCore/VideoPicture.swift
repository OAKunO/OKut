import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import VideoToolbox

extension CIImage {
    /// Multiply the existing alpha, including antialiased glyphs, shadows and mask edges.
    func applyingClipOpacity(_ percent: Double) -> CIImage {
        guard percent < 100 else { return self }
        guard percent > 0 else { return .empty() }
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = self
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: percent / 100)
        return matrix.outputImage ?? self
    }
}

struct PictureLayer: Sendable {
    enum Source: Sendable {
        case video(CMPersistentTrackID)
        case image(CIImage)
        case text
    }

    let source: Source
    let clipID: UUID
    var position: Int64
    let sourceSize: CGSize
    let sourceTransform: CGAffineTransform
    var replacesBackground = false

    var trackID: CMPersistentTrackID? {
        if case .video(let id) = source { return id }
        return nil
    }

    var orientedBounds: CGRect {
        CGRect(origin: .zero, size: sourceSize).applying(sourceTransform).standardized
    }

    func fittedTransform(in canvas: CGSize) -> CGAffineTransform {
        let bounds = orientedBounds
        let scale = min(canvas.width / bounds.width, canvas.height / bounds.height)
        return normalizedTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (canvas.width - bounds.width * scale) / 2,
                                             y: (canvas.height - bounds.height * scale) / 2))
    }

    private var normalizedTransform: CGAffineTransform {
        sourceTransform.concatenating(CGAffineTransform(translationX: -orientedBounds.minX, y: -orientedBounds.minY))
    }

    func makeMask(_ settings: VideoMaskSettings, in canvas: CGSize) -> PictureMask {
        settings.image(in: VideoMaskSettings.referenceSize(source: orientedBounds.size, canvas: canvas))
    }

    func image(_ source: CIImage, at time: Int64, in canvas: CGSize, settings: VideoAdjustments,
               chromaKey: ChromaKeyLookup?, mask: PictureMask?, frame: Int64 = 0) -> CIImage {
        let values = settings.sample(at: time - position)
        guard values.opacity > 0 else { return .empty() }
        let keyed = chromaKey?.apply(to: source) ?? source
        let image = settings.gradedImage(keyed, at: time - position, frame: frame)
        let oriented = orientedBounds.size
        let size = values.size(source: oriented, canvas: canvas)
        // AV track transforms use a top-left origin. Core Image works from the bottom left.
        let mapping = CGAffineTransform(scaleX: sourceSize.width / image.extent.width,
                                         y: -sourceSize.height / image.extent.height)
            .concatenating(CGAffineTransform(translationX: 0, y: sourceSize.height))
            .concatenating(normalizedTransform)
            .concatenating(CGAffineTransform(scaleX: size.width / oriented.width, y: -size.height / oriented.height))
            .concatenating(CGAffineTransform(translationX: -size.width / 2, y: size.height / 2))
        let bounds = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        var layer = image.transformed(by: mapping).cropped(to: bounds)
        if values.blur > 0 {
            // At 100%, the radius is 5% of the shorter canvas edge, independent of the clip's zoom.
            let radius = min(canvas.width, canvas.height) * min(values.blur, 100) / 2000
            layer = layer.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: bounds)
        }
        if let mask = roundedMask(in: bounds, corners: values.corners) {
            let blend = CIFilter.blendWithAlphaMask()
            blend.inputImage = layer
            blend.backgroundImage = CIImage.empty()
            blend.maskImage = mask
            layer = blend.outputImage ?? layer
        }
        if let mask { layer = mask.apply(to: layer, in: bounds) }
        if settings.perspective.affectsPicture {
            let quad = settings.quad(at: time - position, source: oriented, canvas: canvas)
            layer = quad.render(layer, source: bounds, canvas: canvas)
        } else {
            let placement = CGAffineTransform(rotationAngle: -values.rotation * .pi / 180)
                .concatenating(CGAffineTransform(translationX: canvas.width / 2 + values.position.x,
                                                 y: canvas.height / 2 - values.position.y))
            layer = layer.transformed(by: placement)
        }
        // A full AI picture includes its black canvas. Fade both together.
        if replacesBackground && settings.changesOpacity {
            layer = layer.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: canvas)))
        }
        return layer.applyingClipOpacity(values.opacity)
    }

    private func roundedMask(in bounds: CGRect, corners: PictureCorners) -> CIImage? {
        let limit = min(bounds.width, bounds.height) / 2
        let radii = [corners.topLeft, corners.topRight, corners.bottomLeft, corners.bottomRight].map { min(limit, $0) }
        guard let largest = radii.max(), largest > 0 else { return nil }

        func mask(radius: Double) -> CIImage {
            if radius == 0 { return CIImage(color: .white).cropped(to: bounds) }
            let filter = CIFilter.roundedRectangleGenerator()
            filter.extent = bounds
            filter.radius = Float(radius)
            filter.color = .white
            return filter.outputImage ?? CIImage(color: .white).cropped(to: bounds)
        }

        var result = mask(radius: largest)
        for (index, radius) in radii.enumerated() where radius < largest {
            let patch = CGRect(x: index.isMultiple(of: 2) ? bounds.minX : bounds.maxX - largest,
                               y: index < 2 ? bounds.maxY - largest : bounds.minY,
                               width: largest, height: largest)
            result = mask(radius: radius).cropped(to: patch).composited(over: result)
        }
        return result
    }
}

/// Caption bitmaps survive timing edits in the same editor. Layout depends on canvas size.
package final class PreviewRasterCache: @unchecked Sendable {
    package init() {}
    fileprivate let lock = NSLock()
    fileprivate var size = CGSize.zero
    fileprivate var titles: [TextStyle.Appearance: CIImage] = [:]
    fileprivate var chroma: [ChromaKeySettings: ChromaKeyLookup] = [:]
}

struct VideoPicture {
    struct Span {
        let range: CMTimeRange
        let layers: [PictureLayer]
        var hasOpaqueBase = false
        var coveredVideoTracks: [CMPersistentTrackID] = []

        // Inspector edits reuse the timeline. Don't discard underlying sources until
        // we know the current opacity of every replacement in this span.
        func visible(using adjustments: [UUID: VideoAdjustments]) -> Self {
            guard let base = layers.firstIndex(where: {
                $0.replacesBackground && adjustments[$0.clipID]?.changesOpacity != true
            }) else { return self }
            return Self(range: range, layers: Array(layers[...base]), hasOpaqueBase: true,
                        coveredVideoTracks: layers.dropFirst(base + 1).compactMap(\.trackID))
        }
    }

    struct Settings: Equatable {
        let adjustments: [UUID: VideoAdjustments]
        let titles: [UUID: TextStyle]
    }

    let canvas: Canvas
    var spans: [Span] = []
    private(set) var hasReplacements = false
    let sourceLayers: [UUID: PictureLayer]
    let nativePreview: Bool
    let timingID: CMPersistentTrackID?
    let hasCompound: Bool
    let previewRasters: PreviewRasterCache

    private struct LayerChange {
        var ending: [Int] = []
        var starting: [Int: PictureLayer] = [:]
    }

    mutating func updateTiming(from draft: Draft) {
        hasReplacements = false
        var changes: [Int64: LayerChange] = [0: LayerChange()]
        changes[draft.duration] = LayerChange()
        for (rank, track) in draft.tracks.enumerated() {
            for clip in track.placements {
                guard var layer = sourceLayers[clip.id] else { continue }
                if layer.replacesBackground { hasReplacements = true }
                layer.position = clip.position
                changes[clip.position, default: LayerChange()].starting[rank] = layer
                changes[clip.end, default: LayerChange()].ending.append(rank)
            }
        }
        let boundaries = changes.keys.sorted()
        var active: [Int: PictureLayer] = [:]
        spans = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            if let change = changes[start] {
                for rank in change.ending { active.removeValue(forKey: rank) }
                for (rank, layer) in change.starting { active[rank] = layer }
            }

            let range = CMTimeRange(start: EditTime.cm(start), duration: EditTime.cm(end - start))
            spans.append(Span(range: range, layers: active.keys.sorted().compactMap { active[$0] }))
        }
    }

    static func settings(in draft: Draft) -> Settings {
        let placements = draft.tracks.flatMap(\.placements)
        let adjustments = Dictionary(placements.compactMap { clip in
            clip.clip.videoAdjustments.flatMap { $0.affectsPicture ? (clip.id, $0) : nil }
        }, uniquingKeysWith: { first, _ in first })
        let titles = Dictionary(placements.compactMap { clip in
            clip.clip.textStyle.map { (clip.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return Settings(adjustments: adjustments, titles: titles)
    }

    func composition(settings: Settings, preview: Bool, transparent: Bool = false, timelineOffset: Int64 = 0) -> AVVideoComposition? {
        if preview && nativePreview && settings.adjustments.isEmpty { return nil }

        let size = CGSize(width: canvas.width, height: canvas.height)
        let picture = AVMutableVideoComposition()
        picture.renderSize = size
        picture.frameDuration = EditTime.cm(canvas.frameTicks)
        if preview {
            picture.renderScale = Float(min(1, 1920 / max(size.width, size.height)))
        }
        let spans = hasReplacements ? self.spans.map { $0.visible(using: settings.adjustments) } : self.spans
        let keepCoveredVideoReady = preview && spans.contains { !$0.coveredVideoTracks.isEmpty }
        if settings.adjustments.isEmpty && timingID == nil && !transparent && !hasCompound && !keepCoveredVideoReady {
            picture.instructions = spans.map { span in
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = span.range
                instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
                instruction.layerInstructions = span.layers.compactMap { layer in
                    guard let trackID = layer.trackID else { return nil }
                    let item = AVMutableVideoCompositionLayerInstruction()
                    item.trackID = trackID
                    item.setTransform(layer.fittedTransform(in: size), at: span.range.start)
                    return item
                }
                return instruction
            }
        } else {
            picture.customVideoCompositorClass = PictureCompositor.self
            picture.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            picture.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            picture.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            let prior = previewRasters.lock.withLock {
                (previewRasters.size == size ? previewRasters.titles : [:], previewRasters.chroma)
            }
            var cache: [ChromaKeySettings: ChromaKeyLookup] = [:]
            var keys: [UUID: ChromaKeyLookup] = [:]
            for (clip, adjustment) in settings.adjustments {
                guard let key = adjustment.chromaKey, key.enabled else { continue }
                let lookup = cache[key] ?? (preview ? prior.1[key] : nil) ?? ChromaKeyLookup(settings: key)
                cache[key] = lookup
                keys[clip] = lookup
            }
            var titleImages: [UUID: CIImage] = [:]
            var cachedTitles: [TextStyle.Appearance: CIImage] = [:]
            for (id, title) in settings.titles {
                let bitmap: CIImage?
                let appearance = title.appearance
                if preview {
                    bitmap = cachedTitles[appearance] ?? prior.0[appearance]
                        ?? appearance.raster(in: size, detail: 2)
                    cachedTitles[appearance] = bitmap
                } else {
                    bitmap = appearance.raster(in: size, detail: max(1, title.transform.scale / 100))
                }
                titleImages[id] = bitmap.map { title.place($0, in: size) }
            }
            if preview {
                previewRasters.lock.withLock {
                    previewRasters.size = size
                    previewRasters.titles = cachedTitles
                    previewRasters.chroma = cache
                }
            }
            let maskSettings = settings.adjustments.compactMapValues(\.mask)
            var masks: [UUID: PictureMask] = [:]
            if !maskSettings.isEmpty {
                for span in spans {
                    for layer in span.layers where masks[layer.clipID] == nil {
                        if let mask = maskSettings[layer.clipID] {
                            masks[layer.clipID] = layer.makeMask(mask, in: size)
                        }
                    }
                }
            }
            picture.instructions = spans.map {
                PictureInstruction(span: $0, canvas: size, settings: settings.adjustments, chromaKeys: keys,
                                   masks: masks, titleImages: titleImages, timingID: timingID, preview: preview,
                                   transparent: transparent && !$0.hasOpaqueBase, timelineOffset: timelineOffset)
            }
        }
        return picture
    }
}

private final class PictureInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let transparent: Bool
    let timelineOffset: Int64
    let enablePostProcessing = false
    let containsTweening = true
    private let sourceIDs: [CMPersistentTrackID]
    var requiredSourceTrackIDs: [NSValue]? { sourceIDs.map { NSNumber(value: $0) } }
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let layers: [PictureLayer]
    let canvas: CGSize
    let settings: [UUID: VideoAdjustments]
    let chromaKeys: [UUID: ChromaKeyLookup]
    let masks: [UUID: PictureMask]
    let titleImages: [UUID: CIImage]

    init(span: VideoPicture.Span, canvas: CGSize, settings: [UUID: VideoAdjustments], chromaKeys: [UUID: ChromaKeyLookup],
         masks: [UUID: PictureMask], titleImages: [UUID: CIImage], timingID: CMPersistentTrackID?, preview: Bool, transparent: Bool, timelineOffset: Int64) {
        self.timelineOffset = timelineOffset
        self.transparent = transparent
        timeRange = span.range
        layers = span.layers
        self.canvas = canvas
        self.settings = settings
        self.chromaKeys = chromaKeys
        self.masks = masks
        self.titleImages = titleImages
        let videos = span.layers.compactMap(\.trackID)
        // Keep AVPlayer decoding covered footage across a full-picture cut. Waking a
        // dormant track on the reveal can leave the last overlay frame onscreen.
        let visible = videos.isEmpty ? timingID.map { [$0] } ?? [] : videos
        sourceIDs = preview ? visible + span.coveredVideoTracks : visible
    }
}

private final class PictureCompositor: NSObject, AVVideoCompositing {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)
    private let alphaFrames = AlphaFrameDecoder()

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8VideoRange_8A_TriPlanar,
                                                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                     kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                     kCVPixelFormatType_32BGRA]]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? PictureInstruction,
              let buffer = request.renderContext.newPixelBuffer() else {
            request.finish(with: MediaError.exportUnavailable)
            return
        }
        let size = instruction.canvas
        let time = EditTime.ticks(request.compositionTime)
        var frame = CIImage(color: instruction.transparent ? .clear : .black)
        let frameIndex = (time + instruction.timelineOffset) / max(1, EditTime.ticks(request.renderContext.videoComposition.frameDuration))
        for layer in instruction.layers.reversed() {
            let source: CIImage
            switch layer.source {
            case .video(let id):
                guard let buffer = request.sourceFrame(byTrackID: id) else { continue }
                if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8VideoRange_8A_TriPlanar {
                    guard let image = alphaFrames.image(from: buffer) else {
                        request.finish(with: MediaError.exportUnavailable)
                        return
                    }
                    source = image
                } else {
                    source = CIImage(cvPixelBuffer: buffer)
                }
            case .image(let image):
                source = image
            case .text:
                if let title = instruction.titleImages[layer.clipID] { frame = title.composited(over: frame) }
                continue
            }
            let settings = instruction.settings[layer.clipID] ?? VideoAdjustments()
            frame = layer.image(source, at: time, in: size, settings: settings,
                                chromaKey: instruction.chromaKeys[layer.clipID],
                                mask: instruction.masks[layer.clipID], frame: frameIndex).composited(over: frame)
        }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let output = frame.transformed(by: CGAffineTransform(scaleX: bounds.width / size.width, y: bounds.height / size.height))
        context.render(output, to: buffer, bounds: bounds, colorSpace: colorSpace)
        request.finish(withComposedVideoFrame: buffer)
    }
}

// Core Image cannot sample the native HEVC color-plus-alpha buffer directly.
// Keep ordinary video in its native format and convert only the alpha frames.
private final class AlphaFrameDecoder {
    private let lock = NSLock()
    private let transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero

    init() {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        transfer = session
    }

    func image(from buffer: CVPixelBuffer) -> CIImage? {
        lock.withLock {
            guard let transfer else { return nil }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            let dimensions = CGSize(width: width, height: height)
            if pool == nil || size != dimensions {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey: [:]
                ]
                guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
                size = dimensions
            }
            var output: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
                  let output, VTPixelTransferSessionTransferImage(transfer, from: buffer, to: output) == noErr else { return nil }
            // The intermediate is encoded in BT.709. Inferring an HDTV display profile here
            // would apply its transfer curve a second time when the enclosing timeline renders.
            if CVBufferCopyAttachment(output, kCVImageBufferTransferFunctionKey, nil) as? String == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
               let space = CGColorSpace(name: CGColorSpace.itur_709) {
                return CIImage(cvPixelBuffer: output, options: [.colorSpace: space])
            }
            return CIImage(cvPixelBuffer: output)
        }
    }
}
