import AVFoundation
import OKutCore
import XCTest

final class ClipTimingTests: XCTestCase {
    private let media = Media(url: URL(fileURLWithPath: "/tmp/clip-timing.mov"), start: 6000,
                              duration: 240_000, canvas: .standard, hasAudio: true)

    func testSpeedChangesDurationAndTrimsAndSplitsTheCorrectSourceFrames() throws {
        var draft = Draft()
        let video = draft.append(media)
        XCTAssertTrue(draft.editSpeed(video) { $0.rate.edit(2, at: 0) })
        let fast = try XCTUnwrap(draft.tracks[0].placements.first)
        XCTAssertEqual(fast.clip.duration, 120_000)
        XCTAssertEqual(fast.clip.sourceDuration, 240_000)
        XCTAssertEqual(draft.audioTracks[0].placements[0].clip.duration, 240_000)
        let head = try XCTUnwrap(draft.trim(video, edge: .leading, to: 20_000))
        XCTAssertEqual(head.clip.start, 46_000)
        XCTAssertEqual(head.clip.sourceDuration, 200_000)
        let tailID = try XCTUnwrap(draft.split(video, at: 60_000))
        let tail = try XCTUnwrap(draft.placements.first { $0.id == tailID })
        XCTAssertEqual(tail.clip.start, 126_000)
        XCTAssertEqual(tail.clip.duration, 60_000)
        XCTAssertEqual(tail.clip.sourceDuration, 120_000)
        XCTAssertNil(draft.trim(tailID, edge: .trailing, to: 200_000))
    }

    func testSpeedCurveFollowsSourcePointsAndConservesTheEntireSource() throws {
        var draft = Draft()
        let video = draft.append(media)
        XCTAssertTrue(draft.editSpeed(video) { speed in speed.rate.setKey(at: 0, enabled: true) })
        XCTAssertEqual(draft.tracks[0].placements[0].clip.duration, media.duration)
        XCTAssertTrue(draft.editSpeed(video) { speed in speed.rate.edit(4, at: 180_000) })
        let original = try XCTUnwrap(draft.tracks[0].placements.first)
        XCTAssertGreaterThan(original.clip.duration, 60_000)
        XCTAssertLessThan(original.clip.duration, 150_000)
        let map = original.clip.timeMap
        XCTAssertEqual(map.sourceOffset(at: Double(map.timelineOffset(at: 180_000))), 180_000, accuracy: 3)
        XCTAssertEqual(map.sourceOffset(at: Double(original.clip.duration)), media.duration)
        let tail = try XCTUnwrap(draft.split(video, at: 40_000))
        let parts = draft.tracks[0].placements
        XCTAssertEqual(parts.map(\.clip.sourceDuration).reduce(0, +), media.duration)
        XCTAssertEqual(parts.map(\.clip.duration).reduce(0, +), original.clip.duration)
        XCTAssertEqual(draft.track(for: tail)?.placements.count, 2)
        let decoded = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(decoded.tracks, draft.tracks)
    }

    func testVolumeKeyframesAndFadesRetainTheEnvelopeAcrossASplit() throws {
        var draft = Draft()
        draft.append(media)
        let audio = try XCTUnwrap(draft.audioTracks[0].placements.first?.id)
        XCTAssertTrue(draft.editAudio(audio) { settings in
            settings.volume.setKey(at: 0, enabled: true)
            settings.volume.edit(0.5, at: 120_000)
            settings.setFade(leading: true, length: 80_000, within: media.duration)
            settings.setFade(leading: false, length: 60_000, within: media.duration)
        })
        let envelope = try XCTUnwrap(draft.audioTracks[0].placements.first?.clip.audio)
        XCTAssertEqual(envelope.level(at: 0), 0)
        XCTAssertEqual(envelope.level(at: 40_000), 5.0 / 12, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: media.duration), 0)
        _ = try XCTUnwrap(draft.split(audio, at: 40_000))
        let head = try XCTUnwrap(draft.audioTracks[0].placements[0].clip.audio)
        let tail = try XCTUnwrap(draft.audioTracks[0].placements[1].clip.audio)
        XCTAssertEqual(head.level(at: 40_000), tail.level(at: 0), accuracy: 0.001)
        XCTAssertEqual(tail.level(at: 20_000), envelope.level(at: 60_000), accuracy: 0.001)
    }

    func testPitchChoiceSurvivesSplittingAndReloadingIndependentlyOfSpeed() throws {
        var draft = Draft()
        draft.append(media)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let original = try JSONEncoder().encode(draft)
        XCTAssertFalse(String(decoding: original, as: UTF8.self).contains("pitchFollowsSpeed"))
        draft = try JSONDecoder().decode(Draft.self, from: original)
        XCTAssertFalse(draft.audioTracks[0].placements[0].clip.changesPitch)
        try draft.setMCPClipProperties(audio, fields: MCPFields(["speed": ["changesPitch": true]]), localTime: 0)
        XCTAssertNil(draft.audioTracks[0].placements[0].clip.speed)
        let right = try XCTUnwrap(draft.split(audio, at: 60_000))
        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertTrue(draft.audioTracks[0].placements.allSatisfy { $0.clip.changesPitch })
        try draft.setMCPClipProperties(right, fields: MCPFields(["speed": ["reset": true]]), localTime: 0)
        XCTAssertEqual(draft.audioTracks[0].placements.map(\.clip.changesPitch), [true, false])
        XCTAssertEqual(draft.duration, media.duration)
    }

    @MainActor func testPitchOfAdjacentFastAndSlowClipsInPreviewAndMovie() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("440Hz.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        tone.frameLength = tone.frameCapacity
        let samples = try XCTUnwrap(tone.floatChannelData?[0])
        for i in 0..<Int(tone.frameLength) { samples[i] = Float(0.3 * sin(2 * .pi * 440 * Double(i) / 48_000)) }
        do { try AVAudioFile(forWriting: source, settings: format.settings).write(from: tone) }
        let asset = try await MediaEngine.inspect(source)
        var draft = Draft()
        draft.setCustomCanvas(Canvas(width: 160, height: 90, frameTicks: 2000))
        for (rate, changesPitch) in [(2.0, false), (2.0, true), (0.5, false), (0.5, true)] {
            let id = draft.append(asset)
            draft.editSpeed(id) { $0.rate.edit(rate, at: 0) }
            if changesPitch { draft.setChangesPitch(true, for: id) }
        }
        XCTAssertEqual(draft.audioTracks.count, 1)
        let preview = try await MediaEngine.preparePreview(draft)
        let previewAudio = folder.appendingPathComponent("preview.m4a")
        let writer = try XCTUnwrap(AVAssetExportSession(asset: preview.item.asset, presetName: AVAssetExportPresetAppleM4A))
        writer.audioMix = try XCTUnwrap(preview.item.audioMix)
        try await writer.export(to: previewAudio, as: .m4a)
        let movie = folder.appendingPathComponent("movie.mp4")
        let video = try await MediaEngine.render(draft)
        try await MediaEngine.export(try MediaEngine.makeExporter(video), to: movie)
        for url in [previewAudio, movie] {
            let file = try AVAudioFile(forReading: url)
            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: output)
            let pcm = try XCTUnwrap(output.floatChannelData?[0])
            let sampleRate = file.processingFormat.sampleRate
            for (start, expected) in [(0.4, 440.0), (1.4, 880.0), (3.0, 440.0), (7.0, 220.0)] {
                let first = Int(start * sampleRate), last = first + Int(0.4 * sampleRate)
                guard last < Int(output.frameLength) else { return XCTFail("Missing audio at \(start)s") }
                let cycles = (first..<last).count { pcm[$0] <= 0 && pcm[$0 + 1] > 0 }
                XCTAssertEqual(Double(cycles) / 0.4, expected, accuracy: 5, "\(url.lastPathComponent) at \(start)s")
            }
        }
    }

    func testDecibelFaderAndLegacyVolumeKeysRoundTrip() throws {
        XCTAssertEqual(ClipGain.position(for: 0), 0.4)
        XCTAssertEqual(ClipGain.decibels(at: 0), -.infinity)
        XCTAssertEqual(ClipGain.linear(decibels: -.infinity), 0)
        XCTAssertEqual(ClipGain.decibels(linear: 0.5), -6.0206, accuracy: 0.0001)
        for db in [-120.0, -50, -6, 0, 6, 50] {
            XCTAssertEqual(ClipGain.decibels(at: ClipGain.position(for: db)), db, accuracy: 0.00001)
            XCTAssertEqual(ClipGain.decibels(linear: ClipGain.linear(decibels: db)), db, accuracy: 0.00001)
        }
        var draft = Draft()
        draft.append(media)
        let id = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        try draft.setMCPClipProperties(id, fields: MCPFields(["audio": ["volume": 0.5]]), localTime: 0)
        try draft.editMCPKeyframe(id, property: "volume", time: 0, end: nil, enabled: true, curve: nil)
        try draft.setMCPClipProperties(id, fields: MCPFields(["audio": ["volumeDB": 50]]), localTime: 60_000)
        try draft.setMCPClipProperties(id, fields: MCPFields(["audio": ["volume": 0]]), localTime: 120_000)
        let stored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let audio = try XCTUnwrap(stored.audioTracks.first?.placements.first?.clip.audio)
        XCTAssertEqual(audio.level(at: 0), 0.5)
        XCTAssertEqual(audio.level(at: 60_000), sqrt(100_000.0), accuracy: 0.00001)
        XCTAssertEqual(audio.level(at: 120_000), 0)
    }

    @MainActor func testPreviewMixAndEncodedMovieApplyBoostCutAndMute() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("levels.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(buffer.frameLength) {
            samples[i] = Float((i < 96_000 ? 0.001 : 0.3) * sin(2 * .pi * 440 * Double(i) / 48_000))
        }
        do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        var draft = Draft()
        draft.setCustomCanvas(Canvas(width: 160, height: 90, frameTicks: 2000))
        let unity = draft.append(try await MediaEngine.inspect(url))
        let boost = try XCTUnwrap(draft.split(unity, at: 60_000))
        let cut = try XCTUnwrap(draft.split(boost, at: 120_000))
        let mute = try XCTUnwrap(draft.split(cut, at: 180_000))
        for (id, db) in [(boost, 50.0), (cut, -50.0), (mute, -Double.infinity)] {
            XCTAssertTrue(draft.editAudio(id) { $0.volume.edit(ClipGain.linear(decibels: db), at: 0) })
        }

        let preview = try await MediaEngine.preparePreview(draft)
        let previewAudio = folder.appendingPathComponent("preview.m4a")
        let previewExport = try XCTUnwrap(AVAssetExportSession(asset: preview.item.asset, presetName: AVAssetExportPresetAppleM4A))
        previewExport.audioMix = try XCTUnwrap(preview.item.audioMix)
        try await previewExport.export(to: previewAudio, as: .m4a)
        let movie = folder.appendingPathComponent("levels.mp4")
        let render = try await MediaEngine.render(draft)
        try await MediaEngine.export(try MediaEngine.makeExporter(render), to: movie)
        for rendered in [previewAudio, movie] {
            let output = try AVAudioFile(forReading: rendered)
            let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: AVAudioFrameCount(output.length)))
            try output.read(into: decoded)
            let pcm = try XCTUnwrap(decoded.floatChannelData?[0])
            let sampleRate = output.processingFormat.sampleRate
            func peak(_ second: Double) -> Double {
                let first = Int(second * sampleRate), last = first + Int(sampleRate / 10)
                guard last <= Int(decoded.frameLength) else { XCTFail("Missing audio at \(second)s"); return -1 }
                return Double((first..<last).reduce(Float.zero) { max($0, abs(pcm[$1])) })
            }
            let reference = peak(0.75)
            XCTAssertGreaterThan(reference, 0.0004)
            XCTAssertEqual(20 * log10(peak(1.85) / reference), 50, accuracy: 0.5)
            XCTAssertEqual(20 * log10(peak(2.1) / (reference * 300)), -50, accuracy: 0.5)
            XCTAssertEqual(peak(3.1), 0)
        }
    }

    @MainActor
    func testPreviewCanBoostMonoPunchInBetweenStereoSegmentsOnOneTimelineTrack() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func makeAudio(channels: AVAudioChannelCount) throws -> URL {
            let url = folder.appendingPathComponent("tone-\(channels).wav")
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
            pcm.frameLength = pcm.frameCapacity
            for channel in 0..<Int(channels) {
                let samples = try XCTUnwrap(pcm.floatChannelData?[channel])
                for i in 0..<Int(pcm.frameLength) { samples[i] = Float(0.1 * sin(2 * .pi * 440 * Double(i) / 48_000)) }
            }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: pcm)
            return url
        }
        let stereo = try await MediaEngine.inspect(makeAudio(channels: 2))
        let mono = try await MediaEngine.inspect(makeAudio(channels: 1))
        var draft = Draft()
        draft.setCustomCanvas(Canvas(width: 160, height: 90, frameTicks: 2000))
        _ = draft.append(stereo)
        let punchIn = draft.append(mono)
        _ = draft.append(stereo)
        XCTAssertEqual(draft.audioTracks.count, 1)
        let preview = try await MediaEngine.preparePreview(draft)
        let tracks = try await preview.item.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        let middle = CMTime(value: 3, timescale: 4)
        let monoTrack = try XCTUnwrap(tracks.first { $0.segment(forTrackTime: middle)?.isEmpty == false })
        XCTAssertTrue(draft.editAudio(punchIn) { $0.volume.edit(1.5, at: 0) })
        preview.updateAudio(from: draft)
        let tapped = try XCTUnwrap(preview.item.audioMix).inputParameters.filter { $0.audioTapProcessor != nil }
        XCTAssertEqual(tapped.map(\.trackID), [monoTrack.trackID])
    }

    func testVariableSpeedAndAudioEnvelopeReachMP4() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) { samples[index] = Float(sin(Double(index) * .pi / 50) * 0.3) }
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            try file.write(from: buffer)
        }
        let asset = try await MediaEngine.inspect(source)
        var draft = Draft()
        let id = draft.append(asset)
        XCTAssertTrue(draft.editSpeed(id) { speed in
            speed.rate.edit(2, at: 0)
            speed.rate.setKey(at: 0, enabled: true)
            speed.rate.edit(3, at: 90_000)
        })
        let duration = draft.duration
        XCTAssertTrue(draft.editAudio(id) { audio in
            audio.volume.setKey(at: 0, enabled: true)
            audio.volume.edit(0.5, at: duration / 2)
            audio.setFade(leading: true, length: duration / 4, within: duration)
            audio.setFade(leading: false, length: duration / 4, within: duration)
        })
        let video = try await MediaEngine.render(draft)
        let mix = try XCTUnwrap(video.audioMix?.inputParameters.first)
        XCTAssertEqual(mix.audioTimePitchAlgorithm, .spectral)
        let target = folder.appendingPathComponent("SpeedAndFades.mp4")
        let exporter = try MediaEngine.makeExporter(video)
        try await MediaEngine.export(exporter, to: target)
        let exported = AVURLAsset(url: target)
        let tracks = try await exported.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let exportedDuration = try await exported.load(.duration)
        XCTAssertEqual(exportedDuration.seconds, EditTime.seconds(duration), accuracy: 1.0 / 30)
        let file = try AVAudioFile(forReading: target)
        let audioBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: audioBuffer)
        let outputSamples = try XCTUnwrap(audioBuffer.floatChannelData?[0])
        let count = Int(audioBuffer.frameLength)
        func amplitude(in fraction: Range<Double>) -> Double {
            let range = Int(fraction.lowerBound * Double(count))..<Int(fraction.upperBound * Double(count))
            return sqrt(range.reduce(0.0) { $0 + Double(outputSamples[$1] * outputSamples[$1]) } / Double(range.count))
        }
        let body = amplitude(in: 0.38..<0.48)
        XCTAssertGreaterThan(body, 0.02)
        XCTAssertLessThan(amplitude(in: 0.03..<0.07), body * 0.5)
        XCTAssertLessThan(amplitude(in: 0.90..<0.96), body * 0.5)
    }
}
