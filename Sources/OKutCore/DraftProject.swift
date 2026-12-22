import Foundation

extension CodingUserInfoKey {
    static let draftProjectDirectory = CodingUserInfoKey(rawValue: "OKut.draftProjectDirectory")!
    static let aiWorkspaceDirectory = CodingUserInfoKey(rawValue: "OKut.aiWorkspaceDirectory")!
    static let generatedMediaDirectory = CodingUserInfoKey(rawValue: "OKut.generatedMediaDirectory")!
}

extension DraftStore {
    static let projectDocumentName = "OKut.json"
    static let aiVideoFolderName = "AI视频"

    static func isProjectDirectory(_ folder: URL) -> Bool {
        let document = folder.appendingPathComponent(projectDocumentName, isDirectory: false)
        return (try? document.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    var projectDirectory: URL? {
        url.lastPathComponent == Self.projectDocumentName ? url.deletingLastPathComponent() : nil
    }

    package var aiWorkspaceDirectory: URL {
        let base = url.deletingLastPathComponent().appendingPathComponent("AI工作区", isDirectory: true)
        return projectDirectory == nil ? base.appendingPathComponent(url.deletingPathExtension().lastPathComponent) : base
    }

    package var generatedMediaDirectory: URL {
        if let projectDirectory {
            return projectDirectory.appendingPathComponent(Self.aiVideoFolderName, isDirectory: true)
        }
        return url.deletingLastPathComponent().appendingPathComponent(Self.aiVideoFolderName, isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    package var compoundDirectory: URL {
        if let projectDirectory { return projectDirectory.appendingPathComponent("复合片段", isDirectory: true) }
        return url.deletingLastPathComponent().appendingPathComponent("复合片段", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    package var recordingDirectory: URL {
        if let projectDirectory { return projectDirectory.appendingPathComponent("录屏", isDirectory: true) }
        return url.deletingLastPathComponent().appendingPathComponent("录屏", isDirectory: true)
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    package var microphoneDirectory: URL {
        let folder = url.deletingLastPathComponent().appendingPathComponent("录音", isDirectory: true)
        return projectDirectory == nil ? folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent, isDirectory: true) : folder
    }

    static func projectPath(for file: URL, in directory: URL, isDirectory: Bool = false) -> String? {
        guard file.isFileURL else { return nil }
        let base = directory.standardizedFileURL.pathComponents
        let absolute = file.standardizedFileURL.pathComponents
        guard absolute.starts(with: base) else { return nil }
        let relative = absolute.dropFirst(base.count).joined(separator: "/")
        return projectFile(at: relative, in: directory, isDirectory: isDirectory) == nil ? nil : relative
    }

    static func projectFile(at path: String, in directory: URL, isDirectory: Bool = false) -> URL? {
        let components = path.components(separatedBy: "/")
        if components.count == 4, components[0] == "AI工作区", components[1] == "生成素材",
           UUID(uuidString: components[2]) != nil, !isDirectory {
            let file = directory.appendingPathComponent(path)
            if file.deletingPathExtension().lastPathComponent == "画面",
               ["mp4","mov","m4v","webm","mkv","avi"].contains(file.pathExtension.lowercased()) { return file }
        }
        // Some existing projects contain imports copied into the 素材 folder.
        guard (isDirectory || components.count >= 2), let folder = components.first,
              folder == aiVideoFolderName || folder == "素材" || folder == "录屏" || folder == "复合片段" || folder == "录音",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { return nil }
        return directory.appendingPathComponent(path, isDirectory: isDirectory)
    }
}
