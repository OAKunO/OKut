import CoreImage
import CoreImage.CIFilterBuiltins

extension PerspectiveQuad {
    func render(_ layer: CIImage, source bounds: CGRect, canvas: CGSize) -> CIImage {
        func destination(_ pin: PerspectivePin) -> CGPoint {
            let p = self[pin]
            return CGPoint(x: p.x, y: canvas.height - p.y)
        }
        let image = layer.cropped(to: bounds)
        if isConvex {
            let filter = CIFilter.perspectiveTransform()
            filter.inputImage = image
            filter.topLeft = destination(.pinTopLeft)
            filter.topRight = destination(.pinTopRight)
            filter.bottomLeft = destination(.pinBottomLeft)
            filter.bottomRight = destination(.pinBottomRight)
            return filter.outputImage ?? .empty()
        }

        // Avoid a projection through infinity when the user pulls a corner across an edge.
        func source(_ pin: PerspectivePin) -> CGPoint {
            CGPoint(x: bounds.minX + pin.unit.x * bounds.width, y: bounds.maxY - pin.unit.y * bounds.height)
        }
        var result = CIImage.empty()
        for pins in triangles {
            let p = pins.map(destination)
            guard abs(Self.cross(p[0], p[1], p[2])) > 1e-7 else { continue }
            func basis(_ points: [CGPoint]) -> CGAffineTransform {
                CGAffineTransform(a: points[1].x-points[0].x, b: points[1].y-points[0].y,
                                  c: points[2].x-points[0].x, d: points[2].y-points[0].y,
                                  tx: points[0].x, ty: points[0].y)
            }
            let transformed = image.transformed(by: basis(pins.map(source)).inverted().concatenating(basis(p)))
            let dx = p[2].x-p[0].x, dy = p[2].y-p[0].y
            let sign = Self.cross(p[0], p[2], p[1]) > 0 ? 1.0 : -1.0
            let length = hypot(dx,dy)
            let edge = CIFilter.linearGradient()
            edge.point0 = p[0]
            edge.point1 = CGPoint(x: p[0].x-sign*dy/length*0.01, y: p[0].y+sign*dx/length*0.01)
            edge.color0 = .black
            edge.color1 = .white
            let blend = CIFilter.blendWithMask()
            blend.inputImage = transformed
            blend.backgroundImage = .empty()
            blend.maskImage = edge.outputImage?.cropped(to: transformed.extent)
            if let triangle = blend.outputImage { result = triangle.composited(over: result) }
        }
        return result
    }
}
