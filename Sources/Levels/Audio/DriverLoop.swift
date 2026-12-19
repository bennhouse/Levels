import CoreAudio
import Foundation

/// Plays what apps send to the "Levels" device (Levels' own audio driver) on a real output device:
///
/// - an IOProc on the Levels device reads its input (what was played to it, looped back by the
///   driver a buffer later), runs the output device's equalizer on it and puts it in a ring buffer;
/// - an IOProc on the output device plays the ring buffer;
/// - twice a second, the driver's clock is set to the output device's rate, as measured from its
///   time stamps, with a small correction that keeps the ring buffer at a steady few frames. The two
///   devices then run at one pace and the buffer neither fills up nor runs dry.
final class DriverLoop {
    static let deviceUID = "local.levels.driver.device"
    static let rateSelector: AudioObjectPropertySelector = 0x6C76_7274   // 'lvrt'
    static var bufferFrames: UInt32 = 32
    /// Frames the ring buffer keeps beyond the device's buffer, when the clocks are locked.
    static let slack: Float = 16

    let outputUID: String
    let driverID: AudioObjectID
    let outputID: AudioObjectID
    private(set) var rate: Double = 48000
    private var inputProc: AudioDeviceIOProcID?
    private var outputProc: AudioDeviceIOProcID?
    private let ring = TapRing()
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8192 * 2)
    private let shared: UnsafeMutablePointer<Float64>
    private var clockTimer: Timer?
    private var eq: EQProcessor?
    private var rateStart: (sample: Float64, host: Float64)?
    private let ticksPerSecond: Double
    private(set) var driverRate: Double = 0

    private static let inputPeak = 0, outputPeak = 1, inputAge = 2, outputAhead = 3, fill = 4, minFill = 5,
                       underruns = 6, outSample = 7, outHost = 8, framesOut = 9, framesIn = 10, slots = 11

    /// The Levels device, while published (see LevelsDevice).
    static var driverDevice: AudioObjectID? { LevelsDevice.device }

    init(outputUID: String) throws {
        guard let driver = Self.driverDevice else { throw AppTap.Failure(step: "find the Levels device", status: -1) }
        guard let output = HAL.deviceID(forUID: outputUID), outputUID != Self.deviceUID else {
            throw AppTap.Failure(step: "find output device", status: -1)
        }
        self.outputUID = outputUID
        driverID = driver
        outputID = output
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksPerSecond = 1e9 * Double(tb.denom) / Double(tb.numer)
        shared = .allocate(capacity: Self.slots)
        shared.initialize(repeating: 0, count: Self.slots)
        shared[Self.minFill] = .greatestFiniteMagnitude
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

    private func start() throws {
        // The Levels device runs at the output device's rate (the driver offers the usual four).
        rate = HAL.get(outputID, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 48000.0)
        let driverNominal: Double = HAL.get(driverID, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0)
        if driverNominal != rate {
            _ = HAL.set(driverID, HAL.address(kAudioDevicePropertyNominalSampleRate), rate)
            // The driver changes rate through a configuration change: wait for it.
            let until = Date().addingTimeInterval(1)
            while Date() < until, HAL.get(driverID, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0.0) != rate {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        setDriverRate(rate)
        _ = HAL.set(driverID, HAL.address(kAudioDevicePropertyBufferFrameSize), Self.bufferFrames)
        _ = HAL.set(outputID, HAL.address(kAudioDevicePropertyBufferFrameSize), Self.bufferFrames)

        let stereo = HAL.array(outputID, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
                               of: UInt32.self)
        let left = Int(stereo.first ?? 1) - 1
        let right = Int(stereo.count > 1 ? stereo[1] : 2) - 1
        let shared = self.shared
        let ring = self.ring
        scratch.initialize(repeating: 0, count: 8192 * 2)
        let l = scratch, r = scratch + 8192
        let eq = EQProcessor(rate: rate, shared: EQShared.forDevice(outputUID))
        self.eq = eq

        var status = AudioDeviceCreateIOProcIDWithBlock(&inputProc, driverID, nil) { inNow, inInput, inInputTime, _, _ in
            shared[DriverLoop.inputAge] = inNow.pointee.mSampleTime - inInputTime.pointee.mSampleTime
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            guard let first = inputs.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = max(Int(first.mNumberChannels), 1)
            let frames = min(Int(first.mDataByteSize) / (4 * channels), 8192)
            shared[DriverLoop.framesIn] = Float64(frames)
            var peak: Float = 0
            for f in 0..<frames {
                l[f] = data[f * channels]
                r[f] = data[f * channels + min(1, channels - 1)]
                peak = max(peak, abs(l[f]), abs(r[f]))
            }
            shared[DriverLoop.inputPeak] = max(shared[DriverLoop.inputPeak], Float64(peak))
            eq.process(l, r, frames)
            ring.write(l, r, frames)
        }
        guard status == noErr, inputProc != nil else { throw AppTap.Failure(step: "IOProc on the Levels device", status: status) }

        status = AudioDeviceCreateIOProcIDWithBlock(&outputProc, outputID, nil) { inNow, _, _, outOutput, inOutputTime in
            shared[DriverLoop.outputAhead] = inOutputTime.pointee.mSampleTime - inNow.pointee.mSampleTime
            shared[DriverLoop.outSample] = inOutputTime.pointee.mSampleTime
            shared[DriverLoop.outHost] = Float64(inOutputTime.pointee.mHostTime)
            let out = AppTap.stereoOutputs(outOutput, left, right)
            shared[DriverLoop.framesOut] = Float64(out.frames)
            let read = ring.read(into: out.l, out.strideL, out.r, out.strideR, out.frames)
            shared[DriverLoop.fill] = Float64(read.fill)
            shared[DriverLoop.minFill] = min(shared[DriverLoop.minFill], Float64(read.fill - out.frames))
            if read.underrun { shared[DriverLoop.underruns] += 1 }
            var peak: Float = 0
            for f in 0..<out.frames {
                if let l = out.l { peak = max(peak, abs(l[f * out.strideL])) }
                if let r = out.r { peak = max(peak, abs(r[f * out.strideR])) }
            }
            shared[DriverLoop.outputPeak] = max(shared[DriverLoop.outputPeak], Float64(peak))
        }
        guard status == noErr, outputProc != nil else { throw AppTap.Failure(step: "IOProc on the output device", status: status) }

        status = AudioDeviceStart(outputID, outputProc)
        guard status == noErr else { throw AppTap.Failure(step: "start the output device", status: status) }
        status = AudioDeviceStart(driverID, inputProc)
        guard status == noErr else { throw AppTap.Failure(step: "start the Levels device", status: status) }

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.steerClock() }
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// Sets the driver's clock: the output device's measured rate, nudged so the ring buffer keeps
    /// `slack` frames at its lowest.
    private func steerClock() {
        let sample = shared[Self.outSample], host = shared[Self.outHost]
        let low = shared[Self.minFill]
        shared[Self.minFill] = .greatestFiniteMagnitude
        guard host > 0 else { return }
        guard let start = rateStart, sample > start.sample, host > start.host else {
            rateStart = (sample, host)
            return
        }
        let measured = (sample - start.sample) / ((host - start.host) / ticksPerSecond)
        // A jump (the device restarted, a hiccup): measure again.
        guard abs(measured / rate - 1) < 0.002 else {
            rateStart = (sample, host)
            return
        }
        var target = measured
        if low < .greatestFiniteMagnitude {
            // Too much waiting: the Levels device runs ahead, slow it down (and the other way).
            // Corrects the error over about 4 s, at most 300 ppm.
            let error = low - Double(Self.slack)
            target *= 1 - max(-3e-4, min(3e-4, error / (4 * rate)))
        }
        setDriverRate(target)
    }

    private func setDriverRate(_ value: Double) {
        var number = NSNumber(value: value) as CFNumber
        var address = HAL.address(Self.rateSelector)
        let status = withUnsafeMutablePointer(to: &number) {
            AudioObjectSetPropertyData(driverID, &address, 0, nil, UInt32(MemoryLayout<CFNumber>.size), $0)
        }
        if status == noErr { driverRate = value }
    }

    /// Delay parts in frames, for tests: how old the input is when read, the frames waiting in the
    /// ring buffer, how far ahead the output device plays.
    var delayParts: (inputAge: Double, ring: Double, outputAhead: Double, underruns: Double) {
        (shared[Self.inputAge], shared[Self.fill], shared[Self.outputAhead], shared[Self.underruns])
    }

    func readMeter() -> (input: Float, output: Float, framesIn: Double, framesOut: Double) {
        let result = (Float(shared[Self.inputPeak]), Float(shared[Self.outputPeak]), shared[Self.framesIn], shared[Self.framesOut])
        shared[Self.inputPeak] = 0
        shared[Self.outputPeak] = 0
        return result
    }

    func stop() {
        clockTimer?.invalidate()
        clockTimer = nil
        if let inputProc {
            AudioDeviceStop(driverID, inputProc)
            AudioDeviceDestroyIOProcID(driverID, inputProc)
        }
        inputProc = nil
        if let outputProc {
            AudioDeviceStop(outputID, outputProc)
            AudioDeviceDestroyIOProcID(outputID, outputProc)
        }
        outputProc = nil
    }
}
