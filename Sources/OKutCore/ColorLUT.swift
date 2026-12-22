import Compression
import Foundation

/// Cube samples are display RGB, with red changing fastest. The compressed table travels with the clip.
package struct ColorLUT: Codable, Equatable, Sendable {
    package let name: String
    package let dimension: Int
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>
    let table: Data
    private let packed: Data
    private static let sizes = 2...65
    private static let maxBytes = 32 * 1024 * 1024

    private enum CodingKeys: String, CodingKey { case name, dimension, minimum, maximum, packed }

    package static func read(_ url: URL) throws -> Self {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard url.isFileURL, url.pathExtension.lowercased() == "cube", info.isRegularFile == true,
              let size = info.fileSize, size <= maxBytes else {
            throw MCPToolError("请选择 32 MB 以内的 .cube 文件。")
        }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count <= maxBytes, let content = String(data: bytes, encoding: .utf8) else {
            throw MCPToolError("无法读取 LUT 文本。")
        }
        return try Self(name: url.lastPathComponent, content: content)
    }

    init(name: String, content: String) throws {
        var size: Int?
        var samples: [SIMD4<Float>] = []
        var low = SIMD3<Float>.zero, high = SIMD3<Float>(repeating: 1)
        var hasMin = false, hasMax = false
        let source = content.drop(while: { $0 == "\u{feff}" })
        for (index, line) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let text = line.prefix { $0 != "#" }
            let fields = text.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            func invalid(_ reason: String) -> MCPToolError { MCPToolError("LUT 第 \(index + 1) 行\(reason)。") }
            func vector() throws -> SIMD3<Float> {
                guard fields.count == 3, let x = Float(fields[0]), let y = Float(fields[1]), let z = Float(fields[2]),
                      x.isFinite, y.isFinite, z.isFinite else { throw invalid("的 RGB 数值无效") }
                return SIMD3(x, y, z)
            }
            switch first {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard size == nil, fields.count == 2, let value = Int(fields[1]), Self.sizes.contains(value) else {
                    throw invalid("需要 2 至 65 的单个 3D LUT 尺寸")
                }
                size = value
                samples.reserveCapacity(value * value * value)
            case "DOMAIN_MIN", "DOMAIN_MAX", "LUT_3D_INPUT_RANGE":
                guard samples.isEmpty else { throw invalid("的输入域应写在色表之前") }
                if first == "LUT_3D_INPUT_RANGE" {
                    guard !hasMin, !hasMax, fields.count == 3, let a = Float(fields[1]), let b = Float(fields[2]),
                          a.isFinite, b.isFinite else { throw invalid("的输入域无效") }
                    low = SIMD3(repeating: a); high = SIMD3(repeating: b)
                    hasMin = true; hasMax = true
                } else {
                    let values = fields.dropFirst().compactMap { Float($0) }
                    guard fields.count == 4, values.count == 3, values.allSatisfy(\.isFinite) else {
                        throw invalid("的输入域无效")
                    }
                    let bound = SIMD3(values[0], values[1], values[2])
                    if first == "DOMAIN_MIN", !hasMin { low = bound; hasMin = true }
                    else if first == "DOMAIN_MAX", !hasMax { high = bound; hasMax = true }
                    else { throw invalid("重复定义输入域") }
                }
            case "LUT_1D_SIZE": throw invalid("为 1D 色表，请使用 3D .cube")
            default:
                guard let size, samples.count < size * size * size else { throw invalid("的色表行数或格式无效") }
                samples.append(SIMD4(try vector(), 1))
            }
        }
        guard let size, samples.count == size * size * size, Self.validDomain(low, high) else {
            throw MCPToolError("LUT 的色表行数或输入域无效。")
        }
        self.name = name
        dimension = size
        minimum = low
        maximum = high
        table = samples.withUnsafeBytes { Data($0) }
        packed = try (table as NSData).compressed(using: .lzfse) as Data
    }

    private static func validDomain(_ low: SIMD3<Float>, _ high: SIMD3<Float>) -> Bool {
        (0..<3).allSatisfy { low[$0].isFinite && high[$0].isFinite && high[$0] > low[$0] && (1 / (high[$0] - low[$0])).isFinite }
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        dimension = try fields.decode(Int.self, forKey: .dimension)
        minimum = try fields.decode(SIMD3<Float>.self, forKey: .minimum)
        maximum = try fields.decode(SIMD3<Float>.self, forKey: .maximum)
        packed = try fields.decode(Data.self, forKey: .packed)
        guard Self.sizes.contains(dimension), Self.validDomain(minimum, maximum), !packed.isEmpty else {
            throw MCPToolError("草稿中的 LUT 参数无效。")
        }
        let count = dimension * dimension * dimension * MemoryLayout<SIMD4<Float>>.stride
        var decoded = Data(count: count + 1)
        let packedBytes = packed
        let length = decoded.withUnsafeMutableBytes { output in
            packedBytes.withUnsafeBytes { input in
                compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, output.count,
                                          input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard length == count else { throw MCPToolError("草稿中的 LUT 色表已损坏。") }
        decoded.removeLast()
        table = decoded
    }
}
