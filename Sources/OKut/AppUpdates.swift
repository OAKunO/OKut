import AppKit
import OKutCore
import SwiftUI

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let bytes: Int64
    let changed: @Sendable (Int) -> Void
    init(bytes: Int64, changed: @escaping @Sendable (Int) -> Void) {
        self.bytes = bytes
        self.changed = changed
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > bytes { downloadTask.cancel(); return }
        changed(Int(totalBytesWritten * 100 / bytes))
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

@MainActor @Observable final class AppUpdates {
    static let shared = AppUpdates()
    private weak var workspace: DraftWorkspace?
    private let prefs = UserDefaults.standard
    private let target = Bundle.main.bundleURL
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    var automatic = UserDefaults.standard.object(forKey: "updates.auto") as? Bool ?? true {
        didSet {
            prefs.set(automatic, forKey: "updates.auto")
            if automatic { check() }
        }
    }
    var showGeneralSettings = false
    private(set) var release: UpdateRelease?
    private(set) var message = ""
    private(set) var progress: Int?
    private(set) var busy = false
    private(set) var ready: URL?
    private(set) var failed = false
    private(set) var lastSuccess = UserDefaults.standard.object(forKey: "updates.success") as? Date
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var download: Task<Void, Never>?

    private init() {
        if automatic, let data = prefs.data(forKey: "updates.catalog"), let candidate = try? UpdateRelease.parse(data),
           candidate.isNewer(than: version, build: build), candidate.supports(ProcessInfo.processInfo.operatingSystemVersion) {
            release = candidate
        }
    }

    func start(_ drafts: DraftWorkspace) {
        workspace = drafts
        guard timer == nil, build > 0, ProcessInfo.processInfo.environment["OKUT_DRAFT_PATH"] == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in AppUpdates.shared.check() }
        }
        check()
    }

    func check(manual: Bool = false) {
        guard workspace != nil, !busy, ready == nil, build > 0 else { return }
        let now = Date()
        if !manual {
            guard automatic, ProcessInfo.processInfo.environment["OKUT_DRAFT_PATH"] == nil,
                  UpdateRelease.nextCheck(success: lastSuccess, attempt: prefs.object(forKey: "updates.attempt") as? Date, now: now) == 0
            else { return }
        }
        prefs.set(now, forKey: "updates.attempt")
        busy = true
        failed = false
        message = "正在检查更新…"
        Task {
            defer { busy = false }
            do {
                let request = URLRequest(url: UpdateRelease.catalog, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == UpdateRelease.catalog else {
                    throw UpdateError.invalid
                }
                let candidate = try UpdateRelease.parse(data)
                prefs.set(data, forKey: "updates.catalog")
                lastSuccess = Date()
                prefs.set(lastSuccess, forKey: "updates.success")
                release = nil
                guard candidate.isNewer(than: version, build: build) else { message = "已是最新版本"; return }
                guard candidate.supports(ProcessInfo.processInfo.operatingSystemVersion) else {
                    message = "新版需要 macOS \(candidate.minimumSystemVersion) 或更高版本。"
                    return
                }
                release = candidate
                message = ""
            } catch {
                failed = true
                message = "暂时无法检查更新，请稍后重试。"
            }
        }
    }

    func fetch() {
        guard let release, !busy, ready == nil else { return }
        busy = true
        progress = 0
        failed = false
        message = "正在下载…"
        let reporter = DownloadProgress(bytes: release.bytes) { [weak self] percent in
            Task { @MainActor in
                if let previous = self?.progress, percent > previous { self?.progress = percent }
            }
        }
        download = Task {
            defer { busy = false; progress = nil; download = nil }
            let fm = FileManager.default
            let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: directory) }
                let (file, response) = try await URLSession.shared.download(for: URLRequest(url: release.download), delegate: reporter)
                guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else { throw UpdateError.download }
                let dmg = directory.appendingPathComponent("OKut.dmg")
                try fm.moveItem(at: file, to: dmg)
                try Task.checkCancellation()
                progress = nil
                message = "正在核对安装包和开发者签名…"
                let destination = target
                let staged = try await Task.detached(priority: .utility) {
                    try release.stage(dmg: dmg, beside: destination)
                }.value
                if Task.isCancelled {
                    try? fm.removeItem(at: staged.deletingLastPathComponent())
                    throw CancellationError()
                }
                ready = staged
                message = "已验证。安装时将保存草稿并重新打开 OKut。"
            } catch {
                failed = !Task.isCancelled
                message = failed ? error.localizedDescription : "已取消下载"
            }
        }
    }

    func cancel() { download?.cancel() }

    func cleanup() {
        cancel()
        if let ready { try? FileManager.default.removeItem(at: ready.deletingLastPathComponent()) }
        ready = nil
    }

    private var canRestart: Bool {
        guard let editor = workspace?.editor else { return true }
        return !editor.isExporting && !editor.isImporting && !editor.isRecognizingSpeech
            && !editor.isCreatingCompound && editor.generatingAIVideos.isEmpty && editor.videoChat.jobs.isEmpty
            && editor.microphone.phase == .idle && !editor.recordingTasks.isRunning && !editor.codexRecordingJobs.isRunning
            && !editor.speechWindowOpen
    }

    func restart() {
        guard !busy, let staged = ready, let release else { return }
        guard canRestart else { message = "请等当前任务结束并关闭智能剪口播窗口，再安装更新。"; return }
        busy = true
        message = "正在准备重新启动…"
        Task {
            defer { busy = false }
            do {
                let editor = workspace?.editor
                try await editor?.finishPendingSave()
                guard canRestart, editor === workspace?.editor else { message = "当前有任务在运行，请稍后安装。"; return }
                var arguments = ["--wait-for-update", String(ProcessInfo.processInfo.processIdentifier)]
                if let editor {
                    arguments += ["--open-draft", editor.mcpDraftURL.path, "--resume-ticks", String(editor.timelineTime),
                                  "--selected-clips", editor.selectedClipIDs.map(\.uuidString).joined(separator: ",")]
                }
                try release.install(staged, at: target) {
                    let launcher = Process()
                    launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    launcher.arguments = ["-n", target.path, "--args"] + arguments
                    try launcher.run()
                    launcher.waitUntilExit()
                    if launcher.terminationStatus != 0 { throw UpdateError.launch }
                }
                NSApp.terminate(nil)
            } catch {
                if case UpdateError.rollback = error { ready = nil } // Keep the original on disk.
                failed = true
                message = error.localizedDescription
            }
        }
    }
}

struct CheckUpdatesCommand: View {
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Button("检查更新…") {
            AppUpdates.shared.showGeneralSettings = true
            openSettings()
            AppUpdates.shared.check(manual: true)
        }
    }
}

struct UpdateSettings: View {
    @Bindable private var updates = AppUpdates.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("软件更新").font(.system(size: 15, weight: .semibold))
                Text("OKut \(updates.version) (\(updates.build))").font(.caption).foregroundStyle(Style.muted)
                Spacer()
                Button("检查更新") { updates.check(manual: true) }
                    .buttonStyle(QuietButtonStyle()).disabled(updates.busy || updates.ready != nil)
            }
            Toggle("每天自动检查更新", isOn: $updates.automatic)
                .toggleStyle(.switch).controlSize(.small).tint(Style.gold)
            if let release = updates.release {
                VStack(alignment: .leading, spacing: 7) {
                    Text("新版 OKut \(release.version)").bold()
                    Text(release.notes.joined(separator: "\n")).font(.caption).fixedSize(horizontal: false, vertical: true)
                    if let percent = updates.progress {
                        HStack {
                            ProgressView(value: Double(percent), total: 100).tint(Style.gold)
                            Text("\(percent)%").monospacedDigit()
                            Button("取消") { updates.cancel() }.buttonStyle(.plain)
                        }
                    } else if !updates.busy {
                        Button(updates.ready == nil ? "下载更新" : "安装并重新启动") {
                            if updates.ready == nil { updates.fetch() } else { updates.restart() }
                        }.buttonStyle(WarmButtonStyle(prominent: true))
                    }
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Style.surface, in: RoundedRectangle(cornerRadius: 8))
            }
            if !updates.message.isEmpty {
                Text(updates.message).font(.caption).foregroundStyle(updates.failed ? Style.warning : Style.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let date = updates.lastSuccess {
                Text("上次检查 \(date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(Style.muted)
            }
            if updates.failed { Link("前往 GitHub Releases", destination: UpdateRelease.latest) }
        }
    }
}
