import Foundation

public struct DraftEntry: Identifiable {
    public struct Cover: Equatable {
        public let media: Media
        public let time: Int64
    }

    public let url: URL
    public let name: String
    public let modified: Date
    public let duration: Int64?
    public let cover: Cover?
    public var id: URL { url }
    package var projectFolder: URL? { DraftStore(url: url).projectDirectory }
}

public struct DraftLibrary {
    private let folder: URL
    private let legacy: URL
    private let projectIndex: URL

    public init(supportDirectory: URL, legacyDraft: URL? = nil) {
        folder = supportDirectory.appendingPathComponent("Drafts", isDirectory: true)
        legacy = legacyDraft ?? supportDirectory.appendingPathComponent("Draft.json")
        projectIndex = supportDirectory.appendingPathComponent("Projects.json")
    }

    public func entries() throws -> [DraftEntry] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        return try draftURLs(including: Array(keys)).compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            let draft = try? load(url)
            return DraftEntry(url: url, name: title(for: draft), modified: values.contentModificationDate ?? .distantPast,
                              duration: draft?.duration, cover: draft.flatMap(Self.cover))
        }.sorted { first, second in
            if first.modified != second.modified { return first.modified > second.modified }
            return first.url.lastPathComponent < second.url.lastPathComponent
        }
    }

    /// Direct launches need the registered URL, without loading other drafts and their media for cover cards.
    package func registeredURL(for requested: URL) throws -> URL? {
        let target = requested.standardizedFileURL.resolvingSymlinksInPath()
        let urls = try draftURLs(including: [])
        guard let match = urls.first(where: { $0.standardizedFileURL == target })
                ?? urls.first(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == target }),
              try match.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
        return match
    }

    private func draftURLs(including keys: [URLResourceKey]) throws -> [URL] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
                .filter(isNumberedDraft)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            files = []
        }
        return files + [legacy] + ((try? projectURLs()) ?? [])
    }

    public func create() throws -> URL {
        var draft = Draft()
        let names = Set(try entries().map(\.name))
        let base = draft.name
        var suffix = 2
        while names.contains(draft.name) {
            draft.name = "\(base) \(suffix)"
            suffix += 1
        }
        let url = folder.appendingPathComponent(UUID().uuidString + ".json")
        try DraftStore(url: url).save(draft)
        return url
    }

    package var creationDirectory: URL {
        if let parent = try? projectURLs().reversed()
            .map({ $0.deletingLastPathComponent().deletingLastPathComponent() })
            .first(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) {
            return parent
        }
        return (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? folder : .documentsDirectory
    }

    package func createProject(in selectedFolder: URL) throws -> URL {
        guard selectedFolder.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let parent = selectedFolder.standardizedFileURL.resolvingSymlinksInPath()
        let base = parent.lastPathComponent
        guard !base.isEmpty, base != "/" else { throw CocoaError(.fileWriteInvalidFileName) }
        guard !DraftStore.isProjectDirectory(parent) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: "这里已经是 OKut 草稿。请选择存放素材的上一级文件夹。"])
        }
        var number = 1
        while true {
            let name = number == 1 ? base : "\(base) \(number)"
            let directory = parent.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
                continue
            }
            return try initializeProject(in: directory)
        }
    }

    package func createProject(at requestedFolder: URL) throws -> URL {
        guard requestedFolder.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let directory = requestedFolder.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(requestedFolder.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return try initializeProject(in: directory)
    }

    private func initializeProject(in directory: URL) throws -> URL {
        let document = directory.appendingPathComponent(DraftStore.projectDocumentName)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: DraftStore(url: document).generatedMediaDirectory, withIntermediateDirectories: false)
            var draft = Draft()
            draft.name = directory.lastPathComponent
            try DraftStore(url: document).save(draft)
            try DraftGuidance.writeNewProject(in: directory)
            try rememberProject(document)
            return document
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    package func registerProject(in selectedFolder: URL) throws -> URL {
        guard selectedFolder.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let root = selectedFolder.standardizedFileURL.resolvingSymlinksInPath()
        let document = root.appendingPathComponent(DraftStore.projectDocumentName)
        _ = try load(document)
        try rememberProject(document)
        return document
    }

    public func load(_ url: URL) throws -> Draft {
        try DraftStore(url: url).loadExisting()
    }

    public func rename(_ entry: DraftEntry, to name: String) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = try editableURL(for: entry)
        // Keep fields written by other versions when changing only the display name.
        let contents = try Data(contentsOf: url)
        guard var document = try JSONSerialization.jsonObject(with: contents) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard document["name"] as? String != title else { return }
        document["name"] = title
        let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    public func moveToTrash(_ entry: DraftEntry) throws {
        let url = try editableURL(for: entry)
        if let folder = entry.projectFolder {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileNoSuchFile)
            }
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            if let projects = try? projectURLs() { try? saveProjects(projects.filter { $0 != url }) }
        } else {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    private func projectURLs() throws -> [URL] {
        do {
            return try JSONDecoder().decode([URL].self, from: Data(contentsOf: projectIndex))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func rememberProject(_ url: URL) throws {
        var projects = try projectURLs()
        if projects.last == url { return }
        projects.removeAll { $0 == url }
        projects.append(url)
        try saveProjects(projects)
    }

    private func saveProjects(_ projects: [URL]) throws {
        try FileManager.default.createDirectory(at: projectIndex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(projects).write(to: projectIndex, options: .atomic)
    }

    private func isNumberedDraft(_ url: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL &&
            url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
    }

    private func editableURL(for entry: DraftEntry) throws -> URL {
        let url = entry.url
        let isProject = entry.projectFolder != nil && ((try? projectURLs())?.contains(url) == true)
        guard url.standardizedFileURL == legacy.standardizedFileURL || isNumberedDraft(url) || isProject,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    private func title(for draft: Draft?) -> String {
        guard let draft else { return "无法读取的草稿" }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未命名草稿" : name
    }

    package static func cover(for draft: Draft) -> DraftEntry.Cover? {
        let visuals = draft.media.filter { $0.kind == .video || $0.kind == .image }
        let ids = Set(visuals.map(\.id))
        let first = draft.tracks.lazy.flatMap(\.placements).filter { ids.contains($0.clip.mediaID) }
            .min { $0.position < $1.position }
        if let first, let media = visuals.first(where: { $0.id == first.clip.mediaID }) {
            return DraftEntry.Cover(media: media, time: first.clip.start + min(first.clip.duration / 2, Int64(EditTime.scale / 3)))
        }
        guard let media = visuals.first else { return nil }
        return DraftEntry.Cover(media: media, time: media.start + min(media.duration / 2, Int64(EditTime.scale / 3)))
    }
}
