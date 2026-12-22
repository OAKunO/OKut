import CoreImage
import CoreImage.CIFilterBuiltins

extension ColorGrade {
    /// Evaluate in display RGB so pivot points, luma ranges and .cube input domains match the controls.
    func apply(to source: CIImage, at time: Int64, frame: Int64) -> CIImage {
        guard enabled else { return source }
        func amount(_ parameter: GradeParameter) -> CGFloat {
            let range = parameter.range
            return min(range.upperBound, max(range.lowerBound, self[parameter].value(at: time))) / 100
        }
        let color = CIVector(x: amount(.temperature), y: amount(.tint), z: amount(.saturation), w: amount(.vibrance))
        let light = CIVector(x: amount(.brightness), y: amount(.contrast), z: amount(.highlights), w: amount(.shadows))
        let levels = CIVector(x: amount(.whites), y: amount(.blacks), z: amount(.brilliance), w: amount(.fade))
        let grain = amount(.grain), vignette = amount(.vignette)
        let strength = amount(.lutIntensity)
        let bounds = source.extent
        func nonzero(_ vector: CIVector) -> Bool { (0..<vector.count).contains { vector.value(at: $0) != 0 } }
        let hasTone = nonzero(color) || nonzero(light) || nonzero(levels)
        var result = source
        if hasTone || grain != 0 || vignette != 0 || (lut != nil && strength > 0) {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            var rgb = source.matchedFromWorkingSpace(to: space) ?? source
            if let lut, strength > 0 { rgb = lut.apply(toDisplayRGB: rgb, intensity: strength) }
            if hasTone || grain != 0 || vignette != 0 {
                let extent = CIVector(cgRect: bounds)
                let effects = CIVector(x: grain, y: vignette, z: CGFloat(frame % 1021), w: 0)
                rgb = Self.toneKernel.apply(extent: bounds, arguments: [rgb, color, light, levels, effects, extent]) ?? rgb
            }
            result = rgb.matchedToWorkingSpace(from: space) ?? rgb
        }
        let sharp = amount(.sharpen), clarity = amount(.clarity)
        if clarity > 0 {
            let filter = CIFilter.unsharpMask()
            filter.inputImage = result.clampedToExtent()
            filter.radius = Float(max(2, min(bounds.width, bounds.height) * 0.012))
            filter.intensity = Float(clarity * 0.9)
            result = filter.outputImage?.cropped(to: bounds) ?? result
        }
        if sharp > 0 {
            let filter = CIFilter.sharpenLuminance()
            filter.inputImage = result.clampedToExtent()
            filter.sharpness = Float(sharp * 1.8)
            result = filter.outputImage?.cropped(to: bounds) ?? result
        }
        return result
    }

    private static let toneKernel = CIColorKernel(source: """
        kernel vec4 grade(__sample pixel, vec4 color, vec4 light, vec4 levels, vec4 effects, vec4 extent) {
            vec3 rgb = unpremultiply(pixel).rgb;
            rgb *= exp2(vec3(color.x * 0.40 + color.y * 0.12, -color.y * 0.28, -color.x * 0.40 + color.y * 0.12));
            float y = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
            float chroma = max(rgb.r, max(rgb.g, rgb.b)) - min(rgb.r, min(rgb.g, rgb.b));
            float vibrance = 1.0 + color.w * (1.0 - smoothstep(0.0, 0.85, chroma));
            rgb = vec3(y) + (rgb - vec3(y)) * max(0.0, (1.0 + color.z) * vibrance);
            float lum = clamp(y, 0.0, 1.0);
            float hi = smoothstep(0.45, 0.95, lum);
            float lo = 1.0 - smoothstep(0.05, 0.55, lum);
            float white = smoothstep(0.70, 1.0, lum);
            float black = 1.0 - smoothstep(0.0, 0.30, lum);
            float mid = 4.0 * lum * (1.0 - lum);
            rgb += vec3(light.x * 0.32 + hi * light.z * 0.32 + lo * light.w * 0.32
                        + white * levels.x * 0.35 + black * levels.y * 0.35
                        + mid * (0.32 - 0.18 * lum) * levels.z);
            rgb = vec3(0.5) + (rgb - vec3(0.5)) * exp2(light.y * 1.45);
            rgb = mix(rgb, vec3(0.18) + rgb * 0.70, levels.w);
            vec2 coord = destCoord();
            vec2 uv = 2.0 * (coord - extent.xy) / extent.zw - 1.0;
            float edge = smoothstep(0.24, 1.34, length(uv));
            rgb = mix(rgb, vec3(step(effects.y, 0.0)), edge * abs(effects.y) * 0.85);
            vec3 p = fract(vec3(floor(coord), effects.z) * vec3(0.1031, 0.1030, 0.0973));
            p += dot(p, p.yzx + 33.33);
            rgb += (fract((p.x + p.y) * p.z) - 0.5) * effects.x * 0.24;
            return premultiply(vec4(clamp(rgb, 0.0, 1.0), pixel.a));
        }
        """)!
}

private extension ColorLUT {
    static let domainKernel = CIColorKernel(source: """
        kernel vec4 cubeInput(__sample pixel, vec3 low, vec3 scale) {
            return vec4(clamp((unpremultiply(pixel).rgb - low) * scale, 0.0, 1.0), 1.0);
        }
        """)!
    static let blendKernel = CIColorKernel(source: """
        kernel vec4 cubeOutput(__sample pixel, __sample mapped, float intensity) {
            return premultiply(vec4(mix(unpremultiply(pixel).rgb, mapped.rgb, intensity), pixel.a));
        }
        """)!

    func apply(toDisplayRGB image: CIImage, intensity: CGFloat) -> CIImage {
        let scale = 1 / (maximum - minimum)
        func vector(_ v: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z)) }
        let cube = CIFilter.colorCube()
        cube.inputImage = Self.domainKernel.apply(extent: image.extent, arguments: [image, vector(minimum), vector(scale)])
        cube.cubeDimension = Float(dimension)
        cube.cubeData = table
        guard let mapped = cube.outputImage else { return image }
        return Self.blendKernel.apply(extent: image.extent, arguments: [image, mapped, intensity]) ?? image
    }
}
