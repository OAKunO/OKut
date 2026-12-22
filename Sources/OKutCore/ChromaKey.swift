import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

public struct ChromaKeySettings: Codable, Hashable, Sendable {
    public struct Color: Codable, Hashable, Sendable {
        public var red: Double
        public var green: Double
        public var blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
        public static let greenScreen = Color(red: 0, green: 1, blue: 0)
        public static let blueScreen = Color(red: 0, green: 0, blue: 1)
    }

    public var enabled = false
    public var color = Color.greenScreen
    public var tolerance = 0.12
    public var feather = 0.10

    public init() {}
}

struct ChromaKeyLookup: Sendable {
    private static let dimension = 32
    private let table: Data

    init(settings: ChromaKeySettings) {
        let dimension = Self.dimension
        let key = SIMD3(settings.color.red, settings.color.green, settings.color.blue)
        let reference = Self.hueAndSaturation(key)
        var entries: [SIMD4<Float>] = []
        entries.reserveCapacity(dimension * dimension * dimension)
        for blue in 0..<dimension {
            for green in 0..<dimension {
                for red in 0..<dimension {
                    let rgb = SIMD3(Double(red), Double(green), Double(blue)) / Double(dimension - 1)
                    let distance: Double
                    if reference.saturation >= 0.15 {
                        let sample = Self.hueAndSaturation(rgb)
                        let difference = abs(sample.hue - reference.hue)
                        let saturationDistance = 1 - sample.saturation / max(0.16, reference.saturation * 0.55)
                        let luminanceDistance = 1 - max(rgb.x, rgb.y, rgb.z) / 0.12
                        distance = max(2 * min(difference, 1 - difference), saturationDistance, luminanceDistance)
                    } else {
                        let delta = rgb - key
                        distance = sqrt((delta.x * delta.x + delta.y * delta.y + delta.z * delta.z) / 3)
                    }
                    let width = max(0.0001, settings.feather)
                    let edge = min(1, max(0, (distance - settings.tolerance) / width))
                    let alpha = edge * edge * (3 - 2 * edge)
                    entries.append(SIMD4(Float(rgb.x * alpha), Float(rgb.y * alpha), Float(rgb.z * alpha), Float(alpha)))
                }
            }
        }
        table = entries.withUnsafeBytes { Data($0) }
    }

    func apply(to image: CIImage) -> CIImage {
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = Float(Self.dimension)
        filter.cubeData = table
        filter.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        return filter.outputImage ?? image
    }

    private static func hueAndSaturation(_ rgb: SIMD3<Double>) -> (hue: Double, saturation: Double) {
        let maximum = max(rgb.x, rgb.y, rgb.z)
        let delta = maximum - min(rgb.x, rgb.y, rgb.z)
        guard delta > 0 else { return (0, 0) }
        let sector: Double
        if maximum == rgb.x {
            sector = (rgb.y - rgb.z) / delta
        } else if maximum == rgb.y {
            sector = 2 + (rgb.z - rgb.x) / delta
        } else {
            sector = 4 + (rgb.x - rgb.y) / delta
        }
        return ((sector + (sector < 0 ? 6 : 0)) / 6, delta / maximum)
    }
}
