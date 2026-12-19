import QuartzCore

/// Timestamped lines for the equalizer animation log (development aid, `LEVELS_EQ_ANIMATION_LOG`).
enum DevLog {
    nonisolated(unsafe) static var enabled = false
    nonisolated(unsafe) static var lines: [String] = []
    nonisolated(unsafe) static var t0 = CACurrentMediaTime()

    static func add(_ text: @autoclosure () -> String) {
        guard enabled else { return }
        lines.append(String(format: "%.3f ", CACurrentMediaTime() - t0) + text())
    }

}
