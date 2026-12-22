import AVFoundation
import MediaToolbox

/// Applies the clip envelope in timeline time. Adjacent clips can have independent
/// gains even when their source audio occupies the same composition track.
final class AudioGainTap {
    private struct Ramp {
        let start: Double
        let end: Double
        let gain: Double
        let slope: Double
    }

    private let ramps: [Ramp]
    private var format = AudioStreamBasicDescription()

    private init(placements: [PlacedClip]) {
        ramps = placements.flatMap { placement -> [Ramp] in
            guard let audio = placement.clip.audio else { return [] }
            let points = audio.mixPoints(duration: placement.clip.duration)
            return zip(points, points.dropFirst()).compactMap { a, b in
                let from = audio.level(at: a), to = audio.level(at: b)
                guard b > a, from != 1 || to != 1 else { return nil }
                return Ramp(start: Double(placement.position + a), end: Double(placement.position + b),
                            gain: from, slope: (to - from) / Double(b - a))
            }
        }
    }

    static func make(for placements: [PlacedClip]) -> MTAudioProcessingTap? {
        guard placements.contains(where: { $0.clip.audio != nil }) else { return nil }
        let state = AudioGainTap(placements: placements)
        guard !state.ramps.isEmpty else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(state).toOpaque(), init: { _, info, storage in
                storage.pointee = Unmanaged<AudioGainTap>.fromOpaque(info!).retain().toOpaque()
            }, finalize: { tap in
                Unmanaged<AudioGainTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            }, prepare: { tap, _, description in
                AudioGainTap.context(tap).format = description.pointee
            }, unprepare: nil, process: { tap, requested, _, buffers, produced, flags in
                var range = CMTimeRange.invalid
                guard MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, &range, produced) == noErr else {
                    produced.pointee = 0
                    return
                }
                guard produced.pointee > 0, range.start.isNumeric else { return }
                AudioGainTap.context(tap).apply(buffers, frames: produced.pointee, range: range)
            })
        var tap: MTAudioProcessingTap?
        let result = withExtendedLifetime(state) {
            MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        }
        return result == noErr ? tap : nil
    }

    private static func context(_ tap: MTAudioProcessingTap) -> AudioGainTap {
        Unmanaged<AudioGainTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    private func apply(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, range: CMTimeRange) {
        guard format.mSampleRate > 0 else { return }
        let scale = Double(EditTime.scale)
        let start = range.start.seconds * scale
        // Post-effects frames are already retimed. The reported source duration can
        // span a different interval when the clip has speed keyframes.
        let step = scale / format.mSampleRate
        var lower = 0, upper = ramps.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if ramps[mid].end <= start { lower = mid + 1 } else { upper = mid }
        }
        let floating = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bytes = Int(format.mBitsPerChannel) / 8
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            let channels = Int(buffer.mNumberChannels)
            guard let data = buffer.mData, channels > 0, bytes > 0 else { continue }
            let count = min(frames, Int(buffer.mDataByteSize) / (channels * bytes))
            var index = lower
            for frame in 0..<count {
                let tick = start + Double(frame) * step
                while index < ramps.count && ramps[index].end <= tick { index += 1 }
                guard index < ramps.count else { break }
                let ramp = ramps[index]
                guard tick >= ramp.start else { continue }
                let gain = ramp.gain + (tick - ramp.start) * ramp.slope
                for channel in 0..<channels {
                    let i = frame * channels + channel
                    switch (floating, bytes) {
                    case (true, 4): data.assumingMemoryBound(to: Float.self)[i] *= Float(gain)
                    case (true, 8): data.assumingMemoryBound(to: Double.self)[i] *= gain
                    case (false, 2):
                        let p = data.assumingMemoryBound(to: Int16.self)
                        p[i] = Int16(clamping: Int64((Double(p[i]) * gain).rounded()))
                    case (false, 4):
                        let p = data.assumingMemoryBound(to: Int32.self)
                        p[i] = Int32(clamping: Int64((Double(p[i]) * gain).rounded()))
                    default: break
                    }
                }
            }
        }
    }
}
