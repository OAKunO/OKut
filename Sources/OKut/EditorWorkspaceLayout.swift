import Foundation

struct EditorWorkspaceLayout: Codable {
    static let defaultWindowSize = CGSize(width: 1260, height: 800)

    var libraryWidth: Double?
    var inspectorWidth: Double?
    var timelineHeight = 270.0
    var windowSize: CGSize?

    static func load(for draftURL: URL) -> Self {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key(for: draftURL)),
           let layout = try? JSONDecoder().decode(Self.self, from: data) {
            return layout
        }
        return Self(libraryWidth: defaults.object(forKey: "workspace.libraryWidth") as? Double,
                    inspectorWidth: defaults.object(forKey: "workspace.inspectorWidth") as? Double)
    }

    func save(for draftURL: URL) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key(for: draftURL))
        }
    }

    private static func key(for draftURL: URL) -> String {
        "workspace.layout." + draftURL.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
