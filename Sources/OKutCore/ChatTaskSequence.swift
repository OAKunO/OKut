import Foundation

/// Stored with the original turn so a stopped or interrupted request retains its actual receipts.
package struct ChatTaskSequence: Codable {
    package let requests: [String]
    package private(set) var receipts: [String] = []

    package init(_ requests: [String]) { self.requests = requests }
    package var current: String? { requests.indices.contains(receipts.count) ? requests[receipts.count] : nil }

    package mutating func finish(_ message: String) { receipts.append(message) }

    package func report(stopped message: String? = nil) -> String {
        var lines = receipts.enumerated().map { "第 \($0.offset + 1) 项：\($0.element)" }
        if let message, let current {
            lines.append("第 \(receipts.count + 1) 项「\(current)」未完成：\(message)")
            let remaining = requests.dropFirst(receipts.count + 1)
            if !remaining.isEmpty { lines.append("尚未执行：" + remaining.joined(separator: "；")) }
        }
        return lines.joined(separator: "\n")
    }
}
