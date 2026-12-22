import AppKit
import ApplicationServices
import AVFoundation
import ImageIO
import OKutCore
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
final class ScreenRecordingTasks {
    private struct Target {
        let windowID: UInt32?
        let bundleID: String?
        let title: String?

        init(_ fields: MCPFields) throws {
            windowID = try fields.integer("windowId", in: 1...Int64(UInt32.max)).map(UInt32.init)
            bundleID = try fields.string("bundleId")
            title = try fields.string("windowTitle")
        }
    }

    private struct Action {
        enum Kind: String { case move, down, up, click, wait, key, text }
        let kind: Kind
        let point: CGPoint?
        let duration: Double
        let key: CGKeyCode?
        let text: String?
        let flags: CGEventFlags

        init(_ fields: MCPFields) throws {
            try fields.only("kind", "x", "y", "durationSeconds", "key", "text", "modifiers")
            guard let name = try fields.string("kind"), let kind = Kind(rawValue: name) else {
                throw MCPToolError("未知录屏动作。")
            }
            self.kind = kind
            let x = try fields.number("x", in: 0...1), y = try fields.number("y", in: 0...1)
            guard (x == nil) == (y == nil) else { throw MCPToolError("动作坐标需要同时提供 x 和 y。") }
            point = x.flatMap { x in y.map { CGPoint(x: x, y: $0) } }
            guard ![.move, .down, .up, .click].contains(kind) || point != nil else {
                throw MCPToolError("鼠标动作需要窗口内的归一化坐标。")
            }
            duration = try fields.number("durationSeconds", in: 0...120) ?? 0
            text = try fields.string("text")
            let codes: [String: CGKeyCode] = ["return": 36, "enter": 36, "tab": 48, "space": 49, "backspace": 51,
                "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126,
                "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34,
                "j": 38, "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12,
                "r": 15, "s": 1, "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
                "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25]
            key = try fields.string("key").flatMap { codes[$0.lowercased()] }
            guard kind != .key || key != nil, kind != .text || (text.map { (1...2_000).contains($0.utf16.count) } ?? false)
            else { throw MCPToolError("按键或输入文字无效。") }
            let modifiers: [String: CGEventFlags] = ["command": .maskCommand, "shift": .maskShift,
                                                    "option": .maskAlternate, "control": .maskControl]
            if let raw = fields.values["modifiers"] {
                guard let names = raw as? [String], names.allSatisfy({ modifiers[$0] != nil }) else {
                    throw MCPToolError("未知修饰键。")
                }
                flags = names.reduce(into: CGEventFlags()) { $0.formUnion(modifiers[$1] ?? []) }
            } else { flags = [] }
        }
    }

    private final class Job {
        let id = UUID()
        let description: String
        var status = "starting"
        var stopRequested = false
        var error: String?
        var windowID: UInt32?
        var result: URL?

        init(description: String) { self.description = description }

        var info: [String: Any] {
            var row: [String: Any] = ["jobId": id.uuidString, "description": description, "status": status]
            row["windowId"] = windowID
            row["path"] = result?.path
            row["error"] = error
            return row
        }
    }

    private var jobs: [UUID: Job] = [:]
    private var running: Job?
    var isRunning: Bool { running != nil }

    static func permissions() -> [String: Any] {
        ["screenRecording": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted()]
    }

    static func validateAction(_ fields: MCPFields) throws {
        _ = try Action(fields)
    }

    static func windows() async throws -> [[String: Any]] {
        try await shareableWindows().map { window in
            ["windowId": window.windowID, "title": window.title ?? "",
             "bundleId": window.owningApplication?.bundleIdentifier ?? "",
             "application": window.owningApplication?.applicationName ?? "",
             "widthPoints": window.frame.width, "heightPoints": window.frame.height]
        }
    }

    static func preview(_ fields: MCPFields) async throws -> [String: Any] {
        let target = try Target(fields)
        let window = try await resolve(target)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = configuration(for: filter, maximumWidth: 1_280, frameTicks: 2_000)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw MCPToolError("无法编码目标窗口预览。")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw MCPToolError("无法保存目标窗口预览。") }
        return ["windowId": window.windowID, "width": image.width, "height": image.height,
                "mimeType": "image/png", "imageBase64": (data as Data).base64EncodedString()]
    }

    func start(_ fields: MCPFields, directory: URL, canvas: Canvas, confirmPointWindow: Bool = false) throws -> [String: Any] {
        guard running == nil else { throw MCPToolError("当前已有录制任务。") }
        guard CGPreflightScreenCaptureAccess() else { throw Self.noPermission }
        let target = try Target(fields)
        let page = try fields.string("pageURL").map { text -> URL in
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host != nil, target.bundleID != nil else {
                throw MCPToolError("pageURL 需要有效的 HTTP(S) 页面和浏览器 bundleId。")
            }
            return url
        }
        guard target.windowID != nil || target.bundleID != nil else {
            throw MCPToolError("请选择 windowId 或 bundleId。")
        }
        let launch = try fields.flag("launchApplication") ?? false
        guard !launch || target.bundleID != nil else { throw MCPToolError("启动应用需要 bundleId。") }
        let steps: [Action]
        if let raw = fields.values["actions"] {
            guard let list = raw as? [[String: Any]], list.count <= 120 else { throw MCPToolError("actions 最多 120 步。") }
            steps = try list.map { try Action(MCPFields($0)) }
        } else { steps = [] }
        if !steps.isEmpty && !AXIsProcessTrusted() {
            throw MCPToolError("录屏中的鼠标和键盘动作需要 macOS「辅助功能」授权给 OKut。")
        }
        let duration = try fields.number("durationSeconds", in: 0.5...300) ?? 15
        guard steps.reduce(0, { $0 + $1.duration }) <= duration else {
            throw MCPToolError("动作时长超过录制时长。")
        }
        let width = try fields.integer("maximumWidth", in: 320...7680).map(Int.init) ?? min(7_680, max(320, canvas.width))
        let cursor = try fields.flag("showCursor") ?? true
        let audio = try fields.flag("includeAudio") ?? false
        let description = try fields.string("description", required: true) ?? ""
        guard !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError("请填写录制描述。")
        }
        let job = Job(description: String(description.prefix(2_000)))
        jobs[job.id] = job
        running = job
        Task {
            defer { running = nil }
            do {
                if let bundle = target.bundleID, page != nil || launch {
                    try await Self.open(bundle, page: page)
                }
                let window = try await Self.awaitWindow(target, waitForLaunch: page != nil || launch)
                guard !job.stopRequested else { job.status = "cancelled"; return }
                job.windowID = window.windowID
                let output = directory.appendingPathComponent("Recording-\(job.id.uuidString).mp4")
                try await record(window, to: output, job: job, duration: duration, maximumWidth: width,
                                 frameTicks: canvas.frameTicks, showCursor: cursor, includeAudio: audio, actions: steps,
                                 confirmPointWindow: confirmPointWindow)
                job.status = "completed"
                job.result = output
            } catch {
                job.status = "failed"
                job.error = error.localizedDescription
            }
        }
        return job.info
    }

    func status(_ id: UUID, stop: Bool = false) throws -> [String: Any] {
        guard let job = jobs[id] else { throw MCPToolError("找不到录屏任务。") }
        if stop, running?.id == id { job.stopRequested = true }
        return job.info
    }

    func stopCurrent() { running?.stopRequested = true }

    private static let noPermission = MCPToolError("请在 macOS「隐私与安全性」的「屏幕与系统音频录制」授权 OKut 后重试。")

    private static func shareableWindows() async throws -> [SCWindow] {
        guard CGPreflightScreenCaptureAccess() else { throw noPermission }
        let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return available.windows.filter { $0.windowLayer == 0 && $0.owningApplication != nil && $0.frame.width >= 120 && $0.frame.height >= 100 }
    }

    private static func resolve(_ target: Target) async throws -> SCWindow {
        let matches = try await shareableWindows().filter { window in
            (target.windowID.map { $0 == window.windowID } ?? true) &&
            (target.bundleID.map { $0 == window.owningApplication?.bundleIdentifier } ?? true) &&
            (target.title.map { (window.title ?? "").localizedCaseInsensitiveContains($0) } ?? true)
        }
        guard matches.count == 1, let window = matches.first else {
            throw MCPToolError(matches.isEmpty ? "找不到目标窗口。" : "有多个匹配窗口，请使用 windowId 或 windowTitle。")
        }
        return window
    }

    private static func awaitWindow(_ target: Target, waitForLaunch: Bool) async throws -> SCWindow {
        guard waitForLaunch else { return try await resolve(target) }
        var failure: Error = MCPToolError("找不到目标窗口。")
        for _ in 0..<24 {
            do { return try await resolve(target) }
            catch { failure = error }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw failure
    }

    private static func open(_ bundle: String, page: URL?) async throws {
        guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            throw MCPToolError("找不到指定的本机应用。")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let page {
            _ = try await NSWorkspace.shared.open([page], withApplicationAt: application, configuration: configuration)
        } else {
            _ = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
        }
    }

    private static func configuration(for filter: SCContentFilter, maximumWidth: Int, frameTicks: Int64) -> SCStreamConfiguration {
        let settings = SCStreamConfiguration()
        let size = filter.contentRect.size
        let nativeWidth = max(2, Double(size.width) * Double(filter.pointPixelScale))
        let nativeHeight = max(2, Double(size.height) * Double(filter.pointPixelScale))
        let factor = min(1, Double(maximumWidth) / nativeWidth, 4_320 / nativeHeight)
        settings.width = max(2, Int(nativeWidth * factor) / 2 * 2)
        settings.height = max(2, Int(nativeHeight * factor) / 2 * 2)
        settings.minimumFrameInterval = CMTime(value: max(frameTicks, Canvas.minimumOutputFrameTicks), timescale: EditTime.scale)
        settings.showsCursor = true
        settings.ignoreShadowsSingleWindow = true
        settings.includeChildWindows = false
        return settings
    }

    private func record(_ window: SCWindow, to destination: URL, job: Job, duration: Double,
                        maximumWidth: Int, frameTicks: Int64, showCursor: Bool, includeAudio: Bool,
                        actions: [Action], confirmPointWindow: Bool) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(job.id.uuidString).mp4")
        defer { try? fm.removeItem(at: temporary) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let settings = Self.configuration(for: filter, maximumWidth: maximumWidth, frameTicks: frameTicks)
        settings.showsCursor = showCursor
        settings.capturesAudio = includeAudio
        settings.excludesCurrentProcessAudio = true
        let callbacks = RecordingCallbacks()
        let stream = SCStream(filter: filter, configuration: settings, delegate: callbacks)
        let output = SCRecordingOutputConfiguration()
        output.outputURL = temporary
        output.outputFileType = .mp4
        output.videoCodecType = .h264
        let recording = SCRecordingOutput(configuration: output, delegate: callbacks)
        try stream.addRecordingOutput(recording)
        try await stream.startCapture()
        do {
            try await waitUntil(callbacks, seconds: 8) { callbacks.started }
            job.status = "recording"
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: .seconds(duration))
            try await play(actions, window: window, until: end, clock: clock, job: job, callbacks: callbacks,
                           confirmPointWindow: confirmPointWindow)
            while clock.now < end && !job.stopRequested {
                if let error = callbacks.error { throw error }
                try await Task.sleep(for: .milliseconds(50))
            }
            job.status = "finishing"
            try await stream.stopCapture()
            try await waitUntil(callbacks, seconds: 15) { callbacks.finished }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        let video = try await MediaEngine.inspect(temporary)
        guard video.kind == .video, video.duration > 0 else { throw MCPToolError("录制结果没有可用画面。") }
        try fm.moveItem(at: temporary, to: destination)
    }

    private func waitUntil(_ callbacks: RecordingCallbacks, seconds: Double, condition: () -> Bool) async throws {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .seconds(seconds))
        while !condition() {
            if let error = callbacks.error { throw error }
            guard clock.now < end else { throw MCPToolError("录制超时。") }
            try await Task.sleep(for: .milliseconds(30))
        }
        if let error = callbacks.error { throw error }
    }

    private func play(_ actions: [Action], window: SCWindow, until end: ContinuousClock.Instant,
                      clock: ContinuousClock, job: Job, callbacks: RecordingCallbacks, confirmPointWindow: Bool) async throws {
        guard !actions.isEmpty, let pid = window.owningApplication?.processID,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        if !app.isActive {
            _ = app.activate(options: [])
            try await Task.sleep(for: .milliseconds(250))
        }
        let bounds = window.frame
        var point = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        if !bounds.contains(point) { point = CGPoint(x: bounds.midX, y: bounds.midY) }
        var held = false

        func mouse(_ event: CGEventType, _ location: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: event, mouseCursorPosition: location, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        defer { if held { mouse(.leftMouseUp, point) } }

        func checkTarget(at point: CGPoint? = nil) throws {
            guard app.isActive, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                                         kCGNullWindowID) as? [[String: Any]],
                  let current = windows.first(where: {
                      ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
                      ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                  }), (current[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window.windowID,
                  let frame = current[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: frame as CFDictionary) == bounds else {
                throw MCPToolError("目标窗口已移动、关闭或失去焦点，录制动作已停止。")
            }
            if confirmPointWindow, let point {
                let front = windows.first { row in
                    guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                          let raw = row[kCGWindowBounds as String] as? NSDictionary,
                          let rect = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return false }
                    return rect.contains(point)
                }
                guard (front?[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window.windowID else {
                    throw MCPToolError("操作位置被其他窗口遮挡，录制动作已停止。")
                }
            }
        }

        for action in actions {
            guard clock.now < end, !job.stopRequested else { break }
            if let error = callbacks.error { throw error }
            let target = action.point.map { n in
                CGPoint(x: bounds.minX + max(1, min(bounds.width - 1, n.x * bounds.width)),
                        y: bounds.minY + max(1, min(bounds.height - 1, n.y * bounds.height)))
            } ?? point
            try checkTarget(at: action.point.map { _ in target })
            if action.kind == .move && action.duration > 0 {
                let start = point
                let frames = max(1, Int((action.duration * 60).rounded()))
                for index in 1...frames {
                    guard clock.now < end, !job.stopRequested else { return }
                    let fraction = Double(index) / Double(frames)
                    let next = CGPoint(x: start.x + fraction * (target.x - start.x), y: start.y + fraction * (target.y - start.y))
                    if confirmPointWindow || index % 15 == 1 { try checkTarget(at: next) }
                    point = next
                    mouse(held ? .leftMouseDragged : .mouseMoved, point)
                    try await Task.sleep(for: .seconds(action.duration / Double(frames)))
                }
                continue
            }
            point = target
            switch action.kind {
            case .move: mouse(held ? .leftMouseDragged : .mouseMoved, point)
            case .down: mouse(.leftMouseDown, point); held = true
            case .up: mouse(.leftMouseUp, point); held = false
            case .click:
                mouse(.leftMouseDown, point)
                mouse(.leftMouseUp, point)
                held = false
            case .wait: break
            case .key:
                if let key = action.key {
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
                        event?.flags = action.flags
                        event?.postToPid(pid)
                    }
                }
            case .text:
                guard let text = action.text else { break }
                for (index, character) in text.enumerated() {
                    if confirmPointWindow && index.isMultiple(of: 16) {
                        guard !job.stopRequested, clock.now < end else { return }
                        try checkTarget()
                        await Task.yield()
                    }
                    let characters = Array(String(character).utf16)
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                        event?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
                        event?.postToPid(pid)
                    }
                }
            }
            let delay = clock.now.advanced(by: .seconds(action.duration))
            while clock.now < delay && clock.now < end && !job.stopRequested {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
    }
}

@MainActor
private final class RecordingCallbacks: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    var started = false
    var finished = false
    var error: Error?

    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.started = true }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.error = error }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finished = true }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.error = error }
    }
}
