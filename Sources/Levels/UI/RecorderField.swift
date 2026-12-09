import Cocoa
import SwiftUI

/// SwiftUI wrapper of the recorder field.
struct RecorderView: NSViewRepresentable {
    let shortcut: Shortcut
    let onStart: () -> Void
    let onEnd: () -> Void
    let onRecord: (Shortcut) -> Void

    func makeNSView(context: Context) -> RecorderField { RecorderField() }

    func updateNSView(_ field: RecorderField, context: Context) {
        field.onStart = onStart
        field.onEnd = onEnd
        field.onRecord = onRecord
        field.shortcut = shortcut
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RecorderField, context: Context) -> CGSize? {
        CGSize(width: 104, height: 22)
    }
}

/// A compact field that records a shortcut: click it (or Tab to it and press Space), then press the
/// keys. Recording ends with Esc, a click, leaving the window, or 10 seconds without keys.
final class RecorderField: NSView {
    var onRecord: ((Shortcut) -> Void)?
    var onStart: (() -> Void)?
    var onEnd: (() -> Void)?
    var shortcut = ShortcutSettings.defaultMicShortcut { didSet { if !recording { refresh() } } }

    private let label = NSTextField(labelWithString: "")
    private var recording = false
    private var monitor: Any?
    private var hint: String?
    private var liveModifiers = ""
    private var idleTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -8),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { stop() }

    override var intrinsicContentSize: NSSize { NSSize(width: 104, height: 22) }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill() }

    override func mouseDown(with event: NSEvent) {
        if recording {
            stop()
        } else {
            window?.makeFirstResponder(self)
            start()
        }
    }

    override func keyDown(with event: NSEvent) {
        if !recording && event.keyCode == 49 { start() } else if recording { handle(event) } else { super.keyDown(with: event) }
    }

    override func resignFirstResponder() -> Bool {
        stop()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned), name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned), name: NSWindow.willCloseNotification, object: window)
        } else {
            stop()
        }
    }

    @objc private func windowResigned() { stop() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func start() {
        guard !recording else { return }
        recording = true
        hint = nil
        onStart?()
        restartIdleTimer()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.recording else { return event }
            self.restartIdleTimer()
            // ⌘W, ⌘Q and ⌘, keep their usual job.
            if event.type == .keyDown, [13, 12, 43].contains(event.keyCode),
               event.modifierFlags.intersection(Shortcut.relevantModifiers) == .command {
                self.stop()
                return event
            }
            if event.type == .flagsChanged {
                self.showModifiers(event.modifierFlags)
                return event
            }
            self.handle(event)
            return nil
        }
        refresh()
    }

    private func handle(_ event: NSEvent) {
        let s = Shortcut(event: event)
        if event.keyCode == 53 && s.flags.isEmpty { // Esc
            stop()
        } else if s.isValid {
            stop()
            onRecord?(s)
        } else {
            hint = "Add ⌘ ⌥ or ⌃"
            refresh()
        }
    }

    private func restartIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in self?.stop() }
    }

    private func stop() {
        guard recording else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        idleTimer?.invalidate()
        idleTimer = nil
        onEnd?()
        refresh()
    }

    private func showModifiers(_ flags: NSEvent.ModifierFlags) {
        let f = flags.intersection(Shortcut.relevantModifiers)
        var s = ""
        if f.contains(.control) { s += "⌃" }
        if f.contains(.option) { s += "⌥" }
        if f.contains(.shift) { s += "⇧" }
        if f.contains(.command) { s += "⌘" }
        liveModifiers = s
        hint = nil
        refresh()
    }

    private func refresh() {
        let text: String
        if recording {
            text = hint ?? (liveModifiers.isEmpty ? "Type keys…" : liveModifiers)
        } else {
            liveModifiers = ""
            text = shortcut.displayString
        }
        label.stringValue = text
        label.font = .systemFont(ofSize: 12, weight: recording && liveModifiers.isEmpty ? .regular : .medium)
        label.textColor = recording && liveModifiers.isEmpty ? .secondaryLabelColor : .labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderColor = (recording ? NSColor.controlAccentColor.withAlphaComponent(0.8) : NSColor.separatorColor).cgColor
        }
        layer?.borderWidth = recording ? 1.5 : 1
    }
}
