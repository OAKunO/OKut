import AppKit

@MainActor
enum ManuscriptClipboard {
    private static let types: [NSPasteboard.PasteboardType] = [
        .init("net.daringfireball.markdown"), .init("public.markdown"), .init("text/markdown"), .string
    ]

    static func read() -> String? {
        let pasteboard = NSPasteboard.general
        if let type = pasteboard.availableType(from: types), let text = pasteboard.string(forType: type) {
            return text
        }
        if let data = pasteboard.data(forType: .rtf) {
            return NSAttributedString(rtf: data, documentAttributes: nil)?.string
        }
        return nil
    }
}
