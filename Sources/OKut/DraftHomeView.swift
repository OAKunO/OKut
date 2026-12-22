import AppKit
import Observation
import OKutCore
import SwiftUI

enum DraftHomePreferences {
    static let returnAfterClosingKey = "home.returnAfterClosingDraft"
    static let defaultReturnAfterClosing = true

    static var returnsAfterClosing: Bool {
        UserDefaults.standard.object(forKey: returnAfterClosingKey) as? Bool ?? defaultReturnAfterClosing
    }
}

@MainActor @Observable
final class DraftWorkspace {
    private let library: DraftLibrary
    private(set) var entries: [DraftEntry] = []
    private(set) var editor: Editor?
    @ObservationIgnored weak var editorWindow: NSWindow?
    @ObservationIgnored private var mcpBridge: OKutMCPBridge?
    @ObservationIgnored private var handledLaunchDraft = false
    var message: Editor.Message?

    init() {
        let legacy = ProcessInfo.processInfo.environment["OKUT_DRAFT_PATH"].map { URL(fileURLWithPath: $0) }
        let directory = legacy?.deletingLastPathComponent()
            ?? URL.applicationSupportDirectory.appendingPathComponent("OKut", isDirectory: true)
        library = DraftLibrary(supportDirectory: directory, legacyDraft: legacy)
        if let endpoint = OKutMCPBridge.endpoint() {
            do {
                mcpBridge = try OKutMCPBridge(path: endpoint) { [weak self] name, fields, deadline in
                    guard let editor = self?.editor else { throw MCPToolError("请先在 OKut 打开一个草稿。") }
                    return try await OKutMCPTools.call(name, fields: fields, editor: editor, deadline: deadline)
                }
            } catch {
                NSLog("OKut MCP: %@", error.localizedDescription)
            }
        }
    }

    func refresh() {
        do {
            entries = try library.entries()
        } catch {
            message = Editor.Message(title: "无法读取草稿列表", detail: error.localizedDescription)
        }
    }

    var creationDirectory: URL { library.creationDirectory }

    func createProject(in directory: URL) -> Bool {
        guard editor == nil else { return false }
        do {
            return open(try library.createProject(in: directory))
        } catch {
            message = Editor.Message(title: "无法新建草稿", detail: error.localizedDescription)
            return false
        }
    }

    func openProject(in directory: URL) -> Bool {
        guard editor == nil else { return false }
        do {
            return open(try library.registerProject(in: directory))
        } catch {
            message = Editor.Message(title: "无法打开项目文件夹",
                                     detail: "请选择含有 OKut.json 的文件夹。\n\(error.localizedDescription)")
            return false
        }
    }

    func rename(_ entry: DraftEntry, to name: String) {
        guard editor == nil else { return }
        do {
            try library.rename(entry, to: name)
            refresh()
        } catch {
            message = Editor.Message(title: "无法重命名草稿", detail: error.localizedDescription)
        }
    }

    func delete(_ entry: DraftEntry) {
        guard editor == nil else { return }
        do {
            try library.moveToTrash(entry)
            entries.removeAll { $0.id == entry.id }
        } catch {
            message = Editor.Message(title: "无法删除草稿", detail: error.localizedDescription)
        }
    }

    func open(_ url: URL) -> Bool {
        guard editor == nil else { return false }
        do {
            editor = Editor(draft: try library.load(url), url: url)
            return true
        } catch {
            message = Editor.Message(title: "无法打开草稿", detail: "\(url.lastPathComponent)\n\n\(error.localizedDescription)")
            return false
        }
    }

    func openLaunchDraft() -> Bool {
        guard !handledLaunchDraft else { return false }
        handledLaunchDraft = true
        let arguments = ProcessInfo.processInfo.arguments
        guard let option = arguments.firstIndex(of: "--open-draft"), arguments.indices.contains(option + 1),
              arguments[option + 1].hasPrefix("/") else { return false }
        let requested = URL(fileURLWithPath: arguments[option + 1])
        guard let url = try? library.registeredURL(for: requested) else {
            message = Editor.Message(title: "无法打开草稿", detail: "启动参数需要指向已登记的本地草稿。")
            return false
        }
        guard open(url), let editor else { return false }
        if let index = arguments.firstIndex(of: "--resume-ticks"), arguments.indices.contains(index + 1),
           let time = Int64(arguments[index + 1]), time >= 0 { editor.scrubTimeline(to: min(time, editor.draft.duration)) }
        if let index = arguments.firstIndex(of: "--selected-clips"), arguments.indices.contains(index + 1) {
            let requested = Set(arguments[index + 1].split(separator: ",").compactMap { UUID(uuidString: String($0)) })
            let clips = Set(editor.draft.placements.lazy.map(\.id).filter { requested.contains($0) })
            if !clips.isEmpty { editor.replaceClipSelection(with: clips) }
        }
        return true
    }

    func close(_ editing: Editor) -> Bool {
        guard editor === editing, editing.finishEditing() else { return false }
        editor = nil
        editorWindow = nil
        return true
    }
}

struct DraftHomeView: View {
    @Environment(\.openSettings) private var openSettings
    static let windowID = "home"
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Bindable var workspace: DraftWorkspace
    let lifecycle: OKutLifecycle
    @State private var renaming: DraftEntry?
    @State private var deleting: DraftEntry?

    private let columns = [GridItem(.adaptive(minimum: 235, maximum: 360), spacing: 14, alignment: .top)]

    var body: some View {
        content
            .frame(minWidth: 560, minHeight: 380)
            .background(Style.cream)
            .toolbar { ToolbarItem(placement: .principal) { brand } }
            .toolbarBackground(Style.paper, for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
            .sheet(item: $renaming) { entry in
                RenameDraftSheet(entry: entry) { workspace.rename(entry, to: $0) }
            }
            .onAppear {
                AppUpdates.shared.start(workspace)
                if workspace.editor == nil {
                    if workspace.openLaunchDraft() {
                        openWindow(id: "editor")
                        return
                    }
                    workspace.refresh()
                    #if ZOOM_QA
                    if let path = ProcessInfo.processInfo.environment["OKUT_DRAFT_PATH"],
                       ZoomProbe.output != nil, PinchReplay.editorScene,
                       workspace.open(URL(fileURLWithPath: path)) { openWindow(id: "editor") }
                    #endif
                } else { dismissWindow(id: Self.windowID) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
                guard let window = notification.object as? NSWindow,
                      window.identifier?.rawValue == Self.windowID, workspace.editor == nil else { return }
                // A draft opens its editor before dismissing Home. Only closing Home itself quits.
                DispatchQueue.main.async {
                    guard workspace.editor == nil, !lifecycle.isTerminating else { return }
                    NSApp.terminate(nil)
                }
            }
            .alert(item: $workspace.message) { message in
                Alert(title: Text(message.title), message: Text(message.detail), dismissButton: .default(Text("好")))
            }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("草稿")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(Style.ink)
                Spacer(minLength: 16)
                if let release = AppUpdates.shared.release {
                    Button {
                        AppUpdates.shared.showGeneralSettings = true
                        openSettings()
                    } label: {
                        ViewThatFits {
                            Label("新版 " + release.version, systemImage: "arrow.down.circle")
                            Image(systemName: "arrow.down.circle")
                        }
                    }.buttonStyle(WarmButtonStyle()).help("下载新版 OKut")
                }
                Button(action: chooseExistingProject) {
                    Label("打开项目", systemImage: "folder")
                }
                .buttonStyle(WarmButtonStyle())
                Button(action: chooseNewProjectLocation) {
                    Label("新建草稿", systemImage: "plus")
                }
                .buttonStyle(WarmButtonStyle(prominent: true))
                SettingsLink {
                    Label("设置", systemImage: "gearshape")
                }
                .buttonStyle(WarmButtonStyle())
            }
            .padding(.horizontal, 26)
            .padding(.top, 25)
            .padding(.bottom, 17)

            if workspace.entries.isEmpty {
                VStack(spacing: 11) {
                    FileFrame()
                    Text("还没有草稿")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Style.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, 24)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                        ForEach(workspace.entries) { entry in
                            DraftCard(entry: entry) {
                                if workspace.open(entry.url) { openWindow(id: "editor") }
                            }
                            .contextMenu {
                                Button("重命名…", systemImage: "pencil") { renaming = entry }
                                    .disabled(entry.duration == nil)
                                Button("在 Finder 中显示", systemImage: "folder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([entry.projectFolder ?? entry.url])
                                }
                                Divider()
                                Button("删除草稿…", systemImage: "trash", role: .destructive) { deleting = entry }
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.bottom, 25)
                }
            }
        }
        .alert("删除草稿？", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { entry in
            Button("取消", role: .cancel) {}
            Button("移入废纸篓", role: .destructive) { workspace.delete(entry) }
        } message: { entry in
            if let folder = entry.projectFolder {
                Text("以下项目文件夹及其中的文件将移入废纸篓。\n\(folder.path)")
            } else {
                Text("「\(entry.name)」将移入废纸篓。导入的原始素材会保留。")
            }
        }
    }

    private func chooseNewProjectLocation() {
        let panel = NSOpenPanel()
        panel.title = "新建草稿"
        panel.message = "选择素材所在的文件夹。OKut 会在里面创建同名草稿。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "新建"
        panel.directoryURL = workspace.creationDirectory
        panel.canCreateDirectories = true
        panel.presentInKeyWindow { response in
            if response == .OK, let directory = panel.url, workspace.createProject(in: directory) {
                openWindow(id: "editor")
            }
        }
    }

    private func chooseExistingProject() {
        let panel = NSOpenPanel()
        panel.title = "打开 OKut 项目"
        panel.message = "选择含有 OKut.json 的项目文件夹。"
        panel.prompt = "打开"
        panel.directoryURL = workspace.creationDirectory
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.presentInKeyWindow { response in
            if response == .OK, let directory = panel.url, workspace.openProject(in: directory) {
                openWindow(id: "editor")
            }
        }
    }

    private var brand: some View {
        HStack(spacing: 6) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            Text("OKut").font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(Style.ink)
    }
}

private struct RenameDraftSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @FocusState private var editingName: Bool
    let save: (String) -> Void

    init(entry: DraftEntry, save: @escaping (String) -> Void) {
        _name = State(initialValue: entry.name)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名草稿").font(.headline)
            TextField("草稿名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($editingName)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    dismiss()
                    save(name)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .background(Style.paper)
        .onAppear { editingName = true }
    }
}

private struct DraftCard: View {
    let entry: DraftEntry
    let open: () -> Void
    @State private var image: CGImage?
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 9) {
                Thumb(image: image)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                Text(entry.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Style.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(entry.modified.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                        .lineLimit(1)
                    Spacer(minLength: 3)
                    if let duration = entry.duration {
                        Text(shortDuration(duration))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(Style.secondary)
            }
            .padding(8)
            .padding(.bottom, 3)
            .background(hovering ? Style.paper : Style.white, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(hovering ? Style.handle : Style.line) }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help((entry.projectFolder ?? entry.url).path)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .task(id: entry.cover) {
            image = nil
            guard let cover = entry.cover else { return }
            let newImage = await MediaEngine.draftCover(cover)
            if !Task.isCancelled { image = newImage }
        }
    }

    private func shortDuration(_ ticks: Int64) -> String {
        let seconds = ticks / Int64(EditTime.scale)
        let minutes = seconds / 60
        if minutes >= 60 { return String(format: "%lld:%02lld:%02lld", minutes / 60, minutes % 60, seconds % 60) }
        return String(format: "%02lld:%02lld", minutes, seconds % 60)
    }
}

extension NSSavePanel {
    @MainActor func presentInKeyWindow(completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window = NSApp.keyWindow {
            beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { completion(response) }
            }
        } else {
            begin { response in
                MainActor.assumeIsolated { completion(response) }
            }
        }
    }
}
