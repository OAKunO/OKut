import AppKit
import Observation
import SwiftUI

@MainActor
func canHandleEditorShortcuts(in window: NSWindow?) -> Bool {
    guard let window, window.isKeyWindow, !window.isSheet, window.attachedSheet == nil else { return false }
    return !(window.firstResponder is NSTextView)
}

enum EditorCommand: String, CaseIterable, Identifiable {
    case undo, copy, paste, split, delete, playback, previousFrame, nextFrame, importVideo, exportVideo

    var id: Self { self }

    var title: String {
        switch self {
        case .undo: return "撤销编辑"
        case .copy: return "复制所选片段"
        case .paste: return "粘贴片段"
        case .split: return "切分片段"
        case .delete: return "删除片段"
        case .playback: return "播放／暂停"
        case .previousFrame: return "上一帧"
        case .nextFrame: return "下一帧"
        case .importVideo: return "导入素材"
        case .exportVideo: return "导出"
        }
    }

    var defaultShortcut: EditorShortcut {
        switch self {
        case .undo: return EditorShortcut("z", modifiers: .command)
        case .copy: return EditorShortcut("c", modifiers: .command)
        case .paste: return EditorShortcut("v", modifiers: .command)
        case .split: return EditorShortcut("b", modifiers: .command)
        case .delete: return EditorShortcut("\u{7F}")
        case .playback: return EditorShortcut(" ")
        case .previousFrame: return EditorShortcut("\u{F702}")
        case .nextFrame: return EditorShortcut("\u{F703}")
        case .importVideo: return EditorShortcut("i", modifiers: .command)
        case .exportVideo: return EditorShortcut("e", modifiers: .command)
        }
    }

    var repeats: Bool { self == .previousFrame || self == .nextFrame }

    @MainActor
    func isEnabled(in editor: Editor?) -> Bool {
        guard let editor else { return false }
        switch self {
        case .undo: return editor.canUndo
        case .copy: return editor.canCopy
        case .paste: return editor.canPaste
        case .split: return editor.canSplit
        case .delete: return editor.canDeleteSelection
        case .playback: return editor.previewReady
        case .previousFrame, .nextFrame: return editor.previewDuration > 0
        case .importVideo: return !editor.isImporting
        case .exportVideo: return editor.presentedExport == nil && (editor.isExporting || editor.draft.clipCount > 0)
        }
    }

    @MainActor
    func perform(in editor: Editor?) {
        guard let editor, isEnabled(in: editor) else { return }
        switch self {
        case .undo: editor.undo()
        case .copy: editor.copySelection()
        case .paste: editor.pasteClips()
        case .split: editor.split()
        case .delete: editor.deleteSelection()
        case .playback: editor.togglePlayback()
        case .previousFrame: editor.step(-1)
        case .nextFrame: editor.step(1)
        case .importVideo: editor.chooseMedia()
        case .exportVideo: editor.presentExport()
        }
    }
}

struct EditorShortcut: Codable, Equatable {
    private static let levels: [(NSEvent.ModifierFlags, EventModifiers, String)] = [
        (.control, .control, "⌃"), (.option, .option, "⌥"), (.shift, .shift, "⇧"), (.command, .command, "⌘")
    ]

    let key: String
    private let modifierBits: UInt

    private var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierBits) }

    init(_ key: String, modifiers: NSEvent.ModifierFlags = []) {
        self.key = key
        modifierBits = modifiers.rawValue
    }

    init?(event: NSEvent) {
        let key: String
        switch event.keyCode {
        case 51, 117: key = "\u{7F}"
        case 123: key = "\u{F702}"
        case 124: key = "\u{F703}"
        default:
            guard let characters = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers else { return nil }
            key = characters.lowercased()
        }
        guard key.count == 1, let scalar = key.unicodeScalars.first,
              key.first?.isLetter == true || key.first?.isNumber == true
                || (0x20...0x7F).contains(scalar.value) || (0xF700...0xF716).contains(scalar.value) else { return nil }
        self.init(key, modifiers: event.modifierFlags.intersection([.command, .option, .control, .shift]))
    }

    var label: String {
        let symbols = Self.levels.filter { modifiers.contains($0.0) }.map(\.2).joined()
        let name: String
        switch key {
        case " ": name = "空格"
        case "\u{7F}": name = "⌫"
        case "\u{F700}": name = "↑"
        case "\u{F701}": name = "↓"
        case "\u{F702}": name = "←"
        case "\u{F703}": name = "→"
        default:
            if let scalar = key.unicodeScalars.first, (0xF704...0xF716).contains(scalar.value) {
                name = "F\(scalar.value - 0xF703)"
            } else {
                name = key.uppercased()
            }
        }
        return symbols + name
    }

    // Plain keys and option-only combinations are routed by the editor, where typing retains priority.
    var menuShortcut: KeyboardShortcut? {
        guard !modifiers.intersection([.command, .control]).isEmpty, let character = key.first else { return nil }
        let flags = Self.levels.reduce(into: EventModifiers()) {
            if modifiers.contains($1.0) { $0.insert($1.1) }
        }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: flags)
    }
}

@MainActor @Observable
final class EditorShortcuts {
    private static let storageKey = "editor.keyboardShortcuts"
    private(set) var overrides: [String: EditorShortcut]

    init() {
        let data = UserDefaults.standard.data(forKey: Self.storageKey)
        var saved = data.flatMap { try? JSONDecoder().decode([String: EditorShortcut].self, from: $0) } ?? [:]
        // New default shortcuts can overlap an assignment saved by an older version.
        while let conflict = EditorCommand.allCases.first(where: { command in
            guard let binding = saved[command.rawValue] else { return false }
            return EditorCommand.allCases.contains { owner in
                owner != command && saved[owner.rawValue] == nil && binding == owner.defaultShortcut
            }
        }) {
            saved.removeValue(forKey: conflict.rawValue)
        }
        overrides = saved
    }

    subscript(_ command: EditorCommand) -> EditorShortcut {
        overrides[command.rawValue] ?? command.defaultShortcut
    }

    func command(for shortcut: EditorShortcut) -> EditorCommand? {
        EditorCommand.allCases.first { self[$0] == shortcut }
    }

    func assign(_ shortcut: EditorShortcut, to command: EditorCommand) -> String? {
        if let other = self.command(for: shortcut), other != command {
            return "这个快捷键已用于「\(other.title)」。"
        }
        if Self.isReserved(shortcut) {
            return "这个组合已用于 macOS 或 App 菜单。请选另一个。"
        }
        overrides[command.rawValue] = shortcut == command.defaultShortcut ? nil : shortcut
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        return nil
    }

    func reset() {
        overrides.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    private static func isReserved(_ shortcut: EditorShortcut) -> Bool {
        let systemKeys = [",", "q", "w", "m", "h", " "]
        return systemKeys.contains { shortcut == EditorShortcut($0, modifiers: .command) }
            || shortcut == EditorShortcut("w", modifiers: [.command, .option])
            || shortcut == EditorShortcut("h", modifiers: [.command, .option])
            || shortcut == EditorShortcut("q", modifiers: [.command, .option])
    }
}
