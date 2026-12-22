import AppKit

guard CommandLine.arguments.count == 3 else {
    fatalError("Usage: make-icon.swift SOURCE.png DESTINATION.icns")
}
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = URL(fileURLWithPath: CommandLine.arguments[2])
guard let artwork = NSImage(contentsOf: source) else { fatalError("Unable to open \(source.path)") }

func icon(pixels: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let bounds = CGRect(x: 0, y: 0, width: pixels, height: pixels)
    context.cgContext.clear(bounds)
    artwork.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    return bitmap.representation(using: .png, properties: [:])
}

// Modern ICNS entries store each size as PNG, preceded by its type and byte count.
func entry(type: String, payload: Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    var result = Data(type.utf8)
    withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
    result.append(payload)
    return result
}

let sizes = [("icp4", 16), ("icp5", 32), ("ic12", 64), ("ic07", 128),
             ("ic08", 256), ("ic09", 512), ("ic10", 1024)]
var images = Data()
for (type, pixels) in sizes {
    guard let png = icon(pixels: pixels) else { fatalError("Unable to encode \(pixels) px app icon") }
    images.append(entry(type: type, payload: png))
}
try entry(type: "icns", payload: images).write(to: destination)
