import AppKit
import OKutCore

@MainActor @Observable
final class ProjectAIContext {
    let document: URL
    var folder: URL { DraftStore(url: document).aiWorkspaceDirectory }

    private(set) var issue: String?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var dirty = false

    init(_ document: URL) { self.document = document }

    func changed() {
        dirty = true
        guard !syncing else { return }
        syncing = true
        Task {
            defer { syncing = false }
            while dirty {
                try? await Task.sleep(for: .milliseconds(600))
                dirty = false
                do { try await Self.refresh(document); issue = nil }
                catch { issue = error.localizedDescription }
            }
        }
    }

    func reveal() {
        Task {
            do { try await Self.refresh(document); NSWorkspace.shared.open(folder); issue = nil }
            catch { issue = error.localizedDescription }
        }
    }

    nonisolated static func refresh(_ document: URL) async throws {
        try await Task.detached(priority: .utility) {
            guard let script = ModelResources.script("project_context") else { throw AIVideoError.worker("缺少草稿 AI 工作区组件。") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-IB",script.path,document.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw AIVideoError.worker("草稿 AI 工作区未能更新，请检查草稿目录和可用空间。") }
        }.value
    }
}
