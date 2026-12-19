import Combine
import Foundation
import Synchronization

// The system-wide equalizer: CD's, unchanged. Three bands (a bass shelf, a body bell, a presence
// shelf) and a level trim that keeps boosts from clipping.
//
// Biquad (IIR) filters: they add no delay of their own. Every app tap runs one EQProcessor in its
// IOProc, before the app's gain, so turning it on, off or moving a band never rebuilds a tap. The callback reads the targets
// from atomics and glides towards them (≈30 ms) in steps of 32 frames, recomputing the filters at each
// step: no clicks, no zipper noise. Turned off (or flat) it glides back to 0 dB, lets the filters settle,
// and then leaves the samples untouched: the output is bit for bit what it was without an equalizer.

enum EQBand: Int, CaseIterable, Sendable {
    case bass, body, presence

    var title: String {
        switch self {
        case .bass: "Bass"
        case .body: "Body"
        case .presence: "Presence"
        }
    }
    var frequency: Double {
        switch self {
        case .bass: 105
        case .body: 500
        case .presence: 5000
        }
    }
    var q: Double { 0.707 }
    static let range: ClosedRange<Double> = -6...6
}

/// One filter's coefficients, normalised (a0 = 1).
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    /// RBJ Audio EQ Cookbook filters.
    init(_ band: EQBand, gain dB: Double, rate: Double) {
        let A = pow(10, dB / 40)
        let w = 2 * Double.pi * min(band.frequency, rate * 0.45) / rate
        let c = cos(w), alpha = sin(w) / (2 * band.q)
        let sa = 2 * sqrt(A) * alpha
        var b = (0.0, 0.0, 0.0), a = (1.0, 0.0, 0.0)
        switch band {
        case .bass:
            b = (A * ((A + 1) - (A - 1) * c + sa), 2 * A * ((A - 1) - (A + 1) * c), A * ((A + 1) - (A - 1) * c - sa))
            a = ((A + 1) + (A - 1) * c + sa, -2 * ((A - 1) + (A + 1) * c), (A + 1) + (A - 1) * c - sa)
        case .body:
            b = (1 + alpha * A, -2 * c, 1 - alpha * A)
            a = (1 + alpha / A, -2 * c, 1 - alpha / A)
        case .presence:
            b = (A * ((A + 1) + (A - 1) * c + sa), -2 * A * ((A - 1) + (A + 1) * c), A * ((A + 1) + (A - 1) * c - sa))
            a = ((A + 1) - (A - 1) * c + sa, 2 * ((A - 1) - (A + 1) * c), (A + 1) - (A - 1) * c - sa)
        }
        b0 = b.0 / a.0; b1 = b.1 / a.0; b2 = b.2 / a.0; a1 = a.1 / a.0; a2 = a.2 / a.0
    }

    static let zero = { var z = Biquad(.body, gain: 0, rate: 48000); z.b0 = 0; z.b1 = 0; z.b2 = 0; z.a1 = 0; z.a2 = 0; return z }()
    static func - (l: Biquad, r: Biquad) -> Biquad {
        var o = l; o.b0 -= r.b0; o.b1 -= r.b1; o.b2 -= r.b2; o.a1 -= r.a1; o.a2 -= r.a2; return o
    }
    static func * (l: Biquad, k: Double) -> Biquad {
        var o = l; o.b0 *= k; o.b1 *= k; o.b2 *= k; o.a1 *= k; o.a2 *= k; return o
    }
    static func += (l: inout Biquad, r: Biquad) {
        l.b0 += r.b0; l.b1 += r.b1; l.b2 += r.b2; l.a1 += r.a1; l.a2 += r.a2
    }

    /// |H| at `f` Hz.
    func magnitude(at f: Double, rate: Double) -> Double {
        let w = 2 * Double.pi * f / rate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        return sqrt((nr * nr + ni * ni) / (dr * dr + di * di))
    }
}

/// One output device's equalizer targets, written by the main thread, read by the IO threads of
/// the taps playing on that device.
final class EQShared: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var devices: [String: EQShared] = [:]

    /// The targets for an output device, set from its saved settings the first time. Any thread
    /// (taps are built on a background queue).
    static func forDevice(_ uid: String) -> EQShared {
        lock.lock()
        defer { lock.unlock() }
        if let s = devices[uid] { return s }
        let s = EQShared()
        let saved = EQStore.load(uid)
        s.set(saved.gains, on: saved.on)
        devices[uid] = s
        return s
    }

    private let bass = Atomic<UInt64>(0)
    private let body = Atomic<UInt64>(0)
    private let presence = Atomic<UInt64>(0)
    private let trim = Atomic<UInt64>(0)

    /// What the callback should glide to: the bands' gains and the level trim, in dB (all 0 when off).
    func targets() -> (Double, Double, Double, Double) {
        (Double(bitPattern: bass.load(ordering: .relaxed)), Double(bitPattern: body.load(ordering: .relaxed)),
         Double(bitPattern: presence.load(ordering: .relaxed)), Double(bitPattern: trim.load(ordering: .relaxed)))
    }

    /// Sets the bands (dB). Off, every target is 0 dB: the callback glides to a flat response.
    func set(_ gains: [Double], on: Bool) {
        let g = on ? gains : [0, 0, 0]
        let t = on ? Self.trim(for: g) : 0
        bass.store(g[0].bitPattern, ordering: .relaxed)
        body.store(g[1].bitPattern, ordering: .relaxed)
        presence.store(g[2].bitPattern, ordering: .relaxed)
        trim.store(t.bitPattern, ordering: .relaxed)
    }

    /// The level trim (≤ 0 dB) that brings the response's highest point back to 0 dB.
    static func trim(for gains: [Double]) -> Double {
        let rate = 48000.0
        let filters = EQBand.allCases.map { Biquad($0, gain: gains[$0.rawValue], rate: rate) }
        var peak = 1.0
        for i in 0...240 {
            let f = 20 * pow(1000, Double(i) / 240)   // 20 Hz … 20 kHz
            peak = max(peak, filters.reduce(1) { $0 * $1.magnitude(at: f, rate: rate) })
        }
        let t = -20 * log10(peak)
        return abs(t) < 0.005 ? 0 : t
    }
}

/// The filters themselves, one per tap. IO thread only: no locks, no allocation.
final class EQProcessor: @unchecked Sendable {
    private let rate: Double
    private let shared: EQShared
    /// Current (gliding) gains and trim, dB.
    private var gain = (0.0, 0.0, 0.0)
    private var trim = 0.0
    private var trimLinear = 1.0
    private var f0 = Biquad(.bass, gain: 0, rate: 48000), f1 = Biquad(.body, gain: 0, rate: 48000), f2 = Biquad(.presence, gain: 0, rate: 48000)
    /// Filter states (transposed direct form II), left and right.
    private let s: UnsafeMutableBufferPointer<Double> = {
        let p = UnsafeMutableBufferPointer<Double>.allocate(capacity: 12)
        p.initialize(repeating: 0)
        return p
    }()
    /// Untouched output: flat, and the filters have settled.
    private var idle = true
    private var settle = 0
    private let glide: Double
    private static let step = 32

    init(rate: Double, shared: EQShared) {
        self.rate = rate
        self.shared = shared
        // One-pole glide with a ~30 ms time constant, applied once per step.
        glide = 1 - exp(-Double(Self.step) / (0.030 * rate))
        reset()
    }
    deinit { s.deallocate() }

    /// A new tap: no past, straight to the targets.
    func reset() {
        let t = shared.targets()
        gain = (t.0, t.1, t.2)
        trim = t.3
        trimLinear = pow(10, trim / 20)
        computeFilters()
        for i in 0..<12 { s[i] = 0 }
        idle = t == (0, 0, 0, 0)
        settle = 0
    }

    /// Filters `n` frames of `L` and `R` in place (`R` may be `L`).
    func process(_ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>, _ n: Int) {
        let t = shared.targets()
        let flatTarget = t == (0, 0, 0, 0)
        if idle {
            if flatTarget { return }
            idle = false
            for i in 0..<12 { s[i] = 0 }
        }
        var done = 0
        while done < n {
            let m = min(Self.step, n - done)
            // Glide one step towards the targets.
            let before = gain
            gain.0 = approach(gain.0, t.0); gain.1 = approach(gain.1, t.1); gain.2 = approach(gain.2, t.2)
            let newTrim = approach(trim, t.3)
            // While gliding, the coefficients move sample by sample from the old filters to the new ones:
            // a step every 32 frames would be heard as a faint buzz (zipper noise).
            var d0 = Biquad.zero, d1 = Biquad.zero, d2 = Biquad.zero
            let moving = before != gain
            if moving {
                let o0 = f0, o1 = f1, o2 = f2
                computeFilters()
                let inv = 1 / Double(m)
                d0 = (f0 - o0) * inv; d1 = (f1 - o1) * inv; d2 = (f2 - o2) * inv
                f0 = o0; f1 = o1; f2 = o2
            }
            // The trim ramps sample by sample across the step.
            let fromT = trimLinear
            let toT = newTrim == trim ? trimLinear : pow(10, newTrim / 20)
            trim = newTrim
            trimLinear = toT
            let dT = (toT - fromT) / Double(m)
            let stereo = R != L
            var k = fromT
            for i in done..<(done + m) {
                k += dT
                if moving { f0 += d0; f1 += d1; f2 += d2 }
                L[i] = Float(run(Double(L[i]), s, 0) * k)
                if stereo { R[i] = Float(run(Double(R[i]), s, 6) * k) }
            }
            if moving { computeFilters() }   // land exactly on the step's filters
            done += m
        }
        // Flat again: once the filters have rung out, stop touching the samples.
        if flatTarget && gain == (0, 0, 0) && trim == 0 {
            settle += n
            if settle > Int(rate * 0.25) { idle = true; settle = 0 }
        } else {
            settle = 0
        }
    }

    @inline(__always)
    private func run(_ x: Double, _ st: UnsafeMutableBufferPointer<Double>, _ o: Int) -> Double {
        var x = x
        x = tdf2(x, f0, st, o)
        x = tdf2(x, f1, st, o + 2)
        x = tdf2(x, f2, st, o + 4)
        return x
    }

    @inline(__always)
    private func tdf2(_ x: Double, _ f: Biquad, _ st: UnsafeMutableBufferPointer<Double>, _ o: Int) -> Double {
        let y = f.b0 * x + st[o]
        st[o] = f.b1 * x - f.a1 * y + st[o + 1]
        st[o + 1] = f.b2 * x - f.a2 * y
        return y
    }

    @inline(__always)
    private func approach(_ v: Double, _ target: Double) -> Double {
        let d = target - v
        return abs(d) < 0.01 ? target : v + d * glide
    }

    private func computeFilters() {
        f0 = Biquad(.bass, gain: gain.0, rate: rate)
        f1 = Biquad(.body, gain: gain.1, rate: rate)
        f2 = Biquad(.presence, gain: gain.2, rate: rate)
    }
}

/// The settings saved for each output device (by UID): on or off, and the three bands. A device
/// never seen starts off and flat.
enum EQStore {
    private static let key = "eq.devices"

    static func load(_ uid: String) -> (on: Bool, gains: [Double]) {
        guard let d = (UserDefaults.standard.dictionary(forKey: key)?[uid]) as? [String: Any] else { return (false, [0, 0, 0]) }
        let g = (d["gains"] as? [Double]) ?? []
        let gains = (0..<3).map { i in i < g.count ? min(EQBand.range.upperBound, max(EQBand.range.lowerBound, g[i])) : 0 }
        return ((d["on"] as? Bool) ?? false, gains)
    }

    static func save(_ uid: String, on: Bool, gains: [Double]) {
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all[uid] = ["on": on, "gains": gains]
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Devices whose equalizer changes the sound.
    static func activeDevices() -> Set<String> {
        let all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        return Set(all.keys.filter { uid in let s = load(uid); return s.on && s.gains.contains { $0 != 0 } })
    }
}

/// The equalizer as the interface sees it: the settings of the current system output, each device
/// keeping its own. Main thread.
final class Equalizer: ObservableObject {
    static let shared = Equalizer()

    /// The output device being shown and edited (the system output).
    @Published private(set) var deviceUID: String?
    @Published private(set) var gains: [Double] = [0, 0, 0]
    @Published private(set) var on = false
    /// The level trim currently applied (dB, ≤ 0), shown next to the switch.
    @Published private(set) var trim: Double = 0
    /// The current device's equalizer changes the sound.
    @Published private(set) var active = false
    /// Every device whose equalizer changes the sound: the excluded apps playing there are tapped.
    @Published private(set) var activeDevices: Set<String> = []
    /// The panel's equalizer section is open.
    @Published var open = false

    private let live: Bool

    private init() {
        live = true
        activeDevices = EQStore.activeDevices()
    }

    /// Sample settings for snapshots: touches neither the defaults nor the audio.
    init(mock gains: [Double], on: Bool, open: Bool) {
        live = false
        self.gains = gains
        self.on = on
        self.open = open
        trim = EQShared.trim(for: gains)
        active = on && gains.contains { $0 != 0 }
    }

    var isFlat: Bool { gains.allSatisfy { $0 == 0 } }

    /// The system output changed: show (and edit) that device's settings.
    func select(device uid: String?) {
        guard live, uid != deviceUID else { return }
        deviceUID = uid
        let saved = uid.map(EQStore.load) ?? (on: false, gains: [0, 0, 0])
        gains = saved.gains
        on = saved.on
        refresh()
    }

    func set(_ band: EQBand, _ dB: Double) {
        let v = min(EQBand.range.upperBound, max(EQBand.range.lowerBound, (dB * 10).rounded() / 10))
        guard v != gains[band.rawValue] else { return }
        gains[band.rawValue] = v
        apply()
    }

    func setOn(_ v: Bool) {
        guard v != on else { return }
        on = v
        apply()
    }

    private func apply() {
        guard live, let uid = deviceUID else { refresh(); return }
        EQStore.save(uid, on: on, gains: gains)
        EQShared.forDevice(uid).set(gains, on: on)
        refresh()
    }

    private func refresh() {
        let t = EQShared.trim(for: gains)
        if t != trim { trim = t }
        let a = on && !isFlat
        if a != active { active = a }
        if live {
            let all = EQStore.activeDevices()
            if all != activeDevices { activeDevices = all }
        }
    }
}
