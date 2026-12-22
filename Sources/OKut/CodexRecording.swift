import ApplicationServices
import AppKit
import OKutCore

@MainActor
final class CodexRecordingJobs {
    private var worker: Process?
    private var activeDirectory: URL?

    var isRunning: Bool { worker?.isRunning == true }

    func preflight(requiresInput: Bool) async throws -> [String: Any] {
        try await query(["preflight", requiresInput ? "input" : "passive"])
    }

    func windows() async throws -> [String: Any] {
        try await query(["windows"])
    }

    func preview(_ fields: MCPFields) async throws -> [String: Any] {
        try fields.only("projectId", "windowId", "bundleId", "windowTitle")
        let windowID = try fields.integer("windowId", in: 1...Int64(UInt32.max))
        let bundle = try fields.string("bundleId")
        guard windowID != nil || bundle?.isEmpty == false else { throw MCPToolError("请指定目标 windowId 或 bundleId。") }
        let data = try JSONSerialization.data(withJSONObject: fields.values)
        return try await query(["preview", String(decoding: data, as: UTF8.self)])
    }

    private func query(_ arguments: [String]) async throws -> [String: Any] {
        let process = try Self.worker(arguments: arguments)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = await Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }.value
        guard let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw MCPToolError("后台录屏 worker 没有返回查询结果。")
        }
        return info
    }

    func start(_ fields: MCPFields, directory: URL, canvas: Canvas, document: URL) throws -> [String: Any] {
        guard !isRunning else { throw MCPToolError("当前已有后台 Codex 实录任务。") }
        var payload = try CodexRecordingRequest(fields, canvas: canvas).values
        payload["parentPid"] = getpid()
        let id = UUID()
        let folder = Self.folder(for: id, in: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try CodexRecordingWorker.write(payload, to: folder.appendingPathComponent("request.json"))
        let initial: [String: Any] = ["jobId": id.uuidString, "status": "checking_permissions",
                                      "diagnosticsPath": folder.appendingPathComponent("status.json").path]
        try CodexRecordingWorker.write(initial, to: folder.appendingPathComponent("status.json"))
        do {
            let process = try Self.worker(arguments: ["capture", folder.path])
            process.environment = ProcessInfo.processInfo.environment.merging(["OKUT_AI_DOCUMENT":document.path]) { _, new in new }
            try process.run()
            worker = process
            activeDirectory = folder
            return initial
        } catch {
            var failed = initial
            failed["status"] = "failed"
            failed["error"] = error.localizedDescription
            try CodexRecordingWorker.write(failed, to: folder.appendingPathComponent("status.json"))
            return failed
        }
    }

    func status(_ id: UUID, in directory: URL, cancel: Bool) throws -> [String: Any] {
        let folder = Self.folder(for: id, in: directory)
        let file = folder.appendingPathComponent("status.json")
        guard var info = try? CodexRecordingWorker.read(file) else { throw MCPToolError("找不到后台录屏任务。") }
        let backendFile = folder.appendingPathComponent("backend.json")
        if let backend = try? CodexRecordingWorker.read(backendFile) {
            info["backend"] = backend
            info["backendDiagnosticsPath"] = backendFile.path
        }
        if ["completed", "blocked", "failed", "cancelled"].contains(info["status"] as? String ?? "") { return info }
        if folder == activeDirectory, isRunning {
            if cancel {
                try Data().write(to: folder.appendingPathComponent("cancel"), options: .atomic)
                info["status"] = "cancelling"
            }
        } else if let refreshed = try? CodexRecordingWorker.read(file),
                  ["completed", "blocked", "failed", "cancelled"].contains(refreshed["status"] as? String ?? "") {
            return refreshed
        } else {
            info["status"] = "failed"
            info["error"] = "后台录屏进程已退出，可查看任务诊断。"
        }
        return info
    }

    func stopCurrent() {
        guard isRunning, let activeDirectory else { return }
        try? Data().write(to: activeDirectory.appendingPathComponent("cancel"), options: .atomic)
    }

    private static func folder(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("Codex-\(id.uuidString)", isDirectory: true)
    }

    private static func worker(arguments: [String]) throws -> Process {
        guard let executable = Bundle.main.executableURL else { throw MCPToolError("找不到 OKut 可执行文件。") }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--okut-codex-recording"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }
}

@MainActor private struct CodexRecordingRequest {
    let values: [String: Any]

    init(_ fields: MCPFields, canvas: Canvas) throws {
        try fields.only("projectId", "description", "windowId", "bundleId", "windowTitle", "pageURL",
                        "launchApplication", "durationSeconds", "maximumWidth", "showCursor", "includeAudio", "approvedActions")
        let description = try fields.string("description", required: true)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (1...2_000).contains(description.count) else { throw MCPToolError("录屏描述需要 1 至 2000 个字符。") }
        let windowID = try fields.integer("windowId", in: 1...Int64(UInt32.max))
        let bundle = try fields.string("bundleId")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = try fields.string("windowTitle")
        guard windowID != nil || bundle?.isEmpty == false else { throw MCPToolError("请指定目标 windowId 或 bundleId。") }
        let launch = try fields.flag("launchApplication") ?? false
        let page = try fields.string("pageURL")
        if let page {
            guard let url = URLComponents(string: page), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil, bundle?.isEmpty == false, windowID == nil else {
                throw MCPToolError("pageURL 需要无账号密码的 HTTP(S) 地址及浏览器 bundleId。")
            }
        }
        guard !launch || (bundle?.isEmpty == false && windowID == nil) else {
            throw MCPToolError("启动应用需要 bundleId，且不能指定已有的 windowId。")
        }
        let duration = try fields.number("durationSeconds", in: 0.5...300) ?? 15
        let width = try fields.integer("maximumWidth", in: 320...7680) ?? Int64(min(7_680, max(320, canvas.width)))
        let raw = fields.values["approvedActions"] ?? [[String: Any]]()
        guard let actions = raw as? [[String: Any]], actions.count <= 120 else { throw MCPToolError("approvedActions 最多 120 步。") }
        var total = 0.0
        var held = false
        var requiresInput = false
        for action in actions {
            let step = MCPFields(action)
            try ScreenRecordingTasks.validateAction(step)
            let kind = try step.string("kind", required: true) ?? ""
            let hasPoint = ["move", "down", "up", "click"].contains(kind)
            let x = try step.number("x", in: 0...1), y = try step.number("y", in: 0...1)
            guard hasPoint == (x != nil && y != nil) else { throw MCPToolError("只有鼠标动作可提供坐标。") }
            if let string = try step.string("text") {
                guard kind == "text", !string.unicodeScalars.contains(where: {
                    $0.value < 32 || $0.value == 127 || $0.value == 0x2028 || $0.value == 0x2029
                }) else { throw MCPToolError("text 需要单行 Unicode 文字。换行或输入确认请使用单独批准的按键动作。") }
            }
            if kind != "key", step.values["key"] != nil || step.values["modifiers"] != nil {
                throw MCPToolError("key 和 modifiers 只能用于按键动作。")
            }
            if kind == "down" {
                guard !held else { throw MCPToolError("鼠标已按下。") }
                held = true
            } else if kind == "up" {
                guard held else { throw MCPToolError("鼠标还未按下。") }
                held = false
            } else if held, ["click", "key", "text"].contains(kind) {
                throw MCPToolError("鼠标按住期间请先松开，再点击、按键或输入文字。")
            }
            requiresInput = requiresInput || kind != "wait"
            total += try step.number("durationSeconds", in: 0...120) ?? 0
        }
        guard !held, total <= duration else { throw MCPToolError("请配对鼠标按下和松开，且动作总时长不能超过录制时长。") }
        var recording: [String: Any] = ["description": description, "durationSeconds": duration, "maximumWidth": width,
                                        "launchApplication": launch, "showCursor": try fields.flag("showCursor") ?? true,
                                        "includeAudio": try fields.flag("includeAudio") ?? false,
                                        "actions": requiresInput ? actions : []]
        recording["windowId"] = windowID
        recording["bundleId"] = bundle
        recording["windowTitle"] = title
        recording["pageURL"] = page
        values = ["recording": recording, "requiresInput": requiresInput, "frameTicks": canvas.frameTicks]
    }
}

@MainActor
enum CodexRecordingWorker {
    private static var script: URL? {
        Bundle.main.url(forResource: "codex_recording", withExtension: "py")
            ?? Bundle.module.url(forResource: "codex_recording", withExtension: "py")
    }

    private static var codex: String? {
        guard let gateway = ModelResources.script("model_gateway") else { return nil }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-IB", gateway.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return process.terminationStatus == 0 && !path.isEmpty ? path : nil
    }

    static func main(_ arguments: [String]) async {
        switch arguments.first {
        case "preflight":
            respond(preflight(requiresInput: arguments.last == "input"))
        case "windows", "preview":
            do {
                if arguments.first == "windows" {
                    respond(["windows": try await ScreenRecordingTasks.windows()])
                } else if arguments.count == 2, let fields = try JSONSerialization.jsonObject(with: Data(arguments[1].utf8)) as? [String: Any] {
                    respond(try await ScreenRecordingTasks.preview(MCPFields(fields)))
                }
            } catch {
                let permissions = preflight(requiresInput: false)
                respond(["status": permissions["screenRecording"] as? Bool == true ? "failed" : "blocked",
                         "error": error.localizedDescription, "preflight": permissions])
            }
        case "capture":
            guard arguments.count == 2 else { return }
            await capture(in: URL(fileURLWithPath: arguments[1], isDirectory: true))
        default: break
        }
    }

    private static func respond(_ info: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: info) { FileHandle.standardOutput.write(data) }
    }

    private static func preflight(requiresInput: Bool) -> [String: Any] {
        let screen = CGPreflightScreenCaptureAccess()
        let accessibility = AXIsProcessTrusted()
        let canPost = CGPreflightPostEventAccess()
        let executable = codex
        var blockers: [String] = []
        if !screen { blockers.append("screenRecordingRequired") }
        if requiresInput && (!accessibility || !canPost) { blockers.append("accessibilityRequired") }
        if executable == nil { blockers.append("codexMissing") }
        if script == nil { blockers.append("recordingComponentMissing") }
        var owner: [String: Any] = ["role": "okutRecordingWorker", "pid": getpid(), "parentPid": getppid(),
                                    "bundlePath": Bundle.main.bundleURL.path]
        owner["bundleId"] = Bundle.main.bundleIdentifier
        owner["executablePath"] = Bundle.main.executableURL?.path
        var info: [String: Any] = ["ready": blockers.isEmpty, "blockers": blockers, "permissionProcess": owner,
                                    "screenRecording": screen, "accessibility": accessibility, "canPostEvents": canPost,
                                    "requiresInput": requiresInput, "codexAvailable": executable != nil]
        info["codexPath"] = executable
        return info
    }

    private static func capture(in folder: URL) async {
        let status = folder.appendingPathComponent("status.json")
        var info = (try? read(status)) ?? [:]
        let parent = getppid()
        func cancelled() -> Bool {
            getppid() != parent || FileManager.default.fileExists(atPath: folder.appendingPathComponent("cancel").path)
        }
        func update(_ state: String, error: String? = nil, path: String? = nil) {
            info["status"] = state
            info["error"] = error
            info["path"] = path
            try? write(info, to: status)
        }
        let backend = folder.appendingPathComponent("backend.json")
        do {
            let request = try read(folder.appendingPathComponent("request.json"))
            guard let requiresInput = request["requiresInput"] as? Bool,
                  let recording = request["recording"] as? [String: Any], let frameTicks = request["frameTicks"] as? Int64,
                  let expectedParent = request["parentPid"] as? Int32 else {
                throw MCPToolError("录屏任务参数无效。")
            }
            let permissions = preflight(requiresInput: requiresInput)
            info["preflight"] = permissions
            if expectedParent != parent || cancelled() { update("cancelled"); return }
            guard permissions["ready"] as? Bool == true, let executable = permissions["codexPath"] as? String, let script,
                  let gateway = ModelResources.script("model_gateway") else {
                update("blocked", error: "后台录制未通过预检，请检查 blockers 和 permissionProcess。")
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-IB", script.path, "supervise", folder.path, executable, gateway.deletingLastPathComponent().path]
            process.currentDirectoryURL = folder
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            update("waiting_for_codex")
            let clock = ContinuousClock()
            let expiry = clock.now.advanced(by: .seconds(120))
            let handoff = folder.appendingPathComponent("capture.requested")
            while !FileManager.default.fileExists(atPath: handoff.path) {
                if cancelled() { update("cancelled"); return }
                guard process.isRunning, clock.now < expiry else {
                    let diagnostic = try? read(backend)
                    info["backend"] = diagnostic
                    if diagnostic?["blocker"] as? String == "codexApprovalRequired" {
                        update("blocked", error: "当前 Codex 策略要求批准录屏工具，后台任务未执行。")
                    } else {
                        update("failed", error: "后台 Codex 未触发录屏，可查看后台诊断。")
                    }
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            if cancelled() { update("cancelled"); return }
            try await recordApproved(MCPFields(recording), frameTicks: frameTicks, folder: folder,
                                     backendAlive: { process.isRunning }, isCancelled: cancelled, update: update)
            if let path = ProcessInfo.processInfo.environment["OKUT_AI_DOCUMENT"] {
                try? await ProjectAIContext.refresh(URL(fileURLWithPath: path))
            }
        } catch {
            let receipt: [String: Any] = ["status": "failed", "message": error.localizedDescription]
            try? write(receipt, to: folder.appendingPathComponent("capture.json"))
            update(cancelled() ? "cancelled" : "failed", error: cancelled() ? nil : error.localizedDescription)
        }
    }

    private static func recordApproved(_ fields: MCPFields, frameTicks: Int64, folder: URL,
                                       backendAlive: () -> Bool, isCancelled: () -> Bool,
                                       update: (String, String?, String?) -> Void) async throws {
        guard backendAlive(), !isCancelled() else {
            update(isCancelled() ? "cancelled" : "failed", nil, nil)
            return
        }
        let recorder = ScreenRecordingTasks()
        let temp = folder.appendingPathComponent("capture", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let canvas = Canvas(width: 1920, height: 1080, frameTicks: frameTicks)
        let initial = try recorder.start(fields, directory: temp, canvas: canvas, confirmPointWindow: true)
        guard let id = (initial["jobId"] as? String).flatMap(UUID.init(uuidString:)) else {
            throw MCPToolError("没有取到原生录制任务 ID。")
        }
        var previous = ""
        var stopped = false
        let clock = ContinuousClock()
        let duration = try fields.number("durationSeconds", in: 0.5...300) ?? 15
        let deadline = clock.now.advanced(by: .seconds(duration + 35))
        while true {
            if (isCancelled() || !backendAlive() || clock.now >= deadline), !stopped {
                stopped = true
                recorder.stopCurrent()
                update("cancelling", nil, nil)
            }
            let current = try recorder.status(id)
            switch current["status"] as? String {
            case "completed":
                guard !stopped, !isCancelled(), let source = current["path"] as? String else {
                    update(isCancelled() ? "cancelled" : "failed", nil, nil)
                    return
                }
                let output = folder.appendingPathComponent("result.mp4")
                try FileManager.default.moveItem(at: URL(fileURLWithPath: source), to: output)
                do {
                    try write(["status": "completed", "path": output.path], to: folder.appendingPathComponent("capture.json"))
                } catch {
                    try? FileManager.default.removeItem(at: output)
                    throw error
                }
                update("completed", nil, output.path)
                return
            case "failed":
                throw MCPToolError(current["error"] as? String ?? "真实窗口录屏失败。")
            case "cancelled":
                update(isCancelled() ? "cancelled" : "failed", nil, nil)
                return
            default:
                guard clock.now < deadline.advanced(by: .seconds(8)) else {
                    throw MCPToolError("录制窗口或录制设备没有及时完成。")
                }
                if !stopped, let state = current["status"] as? String, state != previous {
                    previous = state
                    update(state == "starting" ? "preparing_window" : state, nil, nil)
                }
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    nonisolated static func read(_ file: URL) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
            throw MCPToolError("无效的后台录屏数据。")
        }
        return value
    }

    nonisolated static func write(_ value: [String: Any], to file: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }
}
