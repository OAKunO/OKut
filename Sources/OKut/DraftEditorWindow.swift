import AppKit
import SwiftUI

final class OKutLifecycle: NSObject, NSApplicationDelegate {
    private(set) var isTerminating = false
    weak var activeEditor: Editor?
    #if ZOOM_QA
    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        guard ZoomProbe.output != nil, !PinchReplay.editorScene else { return }
        DispatchQueue.main.async { PinchReplay.shared.openFixtureWindow() }
    }
    #endif


    @MainActor func applicationDidBecomeActive(_ notification: Notification) {
        AppUpdates.shared.check()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard activeEditor?.finishEditing() != false else { return .terminateCancel }
        AppUpdates.shared.cleanup()
        isTerminating = true
        return .terminateNow
    }
}

struct DraftEditorWindow: View {
    @Environment(\.dismissWindow) private var dismissWindow
    let workspace: DraftWorkspace
    let lifecycle: OKutLifecycle

    var body: some View {
        if let editor = workspace.editor {
            EditorSessionView(editor: editor, workspace: workspace, lifecycle: lifecycle)
                .id(ObjectIdentifier(editor))
        } else {
            Color.clear.onAppear {
                guard workspace.editor == nil else { return }
                dismissWindow(id: "editor")
            }
        }
    }
}

private struct EditorSessionView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(EditorShortcuts.self) private var shortcuts
    @State private var previewMode = PreviewMode.editor
    @State private var fullScreenPreview: FullScreenPreview?

    private struct FullScreenPreview {
        let view: NSView
        let windowFrame: NSRect
    }

    let editor: Editor
    let workspace: DraftWorkspace
    let lifecycle: OKutLifecycle

    var body: some View {
        WorkspaceView(editor: editor, previewMode: previewMode, changePreviewMode: showPreview)
            .background {
                EditorWindowEvents { window in
                    guard workspace.editor === editor, fullScreenPreview == nil else { return }
                    lifecycle.activeEditor = editor
                    if workspace.editorWindow !== window { restoreWindowSize(in: window) }
                    workspace.editorWindow = window
                    dismissWindow(id: DraftHomeView.windowID)
                } onResize: { window in
                    guard workspace.editorWindow === window, fullScreenPreview == nil,
                          !window.styleMask.contains(.fullScreen),
                          window.frame.size != editor.workspaceLayout.windowSize else { return }
                    editor.workspaceLayout.windowSize = window.frame.size
                    editor.saveWorkspaceLayout()
                } onClose: { window in
                    guard workspace.editor === editor, !lifecycle.isTerminating else { return }
                    guard window === workspace.editorWindow else {
                        if fullScreenPreview?.view.window === window { showPreview(.window) }
                        return
                    }
                    if workspace.close(editor) {
                        dismissWindow(id: SpeechCutView.windowID)
                        if DraftHomePreferences.returnsAfterClosing { openWindow(id: DraftHomeView.windowID) }
                    } else {
                        openWindow(id: "editor")
                    }
                } onMouseDown: {
                    editor.endUndoGroup()
                } onKeyDown: { event in
                    if event.keyCode == 53, editor.aiFramePick != nil {
                        editor.aiFramePick = nil
                        editor.aiFrameIssue = nil
                        return true
                    }
                    if event.keyCode == 53, previewMode != .editor,
                       event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                        if !event.isARepeat { showPreview(previewMode == .fullScreen ? .window : .editor) }
                        return true
                    }
                    guard let shortcut = EditorShortcut(event: event),
                          let command = shortcuts.command(for: shortcut),
                          command.isEnabled(in: editor) else { return false }
                    if command.repeats || !event.isARepeat { command.perform(in: editor) }
                    return true
                }
                .allowsHitTesting(false)
            }
    }

    private func restoreWindowSize(in window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let size = editor.workspaceLayout.windowSize ?? EditorWorkspaceLayout.defaultWindowSize
        var frame = window.frame
        let top = frame.maxY
        frame.size = CGSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
        frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(top, visible.maxY) - frame.height)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func showPreview(_ target: PreviewMode) {
        guard target != previewMode, let window = workspace.editorWindow else { return }
        if target == .fullScreen {
            guard let view = window.contentView, let screen = window.screen ?? NSScreen.main else { return }
            let windowFrame = window.frame
            let presentation: NSApplication.PresentationOptions = [.autoHideDock, .autoHideMenuBar]
            let options: [NSView.FullScreenModeOptionKey: Any] = [
                .fullScreenModeAllScreens: false,
                .fullScreenModeApplicationPresentationOptions: presentation.rawValue
            ]
            guard view.enterFullScreenMode(screen, withOptions: options) else { return }
            fullScreenPreview = FullScreenPreview(view: view, windowFrame: windowFrame)
            view.window?.makeKeyAndOrderFront(nil)
        } else if let fullScreenPreview {
            fullScreenPreview.view.exitFullScreenMode(options: nil)
            self.fullScreenPreview = nil
            window.setFrame(fullScreenPreview.windowFrame, display: true)
            window.makeKeyAndOrderFront(nil)
        } else if previewMode == .editor {
            window.makeFirstResponder(nil)
        }
        previewMode = target
    }
}

private struct EditorWindowEvents: NSViewRepresentable {
    let onOpen: (NSWindow) -> Void
    let onResize: (NSWindow) -> Void
    let onClose: (NSWindow) -> Void
    let onMouseDown: () -> Void
    let onKeyDown: (NSEvent) -> Bool

    func makeNSView(context: Context) -> WindowEventsView {
        WindowEventsView()
    }

    func updateNSView(_ view: WindowEventsView, context: Context) {
        view.onOpen = onOpen
        view.onResize = onResize
        view.onClose = onClose
        view.onMouseDown = onMouseDown
        view.onKeyDown = onKeyDown
    }

    static func dismantleNSView(_ view: WindowEventsView, coordinator: ()) {
        view.stopObservingWindow()
    }

    final class WindowEventsView: NSView {
        var onOpen: ((NSWindow) -> Void)?
        var onResize: ((NSWindow) -> Void)?
        var onClose: ((NSWindow) -> Void)?
        var onMouseDown: (() -> Void)?
        var onKeyDown: ((NSEvent) -> Bool)?
        private var keyMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObservingWindow()
            guard let window else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self else { return false }
                    if event.type == .leftMouseDown {
                        if event.window === self.window { self.onMouseDown?() }
                        return false
                    }
                    guard canHandleEditorShortcuts(in: self.window) else { return false }
                    return self.onKeyDown?(event) == true
                }
                return handled ? nil : event
            }
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(windowWillClose(_:)),
                                      name: NSWindow.willCloseNotification, object: window)
            notifications.addObserver(self, selector: #selector(windowDidResize(_:)),
                                      name: NSWindow.didResizeNotification, object: window)
            notifications.addObserver(self, selector: #selector(windowDidResize(_:)),
                                      name: NSWindow.didEndLiveResizeNotification, object: window)
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                onOpen?(window)
            }
        }

        func stopObservingWindow() {
            NotificationCenter.default.removeObserver(self)
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }

        @objc private func windowDidResize(_ notification: Notification) {
            guard let window = notification.object as? NSWindow,
                  notification.name == NSWindow.didEndLiveResizeNotification || !window.inLiveResize else { return }
            onResize?(window)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            // Reopen after SwiftUI removes the closing scene from the window registry.
            guard let window = notification.object as? NSWindow else { return }
            let finish = onClose
            DispatchQueue.main.async { finish?(window) }
        }
    }
}
