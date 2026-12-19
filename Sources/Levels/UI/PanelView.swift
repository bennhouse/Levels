import SwiftUI

/// The panel content: output, input, then the apps. Metrics follow ScreenControl (298 pt wide,
/// 14 pt margins, Control Center sliders and section titles).
struct PanelView: View {
    @ObservedObject var devices: DeviceController
    @ObservedObject var mixer: Mixer
    @ObservedObject var shortcuts: ShortcutSettings
    var onOpenSettings: () -> Void = {}
    var onOpenSoundSettings: () -> Void = {}
    /// Not observed here: only the equalizer's own views redraw when a knob turns.
    var eq: Equalizer = .shared

    static let width: CGFloat = 298
    /// Rows shown before the app list scrolls.
    static let maxVisibleRows = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            outputSection
            inputSection
            appsSection
            EQArea(eq: eq)

            Rectangle()
                .fill(Color.primary.opacity(0.13))
                .frame(height: 1)
                .padding(.horizontal, 14)
                .padding(.top, 2)

            HStack(spacing: 6) {
                IconButton(symbol: "gearshape", help: "Levels Settings… (⌘,)", size: 13, action: onOpenSettings)
                IconButton(symbol: "speaker.wave.2", help: "Sound Settings…", size: 13, action: onOpenSoundSettings)
                Spacer()
                EQChip(eq: eq)
            }
            .padding(.horizontal, 10)
            .padding(.top, 5)
            .padding(.bottom, 6)
        }
        .frame(width: Self.width)
        // Never squeezed by the window while it animates: the window only ever clips the bottom.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: Output and input

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeviceTitle(title: devices.defaultOutput?.name ?? "No Output Device", help: "Choose Output Device",
                        devices: devices.outputs, selectedUID: devices.defaultOutput?.uid) { device in
                if let device { devices.setDefault(device, input: false) }
            }
            let level = devices.outputMuted ? 0 : devices.outputVolume
            CCSlider(value: level, enabled: devices.outputVolumeSettable,
                     symbol: CCSlider.speakerSymbol(level), label: "Output Volume", onChange: devices.setOutputVolume, onDragging: devices.setDragging)
                .help(devices.outputVolumeSettable ? "" : "This device has no volume control: use the device's own")
        }
        .padding(.horizontal, 14)
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeviceTitle(title: devices.defaultInput?.name ?? "No Input Device", help: "Choose Input Device",
                        devices: devices.inputs, selectedUID: devices.defaultInput?.uid, accessoryWidth: 20) { device in
                if let device { devices.setDefault(device, input: true) }
            } accessory: {
                let key = shortcuts.micShortcutActive ? " (\(shortcuts.micShortcut.displayString))" : ""
                IconButton(symbol: devices.micMuted ? "mic.slash.fill" : "mic.fill",
                           help: (devices.micMuted ? "Unmute Microphone" : "Mute Microphone") + key,
                           isOn: devices.micMuted, onColor: Color(nsColor: .systemRed),
                           enabled: devices.micMuteAvailable, action: devices.toggleMicMute)
            }
            CCSlider(value: devices.micMuted ? 0 : devices.inputVolume,
                     enabled: devices.inputVolumeSettable && !devices.micMuted,
                     symbol: devices.micMuted ? "mic.slash.fill" : "mic.fill", label: "Input Level",
                     onChange: devices.setInputVolume, onDragging: devices.setDragging)
        }
        .padding(.horizontal, 14)
    }

    // MARK: Apps

    private var appsSection: some View {
        let rows = mixer.rows
        let hidden = mixer.hiddenCount
        return VStack(alignment: .leading, spacing: 0) {
            SectionTitle(text: "Apps") {
                DisclosureButton(expanded: mixer.showAll, hiddenCount: hidden,
                                 showHelp: "Show All Apps", hideHelp: "Show Only Changed Apps") {
                    withAnimation(.easeInOut(duration: PanelWindow.resizeDuration)) { mixer.showAll.toggle() }
                }
            }

            if mixer.permission == .denied {
                PermissionNotice()
                    .padding(.bottom, 12)
            }

            if rows.isEmpty {
                Text(emptyText(hidden: hidden))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .frame(height: 16)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            } else if rows.count > Self.maxVisibleRows {
                ScrollView(.vertical, showsIndicators: false) {
                    rowStack(rows)
                }
                .frame(height: CGFloat(Self.maxVisibleRows) * AppRow.height + AppRow.height / 2)
                .scrollIndicators(.never)
            } else {
                rowStack(rows)
            }
        }
        .padding(.horizontal, 14)
    }

    private func rowStack(_ rows: [AppEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { entry in
                AppRow(entry: entry, mixer: mixer, devices: devices)
                    .transition(.opacity)
            }
        }
    }

    private func emptyText(hidden: Int) -> String {
        if hidden == 0 { return "No apps are playing sound" }
        return hidden == 1 ? "1 app playing at full volume" : "\(hidden) apps playing at full volume"
    }
}

/// The equalizer section. Always laid out, at its own height; opening and closing animate the
/// height it takes in the panel (0 when closed) with the same curve and duration as the window,
/// so the footer slides with the panel's bottom edge and nothing above it is ever squeezed.
private struct EQArea: View {
    @ObservedObject var eq: Equalizer
    @State private var height: CGFloat = 0

    var body: some View {
        if EQKnob.snapshot {
            // Snapshots lay out once: the measured height would come too late.
            if eq.open { EQSection(eq: eq) }
        } else {
            animated
        }
    }

    private var animated: some View {
        EQSection(eq: eq)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .modifier(EQDrawnHeight(value: eq.open ? height : 0))
            .frame(height: eq.open ? height : 0, alignment: .top)
            .clipped()
            .opacity(eq.open ? 1 : 0)
            .allowsHitTesting(eq.open)
            .accessibilityHidden(!eq.open)
    }
}

/// Shows or hides the apps at their default settings; while hidden, how many there are.
private struct DisclosureButton: View {
    var expanded: Bool
    var hiddenCount: Int = 0
    var showHelp: String
    var hideHelp: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if !expanded && hiddenCount > 0 {
                    Text("\(hiddenCount)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .transition(.opacity)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(Color.primary.opacity(hovering ? 0.8 : 0.5))
                    .frame(width: 20, height: 18)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(expanded ? hideHelp : showHelp)
    }
}

private struct PermissionNotice: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text("Levels needs System Audio Recording access to change app volumes.")
                .font(.system(size: 11))
                .foregroundStyle(Color.primary.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            IconButton(symbol: "arrow.up.forward.app", help: "Open Privacy & Security Settings", action: AudioPermission.openSettings)
        }
    }
}

/// One app: icon, name, its level when changed, output and mute; the volume slider below.
struct AppRow: View {
    @ObservedObject var entry: AppEntry
    @ObservedObject var mixer: Mixer
    @ObservedObject var devices: DeviceController

    static let height: CGFloat = 16 + 6 + CCSlider.height + 12

    var body: some View {
        let s = entry.setting
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(nsImage: entry.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 16, height: 16)
                Text(entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                if entry.isModified {
                    Text(s.muted ? "Muted" : "\(Int((s.volume * 100).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.55))
                }
                Spacer(minLength: 4)
                routeMenu
                IconButton(symbol: s.muted ? "speaker.slash.fill" : "speaker.fill",
                           help: s.muted ? "Unmute \(entry.name)" : "Mute \(entry.name)",
                           isOn: s.muted) {
                    mixer.set(entry) { $0.muted.toggle() }
                }
            }
            .frame(height: 16)

            CCSlider(value: s.volume / mixer.maxVolume, enabled: !s.muted,
                     symbol: CCSlider.speakerSymbol(s.volume, muted: s.muted), label: "\(entry.name) Volume") { fraction in
                var v = fraction * mixer.maxVolume
                // A little stickiness at 100%, so the default is easy to find again.
                if abs(v - 1) < 0.025 * mixer.maxVolume { v = 1 }
                mixer.set(entry) { $0.volume = v }
            }
        }
        .padding(.bottom, 12)
        .frame(height: Self.height, alignment: .top)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Reset Volume and Output") { mixer.reset(entry) }
                .disabled(!entry.isModified)
            Divider()
            Button("Bypass Levels for \(entry.name)") { mixer.bypass(entry) }
        }
    }

    private var routeMenu: some View {
        let chosen = entry.setting.outputUID.flatMap { uid in devices.outputs.first { $0.uid == uid } }
        let system = devices.defaultOutput
        let help: String
        if entry.setting.outputUID != nil {
            help = "Output: \(chosen?.name ?? "disconnected, playing on \(system?.name ?? "the system output")")"
        } else {
            help = "Output: same as the system (\(system?.name ?? "none"))"
        }
        return DeviceMenu(symbol: chosen?.symbol ?? system?.symbol ?? "speaker.wave.2", help: help,
                          devices: devices.outputs, selectedUID: entry.setting.outputUID,
                          defaultTitle: "Same as System Output", isOn: entry.setting.outputUID != nil) { device in
            mixer.set(entry) { $0.outputUID = device?.uid }
        }
    }
}

/// Reports the equalizer's height as SwiftUI draws it, frame by frame, so the panel can follow
/// it while the equalizer closes (see `PanelWindow.place`).
private struct EQDrawnHeight: ViewModifier, Animatable {
    var value: CGFloat
    var animatableData: CGFloat {
        get { value }
        set {
            value = newValue
            PanelWindow.eqDrawnHeight = newValue
            DevLog.add(String(format: "drawn %.1f", newValue))
        }
    }
    func body(content: Content) -> some View { content }
}
