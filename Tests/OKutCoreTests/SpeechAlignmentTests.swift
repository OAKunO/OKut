import AVFoundation
import XCTest
@testable import OKutCore

final class SpeechAlignmentTests: XCTestCase {
    func testGeneratedCaptionsUseSimplifiedChineseAndKeepCharacterTiming() throws {
        let data = Data("""
        {
          "text": "剪輯 OKut 影片",
          "words": [
            {"text": "剪輯", "type": "word", "characters": [
              {"text": "剪", "start": 0.1, "end": 0.2},
              {"text": "輯", "start": 0.2, "end": 0.3}
            ]},
            {"text": " OKut", "type": "word", "characters": [
              {"text": "O", "start": 0.3, "end": 0.4},
              {"text": "K", "start": 0.4, "end": 0.5},
              {"text": "u", "start": 0.5, "end": 0.6},
              {"text": "t", "start": 0.6, "end": 0.7}
            ]},
            {"text": " 影片", "type": "word", "characters": [
              {"text": "影", "start": 0.7, "end": 0.8},
              {"text": "片", "start": 0.8, "end": 0.9}
            ]}
          ]
        }
        """.utf8)
        let transcript = try SpeechAlignment.decodeLocalTranscript(data, duration: 120_000)
        var draft = Draft()
        let audioID = draft.append(Media(url: URL(fileURLWithPath: "/tmp/simplified.wav"), start: 0,
                                         duration: 120_000, canvas: .standard, hasAudio: true, kind: .audio))
        let audio = try XCTUnwrap(draft.placements.first(where: { $0.id == audioID }))
        let generated = try draft.addSpeechCaptions(transcript, to: audio).first
        let style = try XCTUnwrap(generated.clip.textStyle)
        let timing = try XCTUnwrap(style.captionTiming)
        XCTAssertEqual(style.content, "剪辑 OKut 影片")
        XCTAssertEqual(timing.text, style.content)
        XCTAssertEqual(timing.units.map(\.characterOffset), [0, 1, 3, 4, 5, 6, 8, 9])
        XCTAssertEqual(timing.units.map(\.sourceStart), [6_000, 12_000, 18_000, 24_000, 30_000, 36_000, 42_000, 48_000])
    }

    func testSpeechCaptionPresetStaysVisibleAtDifferentCanvasSizes() throws {
        let cases = [(3840, 2160, 155), (640, 360, 26), (854, 480, 34), (1280, 720, 52),
                     (1920, 1080, 78), (2560, 1440, 103), (7680, 4320, 310),
                     (1080, 1920, 78), (2160, 3840, 155), (1080, 1080, 78)]
        let renderer = CIContext()
        var reference: CGRect?
        for (width, height, fontSize) in cases {
            let offset = 780 * Double(height) / 2160
            var draft = Draft()
            draft.setCustomCanvas(Canvas(width: width, height: height, frameTicks: 2_000))
            _ = draft.append(Media(url: URL(fileURLWithPath: "/tmp/speech-preset.wav"), start: 0,
                                   duration: 240_000, canvas: .standard, hasAudio: true, kind: .audio))
            let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
            let transcript = SpeechAlignment(units: [.init(character: "字", time: 20_000..<50_000)])
            let caption = try draft.addSpeechCaptions(transcript, to: audio).first
            let style = try XCTUnwrap(caption.clip.textStyle)
            XCTAssertEqual(style.fontSize, fontSize)
            XCTAssertEqual(style.transform, TextTransform(x: 0, y: offset, scale: 100))
            let size = CGSize(width: width, height: height)
            let bounds = try XCTUnwrap(style.bounds(in: size))
            XCTAssertGreaterThan(bounds.midY, size.height / 2)
            XCTAssertLessThan(bounds.maxY, size.height)
            // Measure the white ink using the same text raster and placement as export.
            let bitmap = try XCTUnwrap(style.appearance.raster(in: size, detail: 1))
            let picture = style.place(bitmap, in: size)
            let frame = picture.extent.integral
            let w = Int(frame.width), h = Int(frame.height)
            var rgba = [UInt8](repeating: 0, count: 4 * w * h)
            renderer.render(picture, toBitmap: &rgba, rowBytes: 4 * w, bounds: frame, format: .RGBA8,
                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            var ink = CGRect.null
            for y in 0..<h {
                for x in 0..<w where rgba[4 * (y * w + x)] >= 128 {
                    ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            XCTAssertFalse(ink.isNull)
            let edge = min(size.width, size.height)
            let geometry = CGRect(x: (frame.minX + ink.midX) / size.width,
                                  y: (frame.minY + ink.midY) / size.height,
                                  width: ink.width / edge, height: ink.height / edge)
            if let reference {
                XCTAssertEqual(geometry.origin.x, reference.origin.x, accuracy: 0.005)
                XCTAssertEqual(geometry.origin.y, reference.origin.y, accuracy: 0.006)
                XCTAssertEqual(geometry.width, reference.width, accuracy: 0.005)
                XCTAssertEqual(geometry.height, reference.height, accuracy: 0.005)
            } else { reference = geometry }

        }
    }

    func testFormattingSyncAcrossGeneratedCaptionTracksPreservesTextAndTiming() throws {
        var draft = Draft()
        _ = draft.append(Media(url: URL(fileURLWithPath: "/tmp/formatting.wav"), start: 0,
                               duration: 240_000, canvas: .standard, hasAudio: true, kind: .audio))
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        let first = try draft.addSpeechCaptions(.init(units: [.init(character: "甲", time: 20_000..<50_000)]), to: audio).first
        let second = try draft.addSpeechCaptions(.init(units: [.init(character: "乙", time: 80_000..<120_000)]), to: draft.timelineSpeechAudio).first
        let manual = draft.addText(at: 20_000)
        XCTAssertEqual(draft.tracks.filter { $0.kind == .text }.count, 3)

        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        func placement(_ id: UUID) throws -> PlacedClip {
            try XCTUnwrap(draft.placements.first { $0.id == id })
        }
        XCTAssertTrue(try XCTUnwrap(placement(first.id).clip.textStyle).isSpeechCaption)
        XCTAssertFalse(try XCTUnwrap(placement(manual.id).clip.textStyle).isSpeechCaption)

        XCTAssertTrue(draft.editText(second.id) {
            $0.fontFamily = "Helvetica"
            $0.transform = TextTransform(x: 8, y: 20, scale: 140)
        })
        let before = try placement(second.id)
        let newTransform = TextTransform(x: 46, y: first.clip.textStyle!.transform.y)
        XCTAssertTrue(draft.editText(first.id, syncingSpeechCaptions: true) {
            $0.content = "手动校正"
            $0.fontSize = 110
            $0.shadow = false
            $0.shadowStrength = 80
            $0.bold = true
            $0.boldStrength = 72
            $0.opacity = 48
            $0.transform = newTransform
        })
        let after = try placement(second.id)
        let style = try XCTUnwrap(after.clip.textStyle)
        XCTAssertEqual(style.transform, TextTransform(x: 46, y: 20, scale: 140))
        XCTAssertEqual(style.fontFamily, "Helvetica")
        XCTAssertEqual(style.fontSize, 110)
        XCTAssertFalse(style.shadow)
        XCTAssertEqual(style.shadowStrength, 80)
        XCTAssertTrue(style.bold)
        XCTAssertEqual(style.boldStrength, 72)
        XCTAssertEqual(style.opacity, 48)
        XCTAssertEqual(style.content, before.clip.textStyle?.content)
        XCTAssertEqual(style.captionTiming, before.clip.textStyle?.captionTiming)
        XCTAssertEqual(after.position, before.position)
        XCTAssertEqual(after.end, before.end)
        XCTAssertEqual(try placement(manual.id), manual)

        XCTAssertTrue(draft.editText(first.id) { $0.shadow = true })
        XCTAssertFalse(try XCTUnwrap(placement(second.id).clip.textStyle).shadow)
        XCTAssertTrue(draft.editText(manual.id, syncingSpeechCaptions: true) { $0.fontSize = 180 })
        XCTAssertEqual(try placement(second.id), after)
    }

    func testLocalTranscriptSeparatesSentencesAndRetainsCharacterTimes() throws {
        let data = Data("""
        {
          "text": "你好。自我介绍一下，我是一名26级新生。",
          "words": [
            {"type":"word","text":"你好","characters":[
              {"text":"你","start":0.821,"end":0.939},{"text":"好","start":0.946,"end":1.152}
            ]},
            {"type":"audio_event","text":"(breath)","start":1.17,"end":1.27},
            {"type":"word","text":"自我介绍一下","characters":[
              {"text":"自","start":1.291,"end":1.352},{"text":"我","start":1.352,"end":1.442},
              {"text":"介","start":1.442,"end":1.54},{"text":"绍","start":1.54,"end":1.62},
              {"text":"一","start":1.62,"end":1.72},{"text":"下","start":1.72,"end":1.85}
            ]},
            {"type":"word","text":"我","start":1.96,"end":2.03},
            {"type":"word","text":"是","start":2.03,"end":2.10},
            {"type":"word","text":"一","start":2.10,"end":2.17},
            {"type":"word","text":"名","start":2.17,"end":2.26},
            {"type":"word","text":"26","characters":[
              {"text":"2","start":2.26,"end":2.38},{"text":"6","start":2.38,"end":2.50}
            ]},
            {"type":"word","text":"级","start":2.50,"end":2.59},
            {"type":"word","text":"新","start":2.59,"end":2.71},
            {"type":"word","text":"生","start":2.71,"end":2.89}
          ]
        }
        """.utf8)
        var draft = Draft()
        let id = draft.append(Media(url: URL(fileURLWithPath: "/tmp/narration.wav"), start: 6_000,
                                    duration: 360_000, canvas: .standard, hasAudio: true, kind: .audio))
        XCTAssertTrue(draft.editSpeed(id) { $0.rate.edit(2, at: 0) })
        let audio = try XCTUnwrap(draft.move(id, to: 120_000))
        let alignment = try SpeechAlignment.decodeLocalTranscript(data, duration: audio.clip.duration)
        let captions = try draft.addSpeechCaptions(alignment, to: audio)
        XCTAssertEqual(captions.count, 3)

        var restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let clips = restored.tracks[0].placements
        XCTAssertEqual(clips.compactMap { $0.clip.textStyle?.content }, ["你好", "自我介绍一下", "我是一名26级新生"])
        let first = try XCTUnwrap(clips[0].clip.textStyle?.captionTiming)
        XCTAssertEqual(first.audioClipID, id)
        XCTAssertEqual(first.estimated, true)
        XCTAssertEqual(first.units.map(\.sourceStart), [104_520, 119_520])
        XCTAssertEqual(first.units.map(\.sourceEnd), [118_680, 144_240])
        XCTAssertEqual(first.units.map { clips[0].position + $0.start }, [169_260, 176_760])
        XCTAssertTrue(clips.allSatisfy { $0.position % restored.frameGrid.frameTicks == 0 })
        XCTAssertEqual(try XCTUnwrap(clips[1].clip.textStyle?.captionTiming).units.count, 6)

        let manualTitle = restored.addText(at: 360_000)
        XCTAssertTrue(restored.remove([clips[0].id]))
        XCTAssertNil(restored.track(for: clips[0].id))
        XCTAssertEqual(restored.track(for: clips[1].id)?.placements.first, clips[1])
        XCTAssertTrue(restored.remove(Set(clips.dropFirst().map(\.id))))
        XCTAssertEqual(Set(restored.placements.map(\.id)), [manualTitle.id, audio.id])
        XCTAssertEqual(restored.audioTracks.first?.placements, [audio])
        XCTAssertTrue(clips.allSatisfy { clip in !restored.media.contains { $0.id == clip.clip.mediaID } })
    }

    func testMissingCharacterTimestampsAndChangedClipAreRejected() throws {
        let incomplete = Data("""
        {"text":"你好","words":[{"type":"word","text":"你好","start":0.5,"end":1.0}]}
        """.utf8)
        XCTAssertThrowsError(try SpeechAlignment.decodeLocalTranscript(incomplete, duration: 180_000))
        let complete = Data("""
        {"text":"好","words":[{"type":"word","text":"好","start":0.5,"end":1.0}]}
        """.utf8)
        let alignment = try SpeechAlignment.decodeLocalTranscript(complete, duration: 180_000)
        var draft = Draft()
        let audioID = draft.append(Media(url: URL(fileURLWithPath: "/tmp/narration.wav"), start: 0, duration: 180_000,
                                         canvas: .standard, hasAudio: true, kind: .audio))
        let original = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        _ = draft.move(audioID, to: 120_000)
        XCTAssertThrowsError(try draft.addSpeechCaptions(alignment, to: original))
        XCTAssertEqual(draft.tracks.count, 1)
    }

    func testLocalSpeechExportKeepsSilenceAndExportsTheEditedAudioRange() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) {
            samples[index] = index < 48_000 ? 0 : Float(sin(Double(index) * .pi / 50) * 0.3)
        }
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            try file.write(from: buffer)
        }
        let media = try await MediaEngine.inspect(source)
        var draft = Draft()
        let id = draft.append(media)
        XCTAssertTrue(draft.editSpeed(id) { $0.rate.edit(2, at: 0) })
        let audio = try XCTUnwrap(draft.move(id, to: 120_000))
        let target = folder.appendingPathComponent("speech.m4a")
        try await MediaEngine.exportSpeechAudio(audio, from: media, to: target)
        let pcm = folder.appendingPathComponent("grid.pcm")
        try await MediaEngine.exportSpeechAudio(audio, from: media, to: pcm)
        let bytes = try Data(contentsOf: pcm)
        XCTAssertEqual(bytes.count / 2, 24_000, accuracy: 160)
        try bytes.withUnsafeBytes { raw in
            guard raw.count >= 28_800 else { throw SpeechAlignmentError.audioExportUnavailable }
            XCTAssertEqual(raw.loadUnaligned(fromByteOffset: 6_400, as: Int16.self), 0, accuracy: 3)
            XCTAssertTrue((11_200..<14_400).contains { abs(Int(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) > 3_000 })
        }
        let asset = AVURLAsset(url: target)
        let uploadedDuration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(uploadedDuration.seconds, 1.5, accuracy: 0.04)
        XCTAssertTrue(videoTracks.isEmpty)

        let file = try AVAudioFile(forReading: target)
        let recording = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: recording)
        let track = try XCTUnwrap(recording.floatChannelData?[0])
        let rate = recording.format.sampleRate
        XCTAssertLessThan(abs(track[Int(0.2 * rate)]), 0.01)
        XCTAssertGreaterThan((Int(0.7 * rate)..<Int(0.9 * rate)).map { abs(track[$0]) }.max() ?? 0, 0.10)
    }

    func testWhisperClockDoesNotDriftAcrossLongAACRecording() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("clock.m4a")
        let rate = 48_000, seconds = 121
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        do {
            let file = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1
            ])
            for second in 0..<seconds {
                samples.update(repeating: 0, count: rate)
                if second == 2 || second == 119 {
                    for i in 0..<4_800 { samples[i] = Float(sin(Double(i) * .pi / 24) * 0.6) }
                }
                try file.write(from: buffer)
            }
        }
        var draft = Draft()
        draft.append(try await MediaEngine.inspect(source))
        let pcm = folder.appendingPathComponent("speech.pcm")
        try await MediaEngine.exportSpeechAudio(draft.timelineSpeechAudio, to: pcm)
        let data = try Data(contentsOf: pcm)
        try data.withUnsafeBytes { bytes in
            func attack(around second: Int) throws -> Int {
                let start = (second - 1) * 16_000, end = min((second + 1) * 16_000, bytes.count / 2)
                return try XCTUnwrap((start..<end).first {
                    abs(Int(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) > 4000
                })
            }
            XCTAssertEqual(try attack(around: 119) - attack(around: 2), 117 * 16_000, accuracy: 16)
        }
    }

    func testTimelineMixPreservesTrackPositionsAndVolume() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<96_000 {
            samples[i] = Float(sin(2 * .pi * 440 * Double(i) / 48_000) * 0.35)
        }
        do {
            let output = try AVAudioFile(forWriting: source, settings: format.settings)
            try output.write(from: buffer)
        }
        var draft = Draft()
        let media = try await MediaEngine.inspect(source)
        let first = draft.append(media)
        XCTAssertNotNil(draft.move(first, to: 60_000))
        let second = try XCTUnwrap(draft.insert([media], at: .init(destination: .newTrack(before: nil), position: 120_000)))
        XCTAssertTrue(draft.editAudio(second.id) { $0.volume.edit(0.25, at: 0) })
        // A visual-only layer extends the timeline and shouldn't be read during audio prep.
        draft.append(Media(url: folder.appendingPathComponent("missing.png"), start: 0, duration: 360_000,
                           canvas: .standard, hasAudio: false, kind: .image))

        let target = folder.appendingPathComponent("mix.m4a")
        let timeline = draft.timelineSpeechAudio
        XCTAssertEqual(timeline.tracks.count, 2)
        try await MediaEngine.exportSpeechAudio(timeline, to: target)
        let pcm = folder.appendingPathComponent("mix.pcm")
        try await MediaEngine.exportSpeechAudio(timeline, to: pcm)
        let pcmBytes = try Data(contentsOf: pcm)
        XCTAssertGreaterThanOrEqual(pcmBytes.count, 16_000 * 2 * 39 / 10)
        func pcmPeak(_ seconds: Double) -> Double {
            let start = Int(16_000 * seconds)
            let end = min(start + 1_600, pcmBytes.count / 2)
            guard start < end else { return 0 }
            return pcmBytes.withUnsafeBytes { raw in
                Double((start..<end).map { abs(Int(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) }.max() ?? 0) / 32768
            }
        }
        XCTAssertLessThan(pcmPeak(0.6), 0.01)
        XCTAssertGreaterThan(pcmPeak(1.4), 0.20)
        XCTAssertGreaterThan(pcmPeak(2.4), pcmPeak(1.4) * 1.12)
        XCTAssertEqual(pcmPeak(3.4), pcmPeak(1.4) * 0.25, accuracy: 0.02)

        let file = try AVAudioFile(forReading: target)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 4, accuracy: 0.04)
        let mixed = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: mixed)
        let signal = try XCTUnwrap(mixed.floatChannelData?[0])
        let rate = file.processingFormat.sampleRate
        func peak(at seconds: Double) -> Float {
            let start = Int(seconds * rate)
            let end = min(Int((seconds + 0.1) * rate), Int(mixed.frameLength))
            guard end > start else { return 0 }
            return (start..<end).map { abs(signal[$0]) }.max() ?? 0
        }
        XCTAssertLessThan(peak(at: 0.6), 0.01)
        XCTAssertGreaterThan(peak(at: 1.4), 0.20)
        XCTAssertGreaterThan(peak(at: 2.4), peak(at: 1.4) * 1.12)
        XCTAssertEqual(peak(at: 3.4) / peak(at: 1.4), 0.25, accuracy: 0.05)
    }

    func testTimelineCaptionsRetainAbsoluteTimeAndRejectChangedMix() throws {
        let alignment = SpeechAlignment(units: [.init(character: "好", time: 129_000..<142_000)])
        var draft = Draft()
        let id = draft.append(Media(url: URL(fileURLWithPath: "/tmp/speech.wav"), start: 30_000, duration: 180_000,
                                    canvas: .standard, hasAudio: true, kind: .audio))
        let previous = draft.timelineSpeechAudio
        XCTAssertNotNil(draft.move(id, to: 60_000))
        XCTAssertThrowsError(try draft.addSpeechCaptions(alignment, to: previous))
        let current = draft.timelineSpeechAudio
        _ = try draft.addSpeechCaptions(alignment, to: current)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let clip = try XCTUnwrap(restored.tracks.first?.placements.first)
        let timing = try XCTUnwrap(clip.clip.textStyle?.captionTiming)
        let letter = try XCTUnwrap(timing.units.first)
        XCTAssertNil(timing.audioClipID)
        XCTAssertNil(timing.audioMediaID)
        XCTAssertEqual(letter.sourceStart, 129_000)
        XCTAssertEqual(clip.position + letter.start, 129_000)
        XCTAssertEqual(clip.position + letter.end, 142_000)
    }

}
