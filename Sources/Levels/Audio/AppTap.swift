import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Changes the volume of one app (one or more processes) with a Core Audio process tap:
///
/// - a private tap takes the app's sound (stereo mixdown) and mutes the original while it is read;
/// - a private aggregate device holds the tap, clocked by the output device the app should play on;
///   its IOProc runs the system-wide equalizer and the gain (ramped, so changes never click) and
///   puts the result in a ring buffer;
/// - an IOProc of Levels on the output device itself plays the ring buffer (built-in and USB
///   devices; on others the aggregate plays it, as its output).
///
/// Playing straight to the device, not through the aggregate's output, saves about 20 ms: the
/// aggregate writes its output about 950 frames ahead (its safety offsets), the device a few dozen.
/// The ~22 ms the tap's sound is old when it arrives is set by macOS and cannot be shortened.
///
/// The tap and the aggregate device are private to Levels: macOS removes them if Levels quits
/// or crashes, and the app plays normally again.
final class AppTap {
    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed (\(status))" }
    }

    static var bufferFrames: UInt32 = 64
    /// Time constant of the gain glide: changes follow the slider smoothly, never in steps.
    static let glide: Double = 0.012
    let processes: [AudioObjectID]
    let outputUID: String
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputID = AudioObjectID(kAudioObjectUnknown)
    private var outputProcID: AudioDeviceIOProcID?
    /// Whether the tap plays straight to the device (through the ring buffer) or through the aggregate.
    private(set) var direct = false
    private(set) var tapFormat = AudioStreamBasicDescription()

    /// Shared with the IO threads. Plain pointers, so the IOProcs do no reference counting.
    private let shared: UnsafeMutablePointer<Float>
    /// The tap's left and right channels, equalized before the gain (preallocated: no allocation
    /// on the IO thread).
    private let scratch: UnsafeMutablePointer<Float>
    private static let scratchFrames = 8192
    private let ring = TapRing()
    private var eq: EQProcessor?
    private static let targetGain = 0, currentGain = 1, inputPeak = 2, outputPeak = 3, cycles = 4, framesIn = 5,
                       framesOut = 6, inputAge = 7, outputAhead = 8, ringFill = 9, underruns = 10, slots = 11

    init(processes: [AudioObjectID], outputUID: String, gain: Float) throws {
        self.processes = processes
        self.outputUID = outputUID
        shared = .allocate(capacity: Self.slots)
        shared.initialize(repeating: 0, count: Self.slots)
        scratch = .allocate(capacity: Self.scratchFrames * 2)
        scratch.initialize(repeating: 0, count: Self.scratchFrames * 2)
        shared[Self.targetGain] = gain
        // Starts silent and glides to the gain: no click when the tap takes over.
        shared[Self.currentGain] = 0
        do {
            try start()
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
        shared.deallocate()
        scratch.deallocate()
    }

    var gain: Float {
        get { shared[Self.targetGain] }
        set { shared[Self.targetGain] = max(0, newValue) }
    }

    /// Where the delay goes, in frames (for tests): how old the tap's sound is when it arrives,
    /// how long it waits in the ring buffer, how far ahead of now the device plays it.
    var delayParts: (inputAge: Float, ring: Float, outputAhead: Float, underruns: Float) {
        (shared[Self.inputAge], shared[Self.ringFill], shared[Self.outputAhead], shared[Self.underruns])
    }

    /// Peak levels since the last call (for tests), and IO statistics.
    func readMeter() -> (input: Float, output: Float, cycles: Float, framesIn: Float, framesOut: Float) {
        let result = (shared[Self.inputPeak], shared[Self.outputPeak], shared[Self.cycles], shared[Self.framesIn], shared[Self.framesOut])
        shared[Self.inputPeak] = 0
        shared[Self.outputPeak] = 0
        return result
    }

    private func start() throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Levels"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw Failure(step: "AudioHardwareCreateProcessTap", status: status) }
        tapFormat = HAL.get(tapID, HAL.address(kAudioTapPropertyFormat), default: AudioStreamBasicDescription())

        guard let output = HAL.deviceID(forUID: outputUID) else { throw Failure(step: "find output device", status: -1) }
        outputID = output
        // The output device is in the aggregate as its clock only: the tap's sound then comes at
        // the device's own rate and pace, and the ring buffer neither fills up nor runs dry.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Levels",
            kAudioAggregateDeviceUIDKey: "local.levels.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw Failure(step: "AudioHardwareCreateAggregateDevice", status: status) }
        // Small IO buffers keep the added delay short; the work per buffer is a few multiplies.
        HAL.set(aggregateID, HAL.address(kAudioDevicePropertyBufferFrameSize), Self.bufferFrames)
        HAL.set(output, HAL.address(kAudioDevicePropertyBufferFrameSize), Self.bufferFrames)

        // The aggregate's input streams are the output device's own inputs (a USB interface has
        // some), then the tap's.
        let tapBuffer = HAL.streamCount(of: output, input: true)
        let tapChannels = max(Int(tapFormat.mChannelsPerFrame), 1)
        // The pair of channels macOS plays stereo on (System Settings > Sound > Configure Speakers).
        let stereo = HAL.array(output, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
                               of: UInt32.self)
        let left = Int(stereo.first ?? 1) - 1
        let right = Int(stereo.count > 1 ? stereo[1] : 2) - 1
        let shared = self.shared
        let ring = self.ring
        // Straight to the device only where it was measured to play the ring buffer cleanly:
        // built-in and USB. On an HDMI display the time stamps jumped and the buffer ran dry every
        // second or two; Bluetooth is untested. Those play through the aggregate's output (~45 ms).
        let transport: UInt32 = HAL.get(output, HAL.address(kAudioDevicePropertyTransportType), default: 0)
        let direct = ProcessInfo.processInfo.environment["LEVELS_DIRECT"].map { $0 == "1" }
            ?? (transport == kAudioDeviceTransportTypeBuiltIn || transport == kAudioDeviceTransportTypeUSB)
        self.direct = direct
        let rate = tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48000
        let coefficient = Float(1 - exp(-1 / (Self.glide * rate)))
        // The equalizer of the device this tap plays on.
        let eq = EQProcessor(rate: rate, shared: EQShared.forDevice(outputUID))
        self.eq = eq
        let eqL = scratch, eqR = scratch + Self.scratchFrames, eqFrames = Self.scratchFrames

        // The tap: equalizer and gain, into the ring buffer.
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { inNow, inInput, inInputTime, outOutput, _ in
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            shared[AppTap.cycles] += 1
            shared[AppTap.inputAge] = Float(inNow.pointee.mSampleTime - inInputTime.pointee.mSampleTime)
            // Silent unless the aggregate plays: with the direct path the device plays the ring buffer.
            let out = AppTap.stereoOutputs(outOutput, left, right)
            guard inputs.count > 0 else { return }
            let source = inputs[min(tapBuffer, inputs.count - 1)]
            guard let sourceData = source.mData?.assumingMemoryBound(to: Float.self) else { return }
            let sourceChannels = max(Int(source.mNumberChannels), 1)
            let frames = min(Int(source.mDataByteSize) / (MemoryLayout<Float>.size * sourceChannels), eqFrames)
            shared[AppTap.framesIn] = Float(frames)

            // The equalizer, on the tap's left and right (flat, it leaves them untouched).
            let rightIn = min(1, min(tapChannels, sourceChannels) - 1)
            var inPeak: Float = 0
            for f in 0..<frames {
                let l = sourceData[f * sourceChannels], r = sourceData[f * sourceChannels + rightIn]
                eqL[f] = l
                eqR[f] = r
                inPeak = max(inPeak, abs(l), abs(r))
            }
            eq.process(eqL, eqR, frames)

            let target = shared[AppTap.targetGain]
            var g = shared[AppTap.currentGain]
            for f in 0..<frames {
                // One-pole glide towards the target, sample by sample.
                g += (target - g) * coefficient
                eqL[f] = AppTap.softClip(eqL[f] * g)
                eqR[f] = AppTap.softClip(eqR[f] * g)
            }
            // Snap the last hundredth of a percent, so a steady gain is exact.
            shared[AppTap.currentGain] = abs(g - target) < 0.0001 ? target : g
            shared[AppTap.inputPeak] = max(shared[AppTap.inputPeak], inPeak)
            if direct {
                ring.write(eqL, eqR, frames)
            } else {
                for f in 0..<min(frames, out.frames) {
                    out.l?[f * out.strideL] = eqL[f]
                    out.r?[f * out.strideR] = eqR[f]
                }
                shared[AppTap.framesOut] = Float(out.frames)
                AppTap.meterOutput(out, shared)
            }
        }
        guard status == noErr, procID != nil else { throw Failure(step: "AudioDeviceCreateIOProcIDWithBlock", status: status) }

        if direct {
            // The device: plays the ring buffer on its stereo pair.
            status = AudioDeviceCreateIOProcIDWithBlock(&outputProcID, output, nil) { inNow, _, _, outOutput, inOutputTime in
                shared[AppTap.outputAhead] = Float(inOutputTime.pointee.mSampleTime - inNow.pointee.mSampleTime)
                let out = AppTap.stereoOutputs(outOutput, left, right)
                shared[AppTap.framesOut] = Float(out.frames)
                let read = ring.read(into: out.l, out.strideL, out.r, out.strideR, out.frames)
                shared[AppTap.ringFill] = Float(read.fill)
                if read.underrun { shared[AppTap.underruns] += 1 }
                AppTap.meterOutput(out, shared)
            }
            guard status == noErr, outputProcID != nil else { throw Failure(step: "AudioDeviceCreateIOProcIDWithBlock (output)", status: status) }
            status = AudioDeviceStart(output, outputProcID)
            guard status == noErr else { throw Failure(step: "AudioDeviceStart (output)", status: status) }
        }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw Failure(step: "AudioDeviceStart", status: status) }
    }

    /// The device's stereo pair in an output buffer list, after zeroing every buffer.
    @inline(__always) static func stereoOutputs(_ list: UnsafeMutablePointer<AudioBufferList>, _ left: Int, _ right: Int)
        -> (frames: Int, l: UnsafeMutablePointer<Float>?, strideL: Int, r: UnsafeMutablePointer<Float>?, strideR: Int) {
        var frames = 0, base = 0, strideL = 1, strideR = 1
        var l: UnsafeMutablePointer<Float>?, r: UnsafeMutablePointer<Float>?
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            let channels = max(Int(buffer.mNumberChannels), 1)
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
                let out = data.assumingMemoryBound(to: Float.self)
                frames = max(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
                if left >= base && left < base + channels { l = out + (left - base); strideL = channels }
                if right >= base && right < base + channels { r = out + (right - base); strideR = channels }
            }
            base += channels
        }
        return (frames, l, strideL, r, strideR)
    }

    /// The output level as the device gets it.
    @inline(__always) static func meterOutput(_ out: (frames: Int, l: UnsafeMutablePointer<Float>?, strideL: Int,
                                                      r: UnsafeMutablePointer<Float>?, strideR: Int),
                                              _ shared: UnsafeMutablePointer<Float>) {
        var peak: Float = 0
        for f in 0..<out.frames {
            if let l = out.l { peak = max(peak, abs(l[f * out.strideL])) }
            if let r = out.r { peak = max(peak, abs(r[f * out.strideR])) }
        }
        shared[AppTap.outputPeak] = max(shared[AppTap.outputPeak], peak)
    }

    /// Boost above 100%: a soft knee keeps peaks from clipping hard.
    @inline(__always) static func softClip(_ y: Float) -> Float {
        let a = abs(y)
        return a > 0.9 ? (y < 0 ? -1 : 1) * (0.9 + 0.1 * tanhf((a - 0.9) / 0.1)) : y
    }

    var aggregateSampleRate: Double {
        HAL.get(aggregateID, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0)
    }

    /// Tears down the tap and its aggregate device (also done by deinit; safe to call twice).
    func stop() {
        if outputID != kAudioObjectUnknown, let outputProcID {
            AudioDeviceStop(outputID, outputProcID)
            AudioDeviceDestroyIOProcID(outputID, outputProcID)
        }
        outputProcID = nil
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }
}

/// Single-producer, single-consumer stereo ring buffer between the tap's IO thread and the
/// device's. The reader keeps a small margin ahead of it: it starts once the margin is there, and
/// after a shortfall (the tap's thread late) it waits for a margin twice as large (32 frames at
/// first), up to 20 ms. Both IOProcs run on the output device's clock, so it rarely needs one.
final class TapRing: @unchecked Sendable {
    private static let capacity = 1 << 14
    private static let mask = capacity - 1
    private let data = UnsafeMutablePointer<Float>.allocate(capacity: TapRing.capacity * 2)
    private let written = Atomic<Int>(0)
    // Reader side only.
    private var readPosition = 0
    private var playing = false
    private var margin = 0

    init() { data.initialize(repeating: 0, count: Self.capacity * 2) }
    deinit { data.deallocate() }

    func write(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ frames: Int) {
        var w = written.load(ordering: .relaxed)
        for f in 0..<frames {
            let i = (w & Self.mask) * 2
            data[i] = l[f]
            data[i + 1] = r[f]
            w += 1
        }
        written.store(w, ordering: .releasing)
    }

    /// Plays `frames` frames into the two channels (either may be missing). Returns the frames
    /// that were waiting before the read, and whether it ran short.
    func read(into l: UnsafeMutablePointer<Float>?, _ strideL: Int, _ r: UnsafeMutablePointer<Float>?, _ strideR: Int,
              _ frames: Int) -> (fill: Int, underrun: Bool) {
        let w = written.load(ordering: .acquiring)
        var fill = w - readPosition
        if fill > Self.capacity / 2 || fill < 0 {
            // Far behind (a stall) or never started: start over at the margin.
            readPosition = w - min(w, margin + frames)
            fill = w - readPosition
        }
        if !playing {
            guard fill >= frames + margin else { return (fill, false) }
            playing = true
        }
        if fill < frames {
            playing = false
            margin = min(max(margin * 2, 32), 960)
            return (fill, true)
        }
        if fill > frames + margin * 4 + 256 {
            // Too much waiting (after a hiccup): catch up, so the delay stays short.
            readPosition = w - (frames + margin)
        }
        for f in 0..<frames {
            let i = (readPosition & Self.mask) * 2
            l?[f * strideL] = data[i]
            r?[f * strideR] = data[i + 1]
            readPosition += 1
        }
        return (fill, false)
    }
}
