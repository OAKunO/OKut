import AppKit
import OKutCore
import SwiftUI

@main
struct OKutEntry {
    @MainActor static func main() async {
        let arguments = ProcessInfo.processInfo.arguments.dropFirst()
        if arguments.first == MovieExportWorker.argument {
            exit(await MovieExportWorker.run(Array(arguments.dropFirst())))
        } else if arguments.first == "--okut-codex-recording" {
            await CodexRecordingWorker.main(Array(arguments.dropFirst()))
        } else {
            if arguments.first == "--wait-for-update", let id = arguments.dropFirst().first, let pid = Int32(id), pid > 1 {
                for _ in 0..<200 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
                if kill(pid, 0) == 0 { return }
            }
            OKutApp.main()
        }
    }
}

struct OKutApp: App {
    @NSApplicationDelegateAdaptor private var lifecycle: OKutLifecycle
    @State private var drafts = DraftWorkspace()
    @State private var shortcuts = EditorShortcuts()

    var body: some Scene {
        Window("OKut", id: DraftHomeView.windowID) {
            DraftHomeView(workspace: drafts, lifecycle: lifecycle)
                .preferredColorScheme(.light)
        }
        .defaultSize(width: 960, height: 530)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commandsRemoved()

        Window("OKut", id: "editor") {
            DraftEditorWindow(workspace: drafts, lifecycle: lifecycle)
                .preferredColorScheme(.light)
                .environment(shortcuts)
        }
        .defaultSize(width: EditorWorkspaceLayout.defaultWindowSize.width,
                     height: EditorWorkspaceLayout.defaultWindowSize.height)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(after: .appInfo) { CheckUpdatesCommand() }
            CommandGroup(replacing: .newItem) {
                commandButton(.importVideo, title: "导入素材…")
                commandButton(.exportVideo, title: "导出…")
            }
            CommandMenu("时间线") {
                commandButton(.undo)
                commandButton(.copy)
                commandButton(.paste)
                Divider()
                commandButton(.split, title: "在播放头处切分")
                commandButton(.delete, title: "删除选中的片段")
                Divider()
                commandButton(.playback, title: drafts.editor?.isPlaying == true ? "暂停" : "播放")
                commandButton(.previousFrame)
                commandButton(.nextFrame)
            }
        }

        Window("智能剪口播", id: SpeechCutView.windowID) {
            if let editor = drafts.editor {
                SpeechCutView(editor: editor, editorWindow: drafts.editorWindow)
                    .id(ObjectIdentifier(editor))
                    .preferredColorScheme(.light)
            }
        }
        .defaultSize(width: 700, height: 560)
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commands { TextEditingCommands() }

        Settings {
            AppSettingsView()
                .preferredColorScheme(.light)
                .environment(shortcuts)
        }
    }

    private func commandButton(_ command: EditorCommand, title: String? = nil) -> some View {
        let shortcut = shortcuts[command]
        // The editor-window monitor handles these keys on the timeline. Leave the menu's
        // standard equivalents with the text responder in sheets and standalone windows.
        let standardEditKeys: [EditorCommand] = [.undo, .copy, .paste]
        let conflictsWithTextEditing = standardEditKeys.contains { shortcut == $0.defaultShortcut }
        return Button(title ?? command.title) {
            if let event = NSApp.currentEvent, event.type == .keyDown, EditorShortcut(event: event) == shortcut {
                guard canHandleEditorShortcuts(in: drafts.editorWindow), command.repeats || !event.isARepeat else { return }
            }
            command.perform(in: drafts.editor)
        }
        .keyboardShortcut(conflictsWithTextEditing ? nil : shortcut.menuShortcut)
        .disabled(!command.isEnabled(in: drafts.editor))
    }
}

struct WorkspaceView: View {
    @Bindable var editor: Editor
    let previewMode: PreviewMode
    let changePreviewMode: (PreviewMode) -> Void
    @State private var titleBarHeight = 30.0
    @AppStorage("timeline.snappingEnabled") private var snappingEnabled = false
    @State private var widthAtDragStart: PanelWidths?
    @State private var heightAtDragStart: Double?
    @State private var libraryDrag: LibraryDrag?
    @State private var timelineViewport = TimelineViewport()

    private let margin = 12.0
    private let gap = 10.0
    private let minLibraryWidth = 184.0
    private let minInspectorWidth = 240.0
    private let minPreviewWidth = 342.0

    private struct PanelWidths {
        let library: Double
        let inspector: Double
    }

    private struct LibraryDrag {
        let media: Media
        let location: CGPoint
        let playhead: Int64
        let preview: TimelineView.Drag?
    }

    private enum Side { case library, inspector }

    var body: some View {
        GeometryReader { geometry in
            let showChat = editor.videoChat.presentation == .open && previewMode == .editor
            let wideChat = showChat && geometry.size.width >= 1210
            let chatWidth = min(356.0, max(292.0, geometry.size.width * 0.23))
            let editingWidth = geometry.size.width - (wideChat ? chatWidth + gap : 0)
            let maximumTimelineHeight = max(194, geometry.size.height - titleBarHeight - margin - gap - 296)
            let height = min(editor.workspaceLayout.timelineHeight, maximumTimelineHeight)
            let area = CGRect(x: margin, y: geometry.size.height - height - margin,
                              width: editingWidth - margin * 2, height: height)
            let contentWidth = area.width - gap * 2
            let widths = panelWidths(available: contentWidth)
            VStack(spacing: 0) {
                titleBar
                    .opacity(previewMode == .fullScreen ? 0 : 1)
                    .accessibilityHidden(previewMode == .fullScreen)
                    .allowsHitTesting(previewMode != .fullScreen)
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        LibraryView(editor: editor) { media, location, finished in
                            updateLibraryDrag(media, at: location, finished: finished, in: area,
                                              layout: TimelineLayout(zoom: editor.zoom, offset: timelineViewport.point))
                        }
                        .frame(width: widths.library)
                        .workspacePanel()
                        widthDivider(.library, widths: widths, available: contentWidth)
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .anchorPreference(key: PreviewBounds.self, value: .bounds) { $0 }
                            .accessibilityHidden(true)
                        widthDivider(.inspector, widths: widths, available: contentWidth)
                        ZStack {
                            if showChat && !wideChat {
                                VideoChatPanel(editor: editor, chat: editor.videoChat)
                                    .transition(.move(edge: .trailing))
                                    .zIndex(1)
                            } else {
                                InspectorView(editor: editor)
                                    .transition(.opacity)
                            }
                        }
                        .frame(width: widths.inspector)
                        .workspacePanel()
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.horizontal, margin)
                    .padding(.top, 4)
                    PanelDivider(vertical: false, label: "调整时间线高度", thickness: gap, reverseAdjustment: true) { delta in
                        if heightAtDragStart == nil { heightAtDragStart = height }
                        if let heightAtDragStart {
                            editor.workspaceLayout.timelineHeight = min(maximumTimelineHeight, max(194, heightAtDragStart - delta))
                        }
                    } onEnd: {
                        guard heightAtDragStart != nil else { return }
                        heightAtDragStart = nil
                        editor.saveWorkspaceLayout()
                    }
                    .padding(.horizontal, margin)
                    TimelineView(editor: editor, position: timelineViewport, snappingEnabled: $snappingEnabled,
                                 drag: libraryDrag?.preview, isLibraryDragging: libraryDrag != nil,
                                 isInteractive: previewMode == .editor)
                        .frame(height: height)
                        .workspacePanel()
                        .padding(.horizontal, margin)
                        .padding(.bottom, margin)
                }
                .opacity(previewMode == .editor ? 1 : 0)
                .accessibilityHidden(previewMode != .editor)
                .allowsHitTesting(previewMode == .editor)
            }
            .frame(width: editingWidth, height: geometry.size.height)
            .coordinateSpace(name: "editorWorkspace")
            .overlayPreferenceValue(PreviewBounds.self) { bounds in
                GeometryReader { proxy in
                    let top = previewMode == .window ? titleBarHeight : 0
                    let rect = previewMode == .editor
                        ? bounds.map { proxy[$0] } ?? .zero
                        : CGRect(x: 0, y: top, width: proxy.size.width, height: max(0, proxy.size.height - top))
                    let shape = RoundedRectangle(cornerRadius: previewMode == .editor ? 12 : 0)
                    PreviewView(editor: editor, mode: previewMode, changeMode: changePreviewMode)
                        .frame(width: rect.width, height: rect.height)
                        .clipShape(shape)
                        .overlay {
                            if previewMode == .editor {
                                shape.strokeBorder(Style.line.opacity(0.8), lineWidth: 1).allowsHitTesting(false)
                            }
                        }
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .overlay {
                if previewMode == .editor, let libraryDrag {
                    Thumb(image: editor.thumbnails[libraryDrag.media.id]?.first, fallbackIcon: libraryDrag.media.kind.icon)
                        .frame(width: 92, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .shadow(color: Style.ink.opacity(0.2), radius: 8, x: 0, y: 3)
                        .opacity(0.86)
                        .position(x: libraryDrag.location.x + 54, y: libraryDrag.location.y + 14)
                        .allowsHitTesting(false)
                }
            }
            if wideChat {
                VideoChatPanel(editor: editor, chat: editor.videoChat)
                    .workspacePanel()
                    .frame(width: chatWidth, height: max(0, geometry.size.height - titleBarHeight - margin - 4))
                    .offset(x: editingWidth - margin + gap, y: titleBarHeight + 4)
                    .transition(.offset(x: chatWidth + margin))
                    .zIndex(1)
            }
        }
        .clipped()
        .background(previewMode == .fullScreen ? Color.black : Style.cream)
        .frame(minWidth: 900, minHeight: 620)
        .ignoresSafeArea(.container, edges: previewMode == .fullScreen ? .all : .top)
        .sheet(item: $editor.presentedExport) { form in
            VideoExportView(editor: editor, form: form)
        }
        .alert(item: $editor.message) { message in
            Alert(title: Text(message.title), message: Text(message.detail), dismissButton: .default(Text("好")))
        }
    }

    private func updateLibraryDrag(_ media: Media, at location: CGPoint, finished: Bool,
                                   in area: CGRect, layout: TimelineLayout) {
        let active = libraryDrag?.media.id == media.id ? libraryDrag : nil
        let playhead = active?.playhead ?? editor.timelineTime
        let point = CGPoint(x: location.x - area.minX, y: location.y - area.minY)
        let drop = area.contains(location) ? layout.drop(at: point, draft: editor.draft, kind: media.kind.trackKind) : nil
        let previous = active?.preview
        let held = previous?.destination == drop?.destination ? previous?.plan : nil
        let snapping = snappingEnabled ? layout.snapping(at: playhead, holding: held) : nil

        if finished {
            if let drop { editor.placeOnTimeline([media], at: drop, snapping: snapping) }
            libraryDrag = nil
        } else {
            let preview = drop.flatMap { drop in
                editor.draft.insertionPlacement(for: drop, media: media, snapping: snapping).map {
                    TimelineView.Drag(media: media, destination: drop.destination, plan: $0)
                }
            }
            libraryDrag = LibraryDrag(media: media, location: location, playhead: playhead, preview: preview)
        }
    }

    private var titleBar: some View {
        Text(editor.draft.name.isEmpty ? "未命名草稿" : editor.draft.name)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Style.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 88)
            .frame(height: titleBarHeight)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .background {
                WindowControlsAlignment { nativeCenter in
                    let height = nativeCenter * 2
                    if (24...48).contains(height), abs(titleBarHeight - height) > 0.5 {
                        titleBarHeight = height
                    }
                }
                .allowsHitTesting(false)
            }
    }

    private func panelWidths(available: Double) -> PanelWidths {
        let libraryExtra = max(0, (editor.workspaceLayout.libraryWidth ?? min(274, available * 0.224)) - minLibraryWidth)
        let inspectorExtra = max(0, (editor.workspaceLayout.inspectorWidth ?? min(270, available * 0.214)) - minInspectorWidth)
        let room = max(0, available - minPreviewWidth - minLibraryWidth - minInspectorWidth)
        let fraction = min(1, room / max(1, libraryExtra + inspectorExtra))
        return PanelWidths(library: minLibraryWidth + libraryExtra * fraction,
                           inspector: minInspectorWidth + inspectorExtra * fraction)
    }

    private func widthDivider(_ side: Side, widths: PanelWidths, available: Double) -> some View {
        PanelDivider(vertical: true, label: side == .library ? "调整资源库宽度" : "调整检查器宽度",
                     thickness: gap, reverseAdjustment: side == .inspector) { delta in
            if widthAtDragStart == nil {
                widthAtDragStart = widths
                editor.workspaceLayout.libraryWidth = widths.library
                editor.workspaceLayout.inspectorWidth = widths.inspector
            }
            guard let start = widthAtDragStart else { return }
            switch side {
            case .library:
                editor.workspaceLayout.libraryWidth = min(available - start.inspector - minPreviewWidth,
                                                          max(minLibraryWidth, start.library + delta))
            case .inspector:
                editor.workspaceLayout.inspectorWidth = min(available - start.library - minPreviewWidth,
                                                            max(minInspectorWidth, start.inspector - delta))
            }
        } onEnd: {
            guard widthAtDragStart != nil else { return }
            widthAtDragStart = nil
            editor.saveWorkspaceLayout()
        }
    }

}

private struct PreviewBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        // The preview panel is the sole writer. Later siblings include every timeline clip.
        if value == nil { value = nextValue() }
    }
}

private struct PanelDivider: View {
    let vertical: Bool
    let label: String
    let thickness: Double
    let reverseAdjustment: Bool
    let onDrag: (Double) -> Void
    let onEnd: () -> Void

    @State private var hovering = false
    @GestureState private var dragging = false

    var body: some View {
        Color.clear
            .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
            .overlay {
                Capsule()
                    .fill(hovering || dragging ? Style.gold : Style.handle)
                    .frame(width: vertical ? 2 : 28, height: vertical ? 28 : 2)
            }
            .contentShape(Rectangle())
            .onHover { active in
                hovering = active
                if active {
                    (vertical ? NSCursor.columnResize : NSCursor.rowResize).set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { onDrag(vertical ? $0.translation.width : $0.translation.height) }
                .onEnded { _ in onEnd() })
            .onChange(of: dragging) { _, active in
                if !active { onEnd() }
            }
            .accessibilityLabel(label)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: onDrag(reverseAdjustment ? -18 : 18)
                case .decrement: onDrag(reverseAdjustment ? 18 : -18)
                @unknown default: break
                }
                onEnd()
            }
    }
}

private struct WindowControlsAlignment: NSViewRepresentable {
    var didMeasure: (Double) -> Void

    func makeNSView(context: Context) -> ChromeProbe { ChromeProbe() }

    func updateNSView(_ view: ChromeProbe, context: Context) {
        view.didMeasure = didMeasure
        view.scheduleMeasurement()
    }
}

private final class ChromeProbe: NSView {
    var didMeasure: ((Double) -> Void)?
    private var measurementScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleMeasurement()
    }

    override func layout() {
        super.layout()
        scheduleMeasurement()
    }

    func scheduleMeasurement() {
        guard !measurementScheduled else { return }
        measurementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            measurementScheduled = false
            guard let window, !window.styleMask.contains(.fullScreen),
                  let button = window.standardWindowButton(.closeButton),
                  !button.isHiddenOrHasHiddenAncestor else { return }
            let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let top = convert(CGPoint(x: 0, y: isFlipped ? bounds.minY : bounds.maxY), to: nil)
            didMeasure?(top.y - center.y)
        }
    }
}
