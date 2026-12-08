// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS) || CODA_STREAMING_TESTS
@preconcurrency import AVFoundation
import MediaToolbox

/// Real-time 音效 DSP for the AVPlayer deck, attached per item through an
/// `MTAudioProcessingTap` on the item's audio mix.
///
/// The chain is deliberately small and allocation-free on the audio
/// thread: ten peaking biquads (the preset's internal curve — there is
/// no user EQ), mid/side stereo widening, a short feedback-delay
/// ambience for the live/3D presets, soft clipping, and an optional
/// speaker high-pass （外放增强）. Parameters are swapped under a lock
/// from the main actor; the tap only reads a snapshot.
final class AudioEffectProcessor: @unchecked Sendable {
    static let shared = AudioEffectProcessor()

    struct Parameters: Equatable {
        var gains: [Float] = Array(repeating: 0, count: 10)
        var width: Float = 1
        var ambience: Float = 0
        var saturation: Float = 0
        var speaker: Bool = false

        var isBypass: Bool {
            !speaker && width == 1 && ambience == 0 && saturation == 0
                && gains.allSatisfy { $0 == 0 }
        }
    }

    static let frequencies: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    private let lock = NSLock()
    private var parameters = Parameters()
    private var sampleRate: Double = 44100
    private var coefficients: [Biquad.Coefficients] = []
    private var highPass = Biquad.Coefficients.identity
    private var makeup: Float = 1
    private var dirty = true
    /// Per-channel filter memory, [channel][band].
    private var states: [[Biquad.State]] = []
    private var highPassStates: [Biquad.State] = []
    private var delayLines: [[Float]] = []
    private var delayIndex = 0
    private var isFloatFormat = true

    private init() {}

    func update(_ newParameters: Parameters) {
        lock.lock()
        if parameters != newParameters {
            parameters = newParameters
            dirty = true
        }
        lock.unlock()
    }

    var isBypass: Bool {
        lock.lock(); defer { lock.unlock() }
        return parameters.isBypass
    }

    /// Build an audio mix carrying the tap for `track`, or nil when the
    /// tap cannot be created (playback then proceeds unprocessed).
    func audioMix(for track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { _ in },
            prepare: { tap, maxFrames, format in
                let processor = Unmanaged<AudioEffectProcessor>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                processor.prepare(maxFrames: maxFrames, format: format.pointee)
            },
            unprepare: { _ in },
            process: { tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
                let processor = Unmanaged<AudioEffectProcessor>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                processor.process(tap: tap, frames: numberFrames, flags: flags,
                                  bufferList: bufferListInOut,
                                  framesOut: numberFramesOut, flagsOut: flagsOut)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private func prepare(maxFrames: CMItemCount, format: AudioStreamBasicDescription) {
        lock.lock()
        if format.mSampleRate > 0 { sampleRate = format.mSampleRate }
        isFloatFormat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
        dirty = true
        resetStateLocked()
        lock.unlock()
    }

    private func resetStateLocked() {
        states = Array(repeating: Array(repeating: Biquad.State(), count: Self.frequencies.count), count: 2)
        highPassStates = Array(repeating: Biquad.State(), count: 2)
        let left = max(Int(sampleRate * 0.113), 1)
        let right = max(Int(sampleRate * 0.167), 1)
        delayLines = [Array(repeating: 0, count: left), Array(repeating: 0, count: right)]
        delayIndex = 0
    }

    private func rebuildLocked() {
        coefficients = zip(Self.frequencies, parameters.gains).map { frequency, gain in
            Biquad.peaking(frequency: Double(frequency), gainDB: Double(gain),
                           q: 1.1, sampleRate: sampleRate)
        }
        highPass = Biquad.highPass(frequency: 140, q: 0.707, sampleRate: sampleRate)
        let peak = parameters.gains.max() ?? 0
        makeup = powf(10, -max(peak, 0) * 0.5 / 20)
        if states.isEmpty { resetStateLocked() }
        dirty = false
    }

    private func process(tap: MTAudioProcessingTap, frames: CMItemCount,
                         flags: MTAudioProcessingTapFlags,
                         bufferList: UnsafeMutablePointer<AudioBufferList>,
                         framesOut: UnsafeMutablePointer<CMItemCount>,
                         flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
        var timeRange = CMTimeRange()
        let status = MTAudioProcessingTapGetSourceAudio(
            tap, frames, bufferList, flagsOut, &timeRange, framesOut)
        guard status == noErr else { return }

        lock.lock()
        defer { lock.unlock() }
        if parameters.isBypass || !isFloatFormat { return }
        if dirty { rebuildLocked() }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        // Non-interleaved: one buffer per channel. Interleaved: a single
        // buffer whose channels are strided.
        let channels = buffers.count > 1 ? min(buffers.count, 2)
            : Int(buffers.first?.mNumberChannels ?? 1)
        guard channels >= 1, let first = buffers.first, first.mData != nil else { return }
        let frameCount = Int(framesOut.pointee)
        guard frameCount > 0 else { return }

        func sample(frame: Int, channel: Int) -> Float {
            if buffers.count > 1 {
                let buffer = buffers[channel]
                guard let data = buffer.mData else { return 0 }
                return data.assumingMemoryBound(to: Float.self)[frame]
            }
            return first.mData!.assumingMemoryBound(to: Float.self)[frame * channels + channel]
        }
        func store(_ value: Float, frame: Int, channel: Int) {
            if buffers.count > 1 {
                guard let data = buffers[channel].mData else { return }
                data.assumingMemoryBound(to: Float.self)[frame] = value
            } else {
                first.mData!.assumingMemoryBound(to: Float.self)[frame * channels + channel] = value
            }
        }

        for frame in 0..<frameCount {
            var left = sample(frame: frame, channel: 0)
            var right = channels > 1 ? sample(frame: frame, channel: 1) : left

            for band in coefficients.indices {
                left = Biquad.run(left, coefficients[band], &states[0][band])
                if channels > 1 {
                    right = Biquad.run(right, coefficients[band], &states[1][band])
                }
            }
            if parameters.speaker {
                left = Biquad.run(left, highPass, &highPassStates[0])
                if channels > 1 {
                    right = Biquad.run(right, highPass, &highPassStates[1])
                }
                // Presence lift so voices stay clear on a phone speaker.
                left *= 1.08
                right *= 1.08
            }
            if channels > 1, parameters.width != 1 {
                let mid = (left + right) * 0.5
                let side = (left - right) * 0.5 * parameters.width
                left = mid + side
                right = mid - side
            }
            if parameters.ambience > 0, delayLines.count == 2 {
                let wetLeft = delayLines[0][delayIndex % delayLines[0].count]
                let wetRight = delayLines[1][delayIndex % delayLines[1].count]
                delayLines[0][delayIndex % delayLines[0].count] = left + wetRight * 0.32
                delayLines[1][delayIndex % delayLines[1].count] = right + wetLeft * 0.32
                left += wetLeft * parameters.ambience
                right += wetRight * parameters.ambience
                delayIndex += 1
            }
            left = softClip(left * makeup)
            store(left, frame: frame, channel: 0)
            if channels > 1 {
                right = softClip(right * makeup)
                store(right, frame: frame, channel: 1)
            }
        }
    }

    private func softClip(_ value: Float) -> Float {
        let drive: Float = 1 + parameters.saturation * 2
        let driven = value * drive
        // tanh approximation, exact enough for a limiter ceiling.
        let squared = driven * driven
        return driven * (27 + squared) / (27 + 9 * squared) / drive
    }
}

/// RBJ biquad, direct form I.
private enum Biquad {
    struct Coefficients {
        var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
        static let identity = Coefficients()
    }

    struct State {
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    }

    static func run(_ input: Float, _ c: Coefficients, _ state: inout State) -> Float {
        let output = c.b0 * input + c.b1 * state.x1 + c.b2 * state.x2
            - c.a1 * state.y1 - c.a2 * state.y2
        state.x2 = state.x1
        state.x1 = input
        state.y2 = state.y1
        state.y1 = output
        return output
    }

    static func peaking(frequency: Double, gainDB: Double, q: Double,
                        sampleRate: Double) -> Coefficients {
        guard gainDB != 0, frequency < sampleRate / 2 else { return .identity }
        let amplitude = pow(10, gainDB / 40)
        let omega = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosine = cos(omega)
        let a0 = 1 + alpha / amplitude
        return Coefficients(
            b0: Float((1 + alpha * amplitude) / a0),
            b1: Float(-2 * cosine / a0),
            b2: Float((1 - alpha * amplitude) / a0),
            a1: Float(-2 * cosine / a0),
            a2: Float((1 - alpha / amplitude) / a0))
    }

    static func highPass(frequency: Double, q: Double, sampleRate: Double) -> Coefficients {
        let omega = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosine = cos(omega)
        let a0 = 1 + alpha
        return Coefficients(
            b0: Float(((1 + cosine) / 2) / a0),
            b1: Float(-(1 + cosine) / a0),
            b2: Float(((1 + cosine) / 2) / a0),
            a1: Float(-2 * cosine / a0),
            a2: Float((1 - alpha) / a0))
    }
}
#endif
