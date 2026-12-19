import Carbon
import Cocoa
import SwiftUI

/// Levels' settings: the microphone shortcut and volume boost. Opened from the panel, the
/// menu bar icon's menu, or ⌘, while it is in front.
final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    var shortcuts: ShortcutSettings?
    var mixer: Mixer?

    func show() {
        guard let shortcuts, let mixer else { return }
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(shortcuts: shortcuts, mixer: mixer))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.title = "Levels Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        // A menu bar app is never frontmost on its own: ask to be activated and put the window in front.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.activate()
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @ObservedObject var shortcuts: ShortcutSettings
    @ObservedObject var mixer: Mixer
    @State private var message: String?
    @State private var clearWork: DispatchWorkItem?
    private let detailWidth: CGFloat = 250
    private static let recordingHint = "Type the new keys. Esc cancels."

    /// The other suite apps' shortcuts: TextHunter's Scratchpad, ScreenControl's Keep Awake and
    /// Turn Off Reduce Brightness.
    static let reserved: [(Shortcut, String)] = [
        (Shortcut(keyCode: UInt16(kVK_ANSI_T), modifiers: NSEvent.ModifierFlags([.shift, .command]).rawValue), "TextHunter's Scratchpad"),
        (Shortcut(keyCode: UInt16(kVK_ANSI_L), modifiers: NSEvent.ModifierFlags([.shift, .command]).rawValue), "ScreenControl's Keep Awake"),
        (Shortcut(keyCode: UInt16(kVK_ANSI_B), modifiers: NSEvent.ModifierFlags([.control, .option, .command]).rawValue), "ScreenControl's Reduce Brightness"),
    ]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 20) {
            GridRow {
                Text("Mute Microphone:").gridColumnAlignment(.trailing)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        RecorderView(shortcut: shortcuts.micShortcut,
                                     onStart: { shortcuts.pause(); show(Self.recordingHint, autoClear: false) },
                                     onEnd: { shortcuts.register(); if message == Self.recordingHint { show(nil) } },
                                     onRecord: record)
                        Button("Default") { record(ShortcutSettings.defaultMicShortcut) }
                            .controlSize(.small)
                            .disabled(shortcuts.micShortcut == ShortcutSettings.defaultMicShortcut && shortcuts.micShortcutActive)
                    }
                    Text(message ?? (shortcuts.micShortcutActive
                                     ? "Mutes or unmutes the microphone from anywhere. Click the field, then press the new keys."
                                     : "\(shortcuts.micShortcut.displayString) is used by another app. Choose a different shortcut."))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: detailWidth, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                Text("App Volume:").gridColumnAlignment(.trailing)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Allow boost up to 200%", isOn: $mixer.boost)
                    Text("Lets an app's slider go past its normal level, for quiet videos and calls. Loud peaks are softened instead of clipped.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: detailWidth, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                Text("Bypass:").gridColumnAlignment(.trailing)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(mixer.bypassed.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }, id: \.key) { key, name in
                        HStack(spacing: 6) {
                            Text(name)
                            Spacer()
                            Button("Remove") { mixer.removeBypass(key) }
                                .controlSize(.small)
                        }
                        .frame(width: detailWidth)
                    }
                    Text("Logic Pro, MainStage, GarageBand and other music apps are excluded by default. Excluded apps play straight to their device: Levels doesn't list them and adds no delay, except while the equalizer changes the sound on their device. To exclude an app, right-click its row in the panel, or use Excluded Apps in the menu bar icon's right-click menu.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: detailWidth, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 24)
        .padding(.bottom, 28)
        .fixedSize()
    }

    private func record(_ new: Shortcut) {
        if let taken = Self.reserved.first(where: { $0.0 == new }) {
            show("\(new.displayString) is \(taken.1). Choose a different shortcut.")
        } else if new == shortcuts.micShortcut && shortcuts.micShortcutActive {
            show("Mute Microphone already uses \(new.displayString).")
        } else if shortcuts.set(new) {
            show("Shortcut set to \(new.displayString).")
        } else {
            show("\(new.displayString) is used by another app. Choose a different shortcut.")
        }
    }

    private func show(_ text: String?, autoClear: Bool = true) {
        clearWork?.cancel()
        message = text
        guard autoClear, let text else { return }
        let work = DispatchWorkItem { if message == text { message = nil } }
        clearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }
}
