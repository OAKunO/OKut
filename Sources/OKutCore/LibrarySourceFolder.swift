import Foundation
import UniformTypeIdentifiers

package struct LibrarySourceFolder: Codable, Equatable, Identifiable, Sendable {
    package let url: URL
    package var id: URL { url }
    package var name: String { url.lastPathComponent }

    private init(url: URL) { self.url = url }

    private enum CodingKeys: String, CodingKey { case url, projectPath }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if let path = try fields.decodeIfPresent(String.self, forKey: .projectPath) {
            guard let directory = decoder.userInfo[.draftProjectDirectory] as? URL,
                  let folder = DraftStore.projectFile(at: path, in: directory, isDirectory: true) else {
                throw DecodingError.dataCorruptedError(forKey: .projectPath, in: fields,
                                                       debugDescription: "Invalid library folder path")
            }
            url = folder
        } else {
            url = try fields.decode(URL.self, forKey: .url)
        }
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        if let directory = encoder.userInfo[.draftProjectDirectory] as? URL,
           let path = DraftStore.projectPath(for: url, in: directory, isDirectory: true) {
            try fields.encode(path, forKey: .projectPath)
        } else {
            try fields.encode(url, forKey: .url)
        }
    }

    package func category(for file: URL) -> URL? {
        let parent = file.deletingLastPathComponent()
        return parent.pathComponents.starts(with: url.pathComponents) ? parent : nil
    }

    package func categoryName(for directory: URL) -> String {
        directory.pathComponents.dropFirst(url.pathComponents.count - 1).joined(separator: " / ")
    }

    package enum Contents { case media, soundEffects, footage }

    package struct Scan: Sendable {
        package var folders: [LibrarySourceFolder] = []
        package var directories: [LibrarySourceFolder] = []
        package var files: [URL] = []
        package var unreadable: [URL] = []
    }

    private static let commonAudioExtensions: Set<String> = [
        "wav", "wave", "mp3", "m4a", "aac", "aif", "aiff", "aifc", "caf", "flac", "au", "snd"
    ]

    private static let commonVisualExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "mpg", "mpeg", "mts", "m2ts", "webm",
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp", "bmp", "dng"
    ]

    package static func scan(_ urls: [URL], contents: Contents, includeIndividualFiles: Bool = true) async -> Scan {
        let task = Task.detached(priority: .utility) {
            scanContents(of: urls, contents: contents, includeIndividualFiles: includeIndividualFiles)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func scanContents(of urls: [URL], contents: Contents, includeIndividualFiles: Bool) -> Scan {
        var result = Scan()
        var seenFiles = Set<URL>(), roots = Set<URL>(), visited = Set<URL>()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isRegularFileKey, .isSymbolicLinkKey]
        for url in urls {
            if Task.isCancelled { break }
            let source = url.standardizedFileURL.resolvingSymlinksInPath()
            let info = try? source.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard info?.isDirectory == true else {
                if includeIndividualFiles, seenFiles.insert(source).inserted { result.files.append(source) }
                continue
            }
            let projectRoot = DraftStore.isProjectDirectory(source)
            guard info?.isPackage != true, roots.insert(source).inserted,
                  contents == .footage || !projectRoot else { continue }
            let folder = LibrarySourceFolder(url: source)
            result.folders.append(folder)
            guard visited.insert(source).inserted else { continue }
            if contents == .media { result.directories.append(folder) }
            let enumerator = FileManager.default.enumerator(at: source, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { directory, _ in
                    result.unreadable.append(directory)
                    return true
                })
            var matches: [URL] = []
            while let file = enumerator?.nextObject() as? URL {
                if Task.isCancelled { break }
                guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true,
                      values.isPackage != true else { enumerator?.skipDescendants(); continue }
                if values.isDirectory == true {
                    let directory = file.standardizedFileURL
                    if contents == .footage, projectRoot, directory.deletingLastPathComponent().path == source.path,
                       ["AI工作区", DraftStore.aiVideoFolderName, "复合片段", "视觉生成技能"].contains(directory.lastPathComponent) {
                        enumerator?.skipDescendants()
                        continue
                    }
                    guard visited.insert(directory).inserted, !DraftStore.isProjectDirectory(directory) else {
                        enumerator?.skipDescendants()
                        continue
                    }
                    if contents == .media { result.directories.append(LibrarySourceFolder(url: directory)) }
                } else if values.isRegularFile == true {
                    let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
                    let ext = file.pathExtension.lowercased()
                    let audio = commonAudioExtensions.contains(ext) || type?.conforms(to: .audio) == true
                    let visual = contents == .media && (commonVisualExtensions.contains(ext) || type?.conforms(to: .movie) == true ||
                        type?.conforms(to: .video) == true || type?.conforms(to: .image) == true)
                    let movie = type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true ||
                        ["mp4", "mov", "m4v", "mkv", "avi", "mpg", "mpeg", "mts", "m2ts", "webm"].contains(ext)
                    if (contents == .footage ? movie : audio || visual), seenFiles.insert(file.standardizedFileURL).inserted { matches.append(file.standardizedFileURL) }
                }
            }
            result.files += matches.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
        return result
    }
}
