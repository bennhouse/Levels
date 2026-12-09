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
        let output = HAL.defaultDevice(input: false)
        guard let uid = HAL.uid(of: output) else { log("FAIL no output"); return 1 }
        let outputRate: Double = HAL.get(output, HAL.address(kAudioDevicePropertyNominalSampleRate), default: 0)
        log("output \(uid) rate \(outputRate) channels \(HAL.channelCount(of: output, input: false)) inStreams \(HAL.streamCount(of: output, input: true))")
        do {
            let started = Date()
            let tap = try AppTap(processes: objects.map(\.objectID), outputUID: uid, gain: gain)
            log(String(format: "tap up in %.1f ms", Date().timeIntervalSince(started) * 1000))
            let f = tap.tapFormat
            log("tap format rate \(f.mSampleRate) ch \(f.mChannelsPerFrame) flags \(f.mFormatFlags) bits \(f.mBitsPerChannel)")
            log("aggregate rate \(tap.aggregateSampleRate) added latency frames \(tap.addedLatencyFrames) [\(tap.latencyParts)]")
            let steps = Int(seconds / 0.5)
            var ratios: [Float] = []
            for _ in 0..<steps {
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                let m = tap.readMeter()
                log(String(format: "in %.4f out %.4f cycles %.0f framesIn %.0f framesOut %.0f", m.input, m.output, m.cycles, m.framesIn, m.framesOut))
                if m.input > 0.001 { ratios.append(m.output / m.input) }
            }
            let ok = !ratios.isEmpty && ratios.allSatisfy { abs($0 - min(gain, 1)) < 0.05 || gain > 1 }
            log(ok ? "PASS gain ratio ≈ \(gain)" : "FAIL ratios \(ratios)")
            return ok ? 0 : 1
        } catch {
            log("FAIL \(error)")
            return 1
        }
    }
}
