import Foundation

package struct DraftGuidance {
    package enum Skill: String, CaseIterable {
        case screenRecordingFocus = "screen-recording-focus"
        case inputFieldReveal = "input-field-reveal"
        case processGreenScreenMotion = "process-green-screen-motion"
        case brandIdentity = "brand-identity"
        case proceduralSFX = "procedural-sfx"
    }

    private static let readmeName = "README.md"
    private static let referenceName = "剪辑参考"
    private static let handbookName = "AI剪辑参考手册.md"
    private static let sourceName = "视觉生成技能"

    private let project: URL?

    package init(document: URL) {
        project = DraftStore(url: document).projectDirectory
    }

    package var readme: URL? {
        project.flatMap { Self.file(Self.readmeName, in: $0) }
    }

    package var handbook: URL? { reference(Self.handbookName) }

    package func skill(_ skill: Skill) -> URL? {
        reference("\(skill.rawValue)/SKILL.md")
    }

    static func writeNewProject(in project: URL) throws {
        guard let source = bundledReference else { throw CocoaError(.fileNoSuchFile) }
        let references = project.appendingPathComponent(referenceName, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: references, withIntermediateDirectories: false)
        try fm.copyItem(at: source.appendingPathComponent(handbookName), to: references.appendingPathComponent(handbookName))
        for skill in Skill.allCases {
            let name = skill.rawValue
            let directory = references.appendingPathComponent(name, isDirectory: true)
            try fm.copyItem(at: source.appendingPathComponent(name, isDirectory: true), to: directory)
            if skill == .proceduralSFX {
                let scripts = directory.appendingPathComponent("scripts", isDirectory: true)
                let target = scripts.appendingPathComponent("procedural_sfx.py")
                if !fm.fileExists(atPath: target.path) {
                    guard let renderer = Bundle.main.url(forResource: "procedural_sfx", withExtension: "py") ??
                            Bundle.module.url(forResource: "procedural_sfx", withExtension: "py")
                    else { throw CocoaError(.fileNoSuchFile) }
                    try fm.createDirectory(at: scripts, withIntermediateDirectories: true)
                    try fm.copyItem(at: renderer, to: target)
                }
            }
        }
        let entry = """
        # OKut 草稿

        AI 协助剪辑前，请先读[AI 剪辑参考手册](剪辑参考/AI剪辑参考手册.md)。优先使用 OKut MCP 读取与编辑草稿。MCP 未覆盖或排查后仍不可用的步骤，需要界面时再使用界面操作。

        实录镜头按需读[录屏聚焦与拉远](剪辑参考/screen-recording-focus/SKILL.md)。展示逐步输入时再读[输入框逐步呈现](剪辑参考/input-field-reveal/SKILL.md)。

        口播绿幕叠加按需读[口播绿幕过程动效](剪辑参考/process-green-screen-motion/SKILL.md)。

        介绍软件、平台或品牌时读[展示真实品牌标识](剪辑参考/brand-identity/SKILL.md)。

        音效库缺少合适素材时，读[本地生成动作音效](剪辑参考/procedural-sfx/SKILL.md)。

        """
        try Data(entry.utf8).write(to: project.appendingPathComponent(readmeName), options: .atomic)
    }

    private func reference(_ path: String) -> URL? {
        if let project {
            let local = project.resolvingSymlinksInPath().appendingPathComponent(Self.referenceName, isDirectory: true)
            if let file = Self.file("\(Self.referenceName)/\(path)", in: project),
               file.resolvingSymlinksInPath().path.hasPrefix(local.standardizedFileURL.path + "/") { return file }
        }
        return Self.bundledReference.flatMap { Self.file(path, in: $0) }
    }

    private static var bundledReference: URL? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent(sourceName, isDirectory: true)
        // A SwiftPM debug run uses the working copy. The signed app contains the same files.
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(sourceName, isDirectory: true)
        #else
        let source = Bundle.main.bundleURL.pathExtension == "app" ? nil :
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(sourceName, isDirectory: true)
        #endif
        return [bundled, source].compactMap { $0 }.first { file(handbookName, in: $0) != nil }
    }

    private static func file(_ path: String, in directory: URL) -> URL? {
        let url = directory.appendingPathComponent(path)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return url
    }
}
