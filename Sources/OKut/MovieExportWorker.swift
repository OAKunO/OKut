import AVFoundation
import OKutCore

/// The preview and the offline encoder must not share a live playback process.
enum MovieExportWorker {
    static let argument = "--okut-export-movie"

    static func export(_ draft: Draft, codec: VideoExportCodec, to destination: URL, replacingExisting: Bool,
                       progress: @MainActor @Sendable (Int) -> Void) async throws {
        guard let executable = Bundle.main.executableURL else { throw MediaError.exportUnavailable }
        let files = FileManager.default
        let folder = destination.deletingLastPathComponent().appendingPathComponent(".okut-export-" + UUID().uuidString,
                                                                                   isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        // The editor has already resolved any project-relative media URLs.
        try JSONEncoder().encode(draft).write(to: folder.appendingPathComponent("snapshot.json"))
        try Task.checkCancellation()
        let process = Process(), output = Pipe()
        process.executableURL = executable
        process.arguments = [argument, folder.path, codec.rawValue, String(getpid())]
        process.standardOutput = output
        try process.run()
        try await withTaskCancellationHandler {
            defer { process.waitUntilExit() }
            for try await line in output.fileHandleForReading.bytes.lines {
                if let percent = Int(line), (0...99).contains(percent) { await progress(percent) }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            let detail = try? String(contentsOf: folder.appendingPathComponent("error.txt"), encoding: .utf8)
            throw NSError(domain: "OKut.Export", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: detail ?? "视频编码进程已退出，请重新导出。"])
        }
        try MediaEngine.publishMovie(folder.appendingPathComponent("movie.mp4"), to: destination,
                                     replacingExisting: replacingExisting)
    }

    static func run(_ arguments: [String]) async -> Int32 {
        guard arguments.count == 3, let codec = VideoExportCodec(rawValue: arguments[1]),
              let owner = Int32(arguments[2]), owner == getppid() else { return 1 }
        let folder = URL(fileURLWithPath: arguments[0], isDirectory: true)
        let job = Task {
            let draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: folder.appendingPathComponent("snapshot.json")))
            let rendered = try await MediaEngine.render(draft)
            try Task.checkCancellation()
            let session = try MediaEngine.makeExporter(rendered, codec: codec)
            let updates = Task {
                var previous = -1
                for await state in session.states(updateInterval: 0.2) {
                    guard case .exporting(let value) = state else { continue }
                    let fraction = value.fractionCompleted
                    guard fraction.isFinite, fraction > 0 else { continue }
                    let percent = Int(min(0.99, fraction) * 100)
                    if percent > previous {
                        previous = percent
                        try FileHandle.standardOutput.write(contentsOf: Data("\(percent)\n".utf8))
                    }
                }
            }
            defer { updates.cancel() }
            try await session.export(to: folder.appendingPathComponent("movie.mp4"), as: .mp4)
        }
        let ownerExit = DispatchSource.makeProcessSource(identifier: owner, eventMask: .exit, queue: .global())
        ownerExit.setEventHandler { job.cancel() }
        ownerExit.resume()
        if getppid() != owner { job.cancel() }
        defer {
            ownerExit.cancel()
            if getppid() != owner { try? FileManager.default.removeItem(at: folder) }
        }
        do {
            try await job.value
            return 0
        } catch {
            try? error.localizedDescription.write(to: folder.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
            return 1
        }
    }
}
