import AVFoundation
import Observation

@MainActor @Observable
final class MicrophoneRecorder {
    enum Phase: Equatable {
        case idle, starting, recording(Date), saving
    }

    private(set) var phase = Phase.idle
    var isPresented = false
    var issue: String?
    @ObservationIgnored private var take: MicrophoneTake?

    func record(from deviceID: String, directory: URL, importFile: @escaping @MainActor (URL) async throws -> Void) {
        guard phase == .idle else { return }
        issue = nil
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "录音 \(formatter.string(from: Date())) \(UUID().uuidString.prefix(6)).wav"
        let file = directory.appendingPathComponent(name)
        phase = .starting
        let take = MicrophoneTake(started: { [weak self] in
            guard let self, phase == .starting else { return }
            phase = .recording(Date())
        }, finished: { [weak self] result in
            guard let self else { return }
            phase = .saving
            defer { self.take = nil; phase = .idle }
            do {
                try result.get()
                try await importFile(file)
                isPresented = false
            } catch {
                issue = error.localizedDescription
                if FileManager.default.fileExists(atPath: file.path) {
                    issue = "\(error.localizedDescription)\n录音文件位置：\(file.path)"
                }
            }
        })
        self.take = take
        take.start(deviceID: deviceID, file: file)
    }

    func stop() {
        guard phase != .idle, phase != .saving else { return }
        phase = .saving
        take?.stop()
    }
}

/// Each take owns its input and file output until AVFoundation finishes writing the file.
private final class MicrophoneTake: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.oakuno.okut.microphone", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioFileOutput()
    private var stopRequested = false
    private let started: @MainActor () -> Void
    private let finished: @MainActor (Result<Void, Error>) async -> Void

    init(started: @escaping @MainActor () -> Void,
         finished: @escaping @MainActor (Result<Void, Error>) async -> Void) {
        self.started = started
        self.finished = finished
    }

    func start(deviceID: String, file: URL) {
        queue.async { [self] in
            do {
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    throw MicrophoneError("请在系统设置中允许 OKut 使用麦克风。")
                }
                guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected, device.hasMediaType(.audio) else {
                    throw MicrophoneError("所选麦克风已断开，请重新选择。")
                }
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw MicrophoneError("无法使用所选麦克风。") }
                session.addInput(input)
                guard session.canAddOutput(output) else { throw MicrophoneError("无法建立录音输出。") }
                session.addOutput(output)
                output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
                                        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                                        AVLinearPCMIsNonInterleaved: false]
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                session.startRunning()
                guard session.isRunning, output.connection(with: .audio)?.isActive == true else {
                    throw MicrophoneError("麦克风没有可用的音频输入，请检查连接后重试。")
                }
                output.startRecording(to: file, outputFileType: .wav, recordingDelegate: self)
            } catch {
                finish(.failure(error))
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopRequested = true
            output.stopRecording()
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        queue.async { [self] in
            if stopRequested { output.stopRecording() }
            else { Task { @MainActor in started() } }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        queue.async { [self] in
            if let error = error as NSError?, error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                finish(.failure(error))
            } else {
                finish(.success(()))
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        session.stopRunning()
        Task { @MainActor in await finished(result) }
    }
}

private struct MicrophoneError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}
