import AVFoundation
import CoreAudio
import Foundation

/// `Levels --driver-test [seconds]`: plays a quiet 440 Hz tone to the Levels device, as an app
/// would, and runs a DriverLoop from it to the output device (`LEVELS_OUTPUT` uid, or the system
/// output). Writes the delay, the ring buffer's lowest fill, the driver's clock against the nominal
/// rate and the levels in and out to ~/Library/Logs/Levels-driver-test.log.
enum DriverTest {
    static func run(arguments: [String]) -> Int32 {
        let seconds = Double(arguments.first ?? "") ?? 10
        var lines: [String] = []
        func log(_ s: String) { lines.append(s); print(s) }
        defer {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Levels-driver-test.log")
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        // macOS hands an input device's sound only to apps allowed to use the microphone.
        log("microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            var answered = false
            AVCaptureDevice.requestAccess(for: .audio) { granted in log("microphone answer: \(granted)"); answered = true }
            let until = Date().addingTimeInterval(60)
            while !answered && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        }
        guard LevelsDevice.isInstalled else { log("FAIL the driver is not installed"); return 1 }
        LevelsDevice.publish(true)
        defer { LevelsDevice.publish(false) }
        guard let driver = LevelsDevice.waitForDevice() else { log("FAIL the Levels device did not appear"); return 1 }
        if let b = ProcessInfo.processInfo.environment["LEVELS_BUFFER"].flatMap(UInt32.init) { DriverLoop.bufferFrames = b }
        let output = ProcessInfo.processInfo.environment["LEVELS_OUTPUT"].flatMap { HAL.deviceID(forUID: $0) } ?? HAL.defaultDevice(input: false)
        guard let uid = HAL.uid(of: output), uid != DriverLoop.deviceUID else { log("FAIL no output device"); return 1 }
        log("output \(uid) buffer \(DriverLoop.bufferFrames) at \(Date())")
        do {
            let loop = try DriverLoop(outputUID: uid)
            log("rate \(loop.rate)")
            // The "app": a tone to the Levels device.
            var phase = 0.0
            let step = 2 * Double.pi * 440 / loop.rate
            var appAhead = 0.0
            var toneProc: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&toneProc, driver, nil) { inNow, _, _, outOutput, inOutputTime in
                appAhead = inOutputTime.pointee.mSampleTime - inNow.pointee.mSampleTime
                for buffer in UnsafeMutableAudioBufferListPointer(outOutput) {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let channels = max(Int(buffer.mNumberChannels), 1)
                    let frames = Int(buffer.mDataByteSize) / (4 * channels)
                    for f in 0..<frames {
                        let v = Float(0.05 * sin(phase + Double(f) * step))
                        for c in 0..<channels { data[f * channels + c] = v }
                    }
                    phase = (phase + Double(frames) * step).truncatingRemainder(dividingBy: 2 * Double.pi)
                }
            }
            guard status == noErr, let toneProc else { log("FAIL tone IOProc \(status)"); return 1 }
            AudioDeviceStart(driver, toneProc)
            defer { AudioDeviceStop(driver, toneProc); AudioDeviceDestroyIOProcID(driver, toneProc) }

            var ratios: [Float] = []
            var lateUnderruns = 0.0
            let steps = Int(seconds / 0.5)
            for i in 0..<steps {
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                let m = loop.readMeter()
                let d = loop.delayParts
                let total = d.inputAge + d.ring + d.outputAhead
                let ppm = (loop.driverRate / loop.rate - 1) * 1e6
                log(String(format: "delay: input age %.0f + ring %.0f + output ahead %.0f = %.0f frames (%.2f ms); app ahead on Levels %.0f; underruns %.0f; clock %+.1f ppm; in %.4f out %.4f frames %.0f/%.0f",
                           d.inputAge, d.ring, d.outputAhead, total, total / loop.rate * 1000, appAhead, d.underruns, ppm,
                           m.input, m.output, m.framesIn, m.framesOut))
                var diagAddress = HAL.address(0x6C76_6467)   // 'lvdg'
                var diag: Unmanaged<CFPropertyList>?
                var size = UInt32(MemoryLayout<CFPropertyList>.size)
                if AudioObjectGetPropertyData(driver, &diagAddress, 0, nil, &size, &diag) == noErr, let d = diag?.takeRetainedValue() as? [String: Double] {
                    log("  driver: " + d.keys.sorted().map { "\($0) \(d[$0]!)" }.joined(separator: ", "))
                }
                if i == 3 { lateUnderruns = -d.underruns }
                if i == steps - 1 { lateUnderruns += d.underruns }
                if i >= 2, m.input > 0.01 { ratios.append(m.output / m.input) }
            }
            let ok = !ratios.isEmpty && ratios.allSatisfy { abs($0 - 1) < 0.02 } && lateUnderruns == 0
            log(ok ? "PASS level through, no underruns after 2 s" : "FAIL ratios \(ratios) underruns after 2 s \(lateUnderruns)")
            return ok ? 0 : 1
        } catch {
            log("FAIL \(error)")
            return 1
        }
    }
}

/// `Levels --driver-crash-test`: publishes the Levels device, makes it the system output and waits
/// to be killed. `Levels --driver-state` then tells whether the device went with it and which
/// device the system plays to.
enum DriverCrashTest {
    static func run() -> Int32 {
        guard LevelsDevice.isInstalled else { print("FAIL the driver is not installed"); return 1 }
        let previous = HAL.defaultDevice(input: false)
        LevelsDevice.publish(true)
        guard let device = LevelsDevice.waitForDevice() else { print("FAIL the Levels device did not appear"); return 1 }
        HAL.set(HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), device)
        print("READY pid \(getpid()) previous \(HAL.uid(of: previous) ?? "?") now \(HAL.uid(of: HAL.defaultDevice(input: false)) ?? "?")")
        fflush(stdout)
        // Not killed within a minute: put things back.
        RunLoop.main.run(until: Date().addingTimeInterval(60))
        HAL.set(HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), previous)
        LevelsDevice.publish(false)
        return 1
    }

    static func state() -> Int32 {
        print("device \(LevelsDevice.device.map { "present (\($0))" } ?? "gone") default \(HAL.uid(of: HAL.defaultDevice(input: false)) ?? "?")")
        return 0
    }
}
