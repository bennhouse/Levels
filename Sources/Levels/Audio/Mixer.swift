import AppKit
import Combine
import CoreAudio
import Foundation

/// What the user set for one app. Saved by app (bundle identifier), so it comes back next time
/// the app plays.
struct AppSetting: Codable, Equatable {
    var volume: Double = 1      // 0…1, or up to 2 with boost
    var muted = false
    var outputUID: String?      // nil: follow the system output

    var isDefault: Bool { abs(volume - 1) < 0.005 && !muted && outputUID == nil }
}

final class AppEntry: ObservableObject, Identifiable {
    let key: String
    @Published var name: String
    @Published var icon: NSImage
    @Published var setting: AppSetting
    @Published fileprivate(set) var isPlaying = false
    fileprivate(set) var processes: [AudioObjectID] = []
    fileprivate(set) var lastPlayed: Date?

    var id: String { key }
    var isModified: Bool { !setting.isDefault }

    init(key: String, name: String, icon: NSImage, setting: AppSetting) {
        self.key = key
        self.name = name
        self.icon = icon
        self.setting = setting
    }
}

/// The apps that play sound, their settings, and the taps that apply them.
///
/// An app gets its tap as soon as it starts playing, at 100%: when its volume is changed later,
/// only a number changes, and the sound never stutters. (Taking an app over while it plays
/// leaves a short gap, as the original is muted at once and the copy arrives a few milliseconds
/// later; this way it happens when playback starts.) Apps quiet for a while lose their tap,
/// unless their settings are changed.
final class Mixer: ObservableObject {
    @Published private(set) var entries: [AppEntry] = []
    @Published var showAll: Bool {
        didSet {
            UserDefaults.standard.set(showAll, forKey: "showAllApps")
            updateRows(prune: true)
        }
    }
    /// The rows of the panel. While it is open they keep their order, and a row never leaves
    /// on its own (the app stopped, or was reset): nothing moves under the pointer.
    @Published private(set) var rows: [AppEntry] = []
    /// Apps playing at the default settings that the collapsed list doesn't show.
    @Published private(set) var hiddenCount = 0
    @Published var boost: Bool {
        didSet {
            UserDefaults.standard.set(boost, forKey: "allowBoost")
            if !boost { for e in entries where e.setting.volume > 1 { set(e) { $0.volume = 1 } } }
        }
    }
    @Published private(set) var permission: AudioPermission.State = .unknown
    /// Apps the user took out of Levels (bundle identifier → name). Like the music apps in
    /// `proAudioPrefixes`, they are never tapped and never listed: their sound goes straight to
    /// the device they chose, with no added delay.
    @Published private(set) var bypassed: [String: String] {
        didSet { UserDefaults.standard.set(bypassed, forKey: "bypassedApps") }
    }

    /// Music and audio production apps: they pick their own interface and buffer size, and
    /// a tap would put Levels (and its delay) between them and the device. Bundle identifier
    /// prefixes, lowercased.
    static let proAudioPrefixes = [
        "com.apple.logic", "com.apple.mobilelogic", "com.apple.mainstage", "com.apple.garageband",
        "com.ableton.", "com.avid.", "com.steinberg.", "com.cockos.reaper", "com.bitwig.",
        "com.presonus.", "com.image-line.", "com.motu.", "com.propellerheads.", "com.reasonstudios.",
        "com.renoise.", "com.harrisonconsoles.", "org.ardour", "com.audiomodeling.",
        "com.native-instruments.", "com.rogueamoeba.", "com.izotope.", "com.adobe.audition",
        "com.apple.audio.audiomidisetup",
    ]

    static func isProAudio(_ key: String) -> Bool {
        let lower = key.lowercased()
        return proAudioPrefixes.contains { lower.hasPrefix($0) }
    }

    func isBypassed(_ key: String) -> Bool { Self.isProAudio(key) || bypassed[key] != nil }

    /// The highest volume an app can be set to.
    var maxVolume: Double { boost ? 2 : 1 }

    private let live: Bool
    private let devices: DeviceController
    private var settings: [String: AppSetting]
    private var taps: [String: AppTap] = [:]
    private var rowKeys: [String] = []
    private var listeners: [HAL.Listener] = []
    private var processListeners: [AudioObjectID: HAL.Listener] = [:]
    private var refreshWork: DispatchWorkItem?
    private var lingerTimer: Timer?
    private var panelVisible = false
    private static let linger: TimeInterval = 30

    init(devices: DeviceController, live: Bool = true) {
        self.devices = devices
        self.live = live
        showAll = UserDefaults.standard.object(forKey: "showAllApps") as? Bool ?? true
        boost = UserDefaults.standard.bool(forKey: "allowBoost")
        bypassed = UserDefaults.standard.dictionary(forKey: "bypassedApps") as? [String: String] ?? [:]
        settings = Self.loadSettings().filter { !Self.isProAudio($0.key) }
    }

    /// Sample data for snapshots.
    init(mock entries: [(AppEntry, Bool)], devices: DeviceController, showAll: Bool) {
        live = false
        self.devices = devices
        self.showAll = showAll
        boost = false
        bypassed = [:]
        settings = [:]
        permission = .granted
        for (entry, playing) in entries { entry.isPlaying = playing }
        self.entries = entries.map(\.0)
        updateRows(prune: true)
    }

    func start() {
        guard live else { return }
        permission = AudioPermission.state
        if let l = HAL.listen(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), { [weak self] in self?.scheduleRefresh() }) {
            listeners.append(l)
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.scheduleRefresh() }
        }
        devices.$defaultOutput.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.syncTaps() }
        }.store(in: &cancellables)
        devices.$outputs.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.syncTaps() }
        }.store(in: &cancellables)
        // Apps that stopped playing leave the list a little later.
        lingerTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.syncTaps()
            self.updateRows(prune: false)
        }
        refresh()
        if let path = ProcessInfo.processInfo.environment["LEVELS_METER_LOG"] {
            // Development aid: once a second, every app and the levels through its tap.
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                var lines = ["--- \(Date()) permission \(self.permission) output \(self.devices.defaultOutput?.name ?? "-")"]
                for e in self.entries {
                    var line = "\(e.key) [\(e.name)] playing \(e.isPlaying) procs \(e.processes) vol \(e.setting.volume) muted \(e.setting.muted) out \(e.setting.outputUID ?? "system")"
                    if let tap = self.taps[e.key] {
                        let m = tap.readMeter()
                        line += String(format: " TAP gain %.2f in %.4f out %.4f -> %@", tap.gain, m.input, m.output, tap.outputUID)
                    }
                    lines.append(line)
                }
                if let handle = FileHandle(forWritingAtPath: path) ?? {
                    FileManager.default.createFile(atPath: path, contents: nil)
                    return FileHandle(forWritingAtPath: path)
                }() {
                    handle.seekToEndOfFile()
                    handle.write((lines.joined(separator: "\n") + "\n").data(using: .utf8)!)
                    try? handle.close()
                }
            }
        }
    }

    private var cancellables: Set<AnyCancellable> = []

    func stop() {
        // On quit: torn down right away (macOS would remove these private taps anyway).
        pending.removeAll()
        taps.removeAll()
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        if visible {
            permission = live ? AudioPermission.state : permission
            refresh()
        }
        // Each time the panel opens (and after it closes) the list starts over: changed apps
        // first, then the others, by name.
        rowKeys = []
        updateRows(prune: true)
    }

    // MARK: Lists

    /// Apps set to something other than the default: always shown.
    var pinnedEntries: [AppEntry] {
        entries.filter(\.isModified)
    }

    /// Apps playing (or that just played) at the default settings: shown when the list is expanded.
    var otherEntries: [AppEntry] {
        entries.filter { !$0.isModified && recentlyPlayed($0) }
    }

    private func recentlyPlayed(_ e: AppEntry) -> Bool {
        e.isPlaying || (e.lastPlayed.map { Date().timeIntervalSince($0) < Self.linger } ?? false)
    }

    /// `prune`: drop rows that no longer belong (the list was collapsed, or the panel is
    /// closed). Otherwise rows stay where they are and new ones are added at the end.
    private func updateRows(prune: Bool) {
        let base = (showAll ? pinnedEntries + otherEntries : pinnedEntries).map(\.key)
        let present = Set(entries.map(\.key))
        var keys: [String]
        if prune || !panelVisible {
            let wanted = Set(base)
            keys = rowKeys.filter { wanted.contains($0) }
            if !panelVisible { keys = [] }
        } else {
            keys = rowKeys.filter { present.contains($0) }
        }
        keys += base.filter { !keys.contains($0) }
        rowKeys = keys
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        let newRows = keys.compactMap { byKey[$0] }
        if newRows.map(\.key) != rows.map(\.key) { rows = newRows }
        let hidden = showAll ? 0 : otherEntries.filter { !keys.contains($0.key) }.count
        if hidden != hiddenCount { hiddenCount = hidden }
    }

    // MARK: Changes

    func set(_ entry: AppEntry, _ change: (inout AppSetting) -> Void) {
        var s = entry.setting
        change(&s)
        s.volume = min(max(s.volume, 0), maxVolume)
        guard s != entry.setting else { return }
        entry.setting = s
        settings[entry.key] = s.isDefault ? nil : s
        saveSettings()
        objectWillChange.send()
        updateRows(prune: false)
        if live { applyTap(for: entry) }
    }

    func reset(_ entry: AppEntry) {
        set(entry) { $0 = AppSetting() }
    }

    /// Takes an app out of Levels: its tap goes at once and its sound plays straight to its device.
    func bypass(_ entry: AppEntry) {
        bypassed[entry.key] = entry.name
        settings[entry.key] = nil
        saveSettings()
        replaceTap(entry.key, with: nil)
        refresh()
    }

    func removeBypass(_ key: String) {
        bypassed[key] = nil
        refresh()
    }

    // MARK: Processes

    private func scheduleRefresh() {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func refresh() {
        guard live else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let processes = ProcessList.read()
        var groups: [String: (owner: AppOwner, objects: [AudioObjectID], playing: Bool)] = [:]
        for p in processes where p.pid != ownPID {
            guard let owner = AppOwner.of(p), owner.pid != ownPID, !isBypassed(owner.key) else { continue }
            var g = groups[owner.key] ?? (owner, [], false)
            g.objects.append(p.objectID)
            g.playing = g.playing || p.isRunningOutput
            groups[owner.key] = g
        }

        // Follow every process's "running output" flag.
        let ids = Set(processes.map(\.objectID))
        processListeners = processListeners.filter { ids.contains($0.key) }
        for p in processes where processListeners[p.objectID] == nil {
            processListeners[p.objectID] = HAL.listen(p.objectID, HAL.address(kAudioProcessPropertyIsRunningOutput)) { [weak self] in
                self?.scheduleRefresh()
            }
        }

        // Apps with saved settings that are open but haven't opened audio yet still get a row.
        for (key, _) in settings where groups[key] == nil && !isBypassed(key) {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: key).first, let url = app.bundleURL {
                groups[key] = (AppOwner(key: key, name: app.localizedName ?? key, path: url.path, pid: app.processIdentifier), [], false)
            }
        }

        var byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        var result: [AppEntry] = []
        let now = Date()
        for (key, g) in groups {
            let entry = byKey.removeValue(forKey: key) ?? AppEntry(
                key: key, name: g.owner.name,
                icon: g.owner.path.map { NSWorkspace.shared.icon(forFile: $0) } ?? NSWorkspace.shared.icon(for: .unixExecutable),
                setting: settings[key] ?? AppSetting())
            if entry.name != g.owner.name { entry.name = g.owner.name }
            if entry.isPlaying != g.playing { entry.isPlaying = g.playing }
            if g.playing { entry.lastPlayed = now }
            let changed = entry.processes != g.objects.sorted()
            entry.processes = g.objects.sorted()
            result.append(entry)
            if changed || g.playing { applyTap(for: entry) }
        }
        // Apps that quit: their taps go with them.
        for key in byKey.keys { replaceTap(key, with: nil) }
        result.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if result.map(\.key) != entries.map(\.key) {
            entries = result
        } else {
            objectWillChange.send()
        }
        updateRows(prune: false)
    }

    // MARK: Taps

    private func syncTaps() {
        for entry in entries { applyTap(for: entry) }
    }

    private func applyTap(for entry: AppEntry) {
        guard live else { return }
        let s = entry.setting
        guard !entry.processes.isEmpty else { replaceTap(entry.key, with: nil); return }
        if entry.isModified && permission != .granted {
            requestPermission()
            return
        }
        // Changed apps always; the others while they play and a little after (only once the
        // permission is there: they never ask for it).
        guard entry.isModified || (permission == .granted && recentlyPlayed(entry)) else {
            replaceTap(entry.key, with: nil)
            return
        }
        // A chosen output that is gone (headphones unplugged): the app follows the system output
        // until it comes back.
        let target = s.outputUID.flatMap { uid in devices.outputs.contains { $0.uid == uid } ? uid : nil }
            ?? devices.defaultOutput?.uid
        guard let target else { replaceTap(entry.key, with: nil); return }
        let gain = Float(s.muted ? 0 : s.volume)
        if let tap = taps[entry.key], tap.processes == entry.processes, tap.outputUID == target {
            pending[entry.key] = nil
            tap.gain = gain
            return
        }
        createTap(for: entry.key, processes: entry.processes, outputUID: target, gain: gain)
    }

    /// A tap being built: Core Audio takes a moment to create the tap and its aggregate device,
    /// so that happens on `tapQueue` and the tap is installed when ready, if still wanted.
    private struct PendingTap {
        let processes: [AudioObjectID]
        let outputUID: String
        var gain: Float
        let id = UUID()
    }

    private var pending: [String: PendingTap] = [:]
    private let tapQueue = DispatchQueue(label: "Levels.taps", qos: .userInitiated)

    private func createTap(for key: String, processes: [AudioObjectID], outputUID: String, gain: Float) {
        if var p = pending[key], p.processes == processes, p.outputUID == outputUID {
            p.gain = gain
            pending[key] = p
            return
        }
        let request = PendingTap(processes: processes, outputUID: outputUID, gain: gain)
        pending[key] = request
        tapQueue.async { [weak self] in
            // Built silent: its gain is set on the main queue together with the old tap's fade,
            // so the two never play at full level at once.
            let result = Result { try AppTap(processes: processes, outputUID: outputUID, gain: 0) }
            DispatchQueue.main.async {
                guard let self, let current = self.pending[key], current.id == request.id else {
                    // No longer wanted (the app quit, or another tap was asked for meanwhile).
                    if case .success(let tap) = result { self?.dispose(tap) ?? () }
                    return
                }
                self.pending[key] = nil
                switch result {
                case .success(let tap):
                    tap.gain = current.gain
                    self.replaceTap(key, with: tap)
                case .failure(let error):
                    NSLog("Levels: tap for \(key) failed: \(error)")
                    self.replaceTap(key, with: nil)
                }
            }
        }
    }

    /// Tears a tap down on `tapQueue` (Core Audio takes a moment to remove its aggregate device).
    private func dispose(_ tap: AppTap) {
        tapQueue.async { tap.stop() }
    }

    /// Taps on their way out: faded to silence for a moment before they go, so a tap replaced
    /// by a new one (a helper process appeared, another output) cross-fades into it.
    private var retiring: [AppTap] = []

    private func replaceTap(_ key: String, with tap: AppTap?) {
        if tap == nil { pending[key] = nil }
        guard let old = taps[key] else {
            if let tap { taps[key] = tap }
            return
        }
        taps[key] = tap
        guard tap != nil else { dispose(old); return }
        old.gain = 0
        retiring.append(old)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.retiring.removeAll { $0 === old }
            self.dispose(old)
        }
    }

    private var requesting = false

    private func requestPermission() {
        guard !requesting else { return }
        if AudioPermission.state == .granted {
            permission = .granted
            syncTaps()
            return
        }
        requesting = true
        AudioPermission.request { [weak self] granted in
            guard let self else { return }
            self.requesting = false
            self.permission = granted ? .granted : .denied
            if granted { self.syncTaps() }
        }
    }

    // MARK: Persistence

    private static func loadSettings() -> [String: AppSetting] {
        guard let data = UserDefaults.standard.data(forKey: "appSettings"),
              let value = try? JSONDecoder().decode([String: AppSetting].self, from: data) else { return [:] }
        return value
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "appSettings") }
    }
}
