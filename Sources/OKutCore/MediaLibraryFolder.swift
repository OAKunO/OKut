import Foundation

/// A snapshot of one Finder directory. Membership changes only on explicit import or removal.
package struct MediaLibraryFolder: Codable, Equatable, Identifiable {
    package let source: LibrarySourceFolder
    package var mediaIDs: Set<UUID> = []
    package var id: URL { source.url }
}

extension Draft {
    package mutating func registerMediaFolders(_ directories: [LibrarySourceFolder], imported: [Media]) -> Bool {
        guard !directories.isEmpty || !mediaFolders.isEmpty else { return false }
        var byPath = Dictionary(mediaFolders.enumerated().map { ($0.element.id.standardizedFileURL.path, $0.offset) },
                                uniquingKeysWith: { first, _ in first })
        var changed = false
        for directory in directories {
            let path = directory.url.standardizedFileURL.path
            guard byPath[path] == nil else { continue }
            byPath[path] = mediaFolders.count
            mediaFolders.append(MediaLibraryFolder(source: directory))
            changed = true
        }
        // A single-file import has no scanned directories, but its parent can already be registered.
        for asset in imported {
            guard let path = asset.url?.deletingLastPathComponent().standardizedFileURL.path,
                  let index = byPath[path] else { continue }
            if mediaFolders[index].mediaIDs.insert(asset.id).inserted { changed = true }
        }
        return changed
    }

    /// Repair older snapshots using only assets already in the draft. Never scan the source directory.
    mutating func restoreLooseMediaMembership(generatedDirectory: URL?) {
        guard !mediaFolders.isEmpty else { return }
        let assigned = mediaFolders.reduce(into: soundEffectIDs) { $0.formUnion($1.mediaIDs) }
        let loose = libraryAssets(generatedDirectory: generatedDirectory).ordinary.filter { !assigned.contains($0.id) }
        _ = registerMediaFolders([], imported: loose)
    }
}

package struct MediaFolderListing {
    package let current: MediaLibraryFolder?
    package let parent: URL?
    package let children: [MediaLibraryFolder]
    package let media: [Media]

    package init(folders: [MediaLibraryFolder], at directory: URL?, library: [Media], soundEffectIDs: Set<UUID>) {
        let paths = Set(folders.map { $0.id.path })
        let selected = directory.flatMap { url in folders.first { $0.id.path == url.path } }
        current = selected
        let enclosing = selected?.id.deletingLastPathComponent()
        parent = enclosing.flatMap { paths.contains($0.path) && $0.path != selected?.id.path ? $0 : nil }
        children = folders.filter {
            let parentPath = $0.id.deletingLastPathComponent().path
            if let selected { return $0.id.path != selected.id.path && parentPath == selected.id.path }
            return !paths.contains(parentPath) || $0.id.path == parentPath
        }.sorted {
            let order = $0.source.name.localizedStandardCompare($1.source.name)
            return order == .orderedSame ? $0.id.path < $1.id.path : order == .orderedAscending
        }
        if let selected {
            media = library.filter { selected.mediaIDs.contains($0.id) }
        } else {
            let grouped = folders.reduce(into: Set<UUID>()) { $0.formUnion($1.mediaIDs) }
            media = library.filter { !soundEffectIDs.contains($0.id) && !grouped.contains($0.id) }
        }
    }
}
