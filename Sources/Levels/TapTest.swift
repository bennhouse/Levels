import AppKit
import CoreAudio
import Foundation

/// `Levels --tap-test <executable name> [gain] [seconds]` (run from the app bundle, so macOS
/// asks for the permission on behalf of Levels): taps the processes with that executable name
/// at the given gain and writes peak levels and IO statistics to ~/Library/Logs/Levels-tap-test.log.
enum TapTest {
    static func run(arguments: [String]) -> Int32 {
        let name = arguments.first ?? "afplay"
        let gain = Float(arguments.dropFirst().first ?? "") ?? 0.25
        let seconds = Double(arguments.dropFirst(2).first ?? "") ?? 4
        var lines: [String] = []
        func log(_ s: String) { lines.append(s); print(s) }
        defer {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Levels-tap-test.log")
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }

        log("permission before: \(AudioPermission.state) at \(Date())")
        if AudioPermission.state != .granted {
            var answered = false
            AudioPermission.request { granted in log("permission answer: \(granted)"); answered = true }
            let until = Date().addingTimeInterval(60)
            while !answered && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        }

        let all = ProcessList.read()
        log("all: \(all.map { "\($0.pid):\($0.executableName ?? "?"):\($0.bundleID ?? "-"):\($0.isRunningOutput ? "PLAY" : "")" })")
        let objects = all.filter { $0.executableName == name }
        log("processes named \(name): \(objects.map { "\($0.pid) obj \($0.objectID) running \($0.isRunningOutput)" })")
        guard !objects.isEmpty else { log("FAIL no process"); return 1 }
        if let b = ProcessInfo.processInfo.environment["LEVELS_BUFFER"].flatMap(UInt32.init) { AppTap.bufferFrames = b }
        let output = ProcessInfo.processInfo.environment["LEVELS_OUTPUT"].flatMap { HAL.deviceID(forUID: $0) } ?? HAL.defaultDevice(input: false)
        guard let uid = HAL.uid(of: output) else { log("FAIL no output"); return 1 }
        let eq = EQStore.load(uid)   // the device's saved equalizer, applied by the tap
        let eqActive = eq.on && eq.gains.contains { $0 != 0 }
        log("equalizer on \(eq.on) gains \(eq.gains)")
        let outputRate: Double = HAL.get(output, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0)
        let devSafetyOut: UInt32 = HAL.get(output, HAL.address(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput), default: 0)
        let devSafetyIn: UInt32 = HAL.get(output, HAL.address(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput), default: 0)
        let devBuffer: UInt32 = HAL.get(output, HAL.address(kAudioDevicePropertyBufferFrameSize), default: 0)
        log("device safetyOut \(devSafetyOut) safetyIn \(devSafetyIn) buffer \(devBuffer)")
        log("output \(uid) rate \(outputRate) channels \(HAL.channelCount(of: output, input: false)) inStreams \(HAL.streamCount(of: output, input: true))")
        do {
            let started = Date()
            let tap = try AppTap(processes: objects.map(\.objectID), outputUID: uid, gain: gain)
            log(String(format: "tap up in %.1f ms", Date().timeIntervalSince(started) * 1000))
            let f = tap.tapFormat
            log("tap format rate \(f.mSampleRate) ch \(f.mChannelsPerFrame) flags \(f.mFormatFlags) bits \(f.mBitsPerChannel)")
            log("aggregate rate \(tap.aggregateSampleRate) direct \(tap.direct)")
            let steps = Int(seconds / 0.5)
            var ratios: [Float] = []
            for _ in 0..<steps {
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                let m = tap.readMeter()
                let d = tap.delayParts
                log(String(format: "delay frames: input age %.0f + ring %.0f + output ahead %.0f = %.0f (%.1f ms), underruns %.0f",
                           d.inputAge, d.ring, d.outputAhead, d.inputAge + d.ring + d.outputAhead,
                           Double(d.inputAge + d.ring + d.outputAhead) / max(tap.aggregateSampleRate, 1) * 1000, d.underruns))
                log(String(format: "in %.4f out %.4f cycles %.0f framesIn %.0f framesOut %.0f", m.input, m.output, m.cycles, m.framesIn, m.framesOut))
                if m.input > 0.001 { ratios.append(m.output / m.input) }
            }
            let ok = !ratios.isEmpty && ratios.allSatisfy { abs($0 - min(gain, 1)) < 0.05 || gain > 1 || eqActive }
            log(ok ? "PASS gain ratio ≈ \(gain)" : "FAIL ratios \(ratios)")
            return ok ? 0 : 1
        } catch {
            log("FAIL \(error)")
            return 1
        }
    }
}
