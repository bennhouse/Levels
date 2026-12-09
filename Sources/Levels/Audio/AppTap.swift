import AudioToolbox
import CoreAudio
import Foundation

/// Changes the volume of one app (one or more processes) with a Core Audio process tap:
///
/// - a private tap takes the app's sound (stereo mixdown) and mutes the original while it is read;
/// - a private aggregate device holds the tap and the output device the app should play on;
/// - its IOProc copies the tap to the output, times the gain (ramped, so changes never click).
///
/// The tap and the aggregate device are private to Levels: macOS removes them if Levels quits
/// or crashes, and the app plays normally again.
final class AppTap {
    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed (\(status))" }
    }

    static var bufferFrames: UInt32 = 128
    /// Time constant of the gain glide: changes follow the slider smoothly, never in steps.
    static let glide: Double = 0.012
    let processes: [AudioObjectID]
    let outputUID: String
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var tapFormat = AudioStreamBasicDescription()

    /// Shared with the IO thread. Plain pointers, so the IOProc does no reference counting.
    private let shared: UnsafeMutablePointer<Float>
    private static let targetGain = 0, currentGain = 1, inputPeak = 2, outputPeak = 3, cycles = 4, framesIn = 5, framesOut = 6

    init(processes: [AudioObjectID], outputUID: String, gain: Float) throws {
        self.processes = processes
        self.outputUID = outputUID
        shared = .allocate(capacity: 8)
        shared.initialize(repeating: 0, count: 8)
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
    }

    var gain: Float {
        get { shared[Self.targetGain] }
        set { shared[Self.targetGain] = max(0, newValue) }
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
        // Small IO buffers keep the added delay short (the default 512 frames add about 40 ms at
        // 48 kHz); the work per buffer is a multiply, so the CPU cost stays negligible.
        HAL.set(aggregateID, HAL.address(kAudioDevicePropertyBufferFrameSize), Self.bufferFrames)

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
        let rate = tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48000
        let coefficient = Float(1 - exp(-1 / (Self.glide * rate)))

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, inInput, _, outOutput, _ in
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            let outputs = UnsafeMutableAudioBufferListPointer(outOutput)
            shared[AppTap.cycles] += 1

            // Silence everywhere first: channels the tap doesn't feed stay quiet.
            for buffer in outputs {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            guard inputs.count > 0 else { return }
            let source = inputs[min(tapBuffer, inputs.count - 1)]
            guard let sourceData = source.mData?.assumingMemoryBound(to: Float.self) else { return }
            let sourceChannels = max(Int(source.mNumberChannels), 1)
            let frames = Int(source.mDataByteSize) / (MemoryLayout<Float>.size * sourceChannels)
            shared[AppTap.framesIn] = Float(frames)

            let start = shared[AppTap.currentGain]
            let target = shared[AppTap.targetGain]
            var end = start
            var inPeak: Float = 0
            var outPeak: Float = 0
            var channelBase = 0
            for buffer in outputs {
                let channels = max(Int(buffer.mNumberChannels), 1)
                guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { channelBase += channels; continue }
                let outFrames = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
                shared[AppTap.framesOut] = Float(outFrames)
                for c in 0..<channels {
                    let global = channelBase + c
                    let tapChannel: Int
                    if global == left { tapChannel = 0 } else if global == right { tapChannel = min(1, tapChannels - 1) } else { continue }
                    guard tapChannel < sourceChannels else { continue }
                    var g = start
                    for f in 0..<outFrames {
                        // One-pole glide towards the target, sample by sample.
                        g += (target - g) * coefficient
                        let x = sourceData[f * sourceChannels + tapChannel]
                        var y = x * g
                        // Boost above 100%: a soft knee keeps peaks from clipping hard.
                        let a = abs(y)
                        if a > 0.9 { y = (y < 0 ? -1 : 1) * (0.9 + 0.1 * tanhf((a - 0.9) / 0.1)) }
                        out[f * channels + c] = y
                        inPeak = max(inPeak, abs(x))
                        outPeak = max(outPeak, abs(y))
                    }
                    end = g
                }
                channelBase += channels
            }
            // Snap the last hundredth of a percent, so a steady gain is exact.
            shared[AppTap.currentGain] = abs(end - target) < 0.0001 ? target : end
            shared[AppTap.inputPeak] = max(shared[AppTap.inputPeak], inPeak)
            shared[AppTap.outputPeak] = max(shared[AppTap.outputPeak], outPeak)
        }
        guard status == noErr, procID != nil else { throw Failure(step: "AudioDeviceCreateIOProcIDWithBlock", status: status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw Failure(step: "AudioDeviceStart", status: status) }
    }

    /// Latency the tap adds on top of the app's own path, in frames (for tests).
    var addedLatencyFrames: UInt32 {
        let buffer: UInt32 = HAL.get(aggregateID, HAL.address(kAudioDevicePropertyBufferFrameSize), default: 0)
        let safetyIn: UInt32 = HAL.get(aggregateID, HAL.address(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput), default: 0)
        let safetyOut: UInt32 = HAL.get(aggregateID, HAL.address(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput), default: 0)
        let latencyIn: UInt32 = HAL.get(aggregateID, HAL.address(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput), default: 0)
        latencyParts = "buffer \(buffer) safetyIn \(safetyIn) safetyOut \(safetyOut) latencyIn \(latencyIn)"
        return buffer * 2 + safetyIn + safetyOut + latencyIn
    }
    private(set) var latencyParts = ""

    var aggregateSampleRate: Double {
        HAL.get(aggregateID, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0)
    }

    /// Tears down the tap and its aggregate device (also done by deinit; safe to call twice).
    func stop() {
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
