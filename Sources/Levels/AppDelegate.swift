import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// Status item and panel, handled as in ScreenControl: the panel opens on mouse down under the
/// icon it was clicked on, follows its menu bar through display changes, and fades out on close.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: PanelWindow!
    private let devices = DeviceController()
    private lazy var mixer = Mixer(devices: devices)
    private let shortcuts = ShortcutSettings()
    private var outsideClickMonitor: Any?
    private var statusClickMonitor: Any?
    /// The display whose menu bar the panel was opened from.
    private var anchorDisplay: CGDirectDisplayID?
    /// That display's size and scale when last seen, to tell a resolution change on it from
    /// changes on other displays.
    private var anchorMode: (size: NSSize, scale: CGFloat)?
    /// Pending move of the panel to another screen (its own display went away).
    private var relocateWork: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Variable length: the item is as wide as its icon. A square item is as wide as the menu
        // bar is tall, and a resolution with a thinner menu bar cut the icon off at the sides.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A fixed name keeps the position the icon was ⌘-dragged to across launches.
        statusItem.autosaveName = "LevelsStatusItem"
        if let button = statusItem.button {
            button.image = StatusIcon.image()
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        // Clicks on the icon are taken before the button sees them. The button would track the
        // click and, on mouse up, take away the highlight that shows the panel is open: the
        // icon flickered. The action above stays for VoiceOver and other accessibility clicks.
        statusClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = event.window, window.className.contains("StatusBar") else { return event }
            // ⌘-drag rearranges menu bar items, and the button itself runs that drag: let it
            // through untouched, or the icon could not be moved.
            if event.modifierFlags.contains(.command) { return event }
            self.handleStatusClick(event)
            return nil
        }

        let view = PanelView(devices: devices, mixer: mixer, shortcuts: shortcuts,
                             onOpenSettings: { [weak self] in
                                 self?.closePanel()
                                 SettingsWindow.shared.show()
                             },
                             onOpenSoundSettings: { [weak self] in
                                 self?.closePanel()
                                 if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                                     NSWorkspace.shared.open(url)
                                 }
                             })
        panel = PanelWindow(content: view)
        panel.onClose = { [weak self] in self?.closePanel() }

        devices.start()
        mixer.start()
        for publisher in [devices.objectWillChange.eraseToAnyPublisher(), mixer.objectWillChange.eraseToAnyPublisher(),
                          Equalizer.shared.$open.map { _ in () }.eraseToAnyPublisher()] {
            publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    // receive(on:) already runs this after the change (objectWillChange comes
                    // before it): one hop, so the window starts with the content's animation.
                    guard let self, self.panel.isShown else { return }
                    self.followAnchor(animated: true)
                }
                .store(in: &cancellables)
        }

        // macOS moves open windows when a display comes or goes: put the panel back.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshStatusIcon()
            guard self.panel.isShown else { return }
            if self.relocateWork != nil {
                self.relocatePanel()
                return
            }
            let mode = self.anchorScreen().map { (size: $0.frame.size, scale: $0.backingScaleFactor) }
            let resized = mode.map { $0.size != self.anchorMode?.size || $0.scale != self.anchorMode?.scale } ?? false
            self.anchorMode = mode ?? self.anchorMode
            self.followAnchor(animated: false)
            guard resized else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.followAnchor(animated: false) }
                return
            }
            // The panel's own screen changed resolution, which blanks every window for a
            // moment. Hide the panel, put it back under its icon once the status item windows
            // are rebuilt, then fade it in instead of letting it pop back.
            self.panel.alphaValue = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.followAnchor(animated: false)
                guard self.panel.isShown else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.panel.animator().alphaValue = 1
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.refreshStatusIcon()
            self?.devices.refresh()
        }

        shortcuts.onMicShortcut = { [weak self] in self?.devices.toggleMicMute() }
        shortcuts.register()
        SettingsWindow.shared.shortcuts = shortcuts
        SettingsWindow.shared.mixer = mixer
        NSApp.mainMenu = makeMainMenu()

        let env = ProcessInfo.processInfo.environment
        if env["LEVELS_OPEN_PANEL"] == "1" {
            // Development aid: open the panel at launch (for screenshots). Login item untouched.
            if env["LEVELS_APPEARANCE"] == "dark" { NSApp.appearance = NSAppearance(named: .darkAqua) }
            let delay = Double(env["LEVELS_OPEN_DELAY"] ?? "") ?? 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.openPanel() }
            if let path = env["LEVELS_EQ_ANIMATION_LOG"] {
                // Development aid: opens then closes the equalizer, logging the panel's height
                // against the content's every 10 ms, and the window number for screenshots.
                DevLog.enabled = true
                DevLog.t0 = CACurrentMediaTime()
                let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
                    let f = self.panel.frame, h = self.panel.hostingFrame
                    DevLog.add(String(format: "tick window %.1f content %.1f open %@ top %.1f bottom %.1f hostY %.1f hostH %.1f",
                                        f.height, self.panel.fittingHeight,
                                        Equalizer.shared.open ? "1" : "0", f.maxY, f.minY, h.minY, h.height))
                }
                RunLoop.main.add(timer, forMode: .common)
                let realClose = env["LEVELS_EQ_REAL_CLOSE"] != nil
                if realClose { Equalizer.shared.set(.body, -3); Equalizer.shared.setOn(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1) {
                    DevLog.add("open")
                    withAnimation(.easeInOut(duration: PanelWindow.resizeDuration)) { Equalizer.shared.open = true }
                }
                if realClose {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay + (Double(env["LEVELS_EQ_OFF_AT"] ?? "") ?? 2.6)) {
                        DevLog.add("off"); Equalizer.shared.setOn(false)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 3) {
                    DevLog.add("close")
                    withAnimation(.easeInOut(duration: PanelWindow.resizeDuration)) { Equalizer.shared.open = false }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 5) {
                    timer.invalidate()
                    try? DevLog.lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
                }
            }
            return
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        mixer.stop()
    }

    /// A menu bar app shows no menu bar, but its main menu still handles the standard key
    /// equivalents (⌘, ⌘W ⌘Q, editing) while the Settings window is in front.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Levels")
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Levels", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = window
        main.addItem(windowItem)
        return main
    }

    // MARK: Status item

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        handleStatusClick(NSApp.currentEvent)
    }

    private func handleStatusClick(_ event: NSEvent?) {
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            closePanel()
            showContextMenu(trigger: event)
        } else if panel.isShown {
            closePanel()
        } else {
            openPanel(clicked: event?.window)
        }
    }

    private func openPanel(clicked: NSWindow? = nil) {
        guard let button = statusItem.button else { return }
        guard let statusWindow = (clicked?.className.contains("StatusBar") == true ? clicked : nil) ?? button.window else { return }
        devices.refresh()
        mixer.setPanelVisible(true)
        anchorDisplay = Self.displayID(of: statusWindow)
        anchorMode = statusWindow.screen.map { (size: $0.frame.size, scale: $0.backingScaleFactor) }
        panel.show(below: statusWindow)
        button.highlight(true)
        // The panel opens on mouse down; the button keeps tracking the click and takes its
        // highlight away on mouse up. Set it again once that tracking is over.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            guard let self, self.panel.isShown else { return }
            self.statusItem.button?.highlight(true)
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.closePanel()
        }
    }

    /// Keeps the panel under its status item, at the right height; moves it if that menu bar
    /// has gone (its display was disconnected).
    private func followAnchor(animated: Bool) {
        guard panel.isShown else { return }
        guard let window = statusWindows().first(where: { Self.displayID(of: $0) == anchorDisplay }) else {
            relocatePanel()
            return
        }
        guard relocateWork == nil else { return }
        panel.place(below: window, animated: animated)
    }

    private func statusWindows() -> [NSWindow] {
        NSApp.windows.filter { $0.className.contains("StatusBar") && $0.isVisible }
    }

    private func relocatePanel() {
        panel.alphaValue = 0
        relocateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishRelocation() }
        relocateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func finishRelocation() {
        relocateWork = nil
        guard panel.isShown else { return }
        let windows = statusWindows()
        guard let window = windows.first(where: { $0.screen == NSScreen.screens.first }) ?? windows.first else {
            closePanel()
            return
        }
        anchorDisplay = Self.displayID(of: window)
        anchorMode = window.screen.map { (size: $0.frame.size, scale: $0.backingScaleFactor) }
        panel.place(below: window, animated: false)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func anchorScreen() -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == anchorDisplay
        }
    }

    private static func displayID(of window: NSWindow) -> CGDirectDisplayID? {
        (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func closePanel() {
        guard panel.isShown else { return }
        relocateWork?.cancel()
        relocateWork = nil
        panel.fadeOut()
        statusItem.button?.highlight(false)
        mixer.setPanelVisible(false)
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    /// The menu bar is rebuilt after a resolution or display change (and on wake), sometimes
    /// before it has its new height: lay the icon out again once it has settled.
    private func refreshStatusIcon() {
        for delay in [0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let button = self.statusItem.button else { return }
                self.statusItem.length = NSStatusItem.variableLength
                button.image = StatusIcon.image()
                button.needsLayout = true
                button.needsDisplay = true
            }
        }
    }

    private func showContextMenu(trigger: NSEvent?) {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()

        let mic = NSMenuItem(title: devices.micMuted ? "Unmute Microphone" : "Mute Microphone",
                             action: #selector(toggleMic), keyEquivalent: "")
        mic.target = self
        mic.isEnabled = devices.micMuteAvailable
        if shortcuts.micShortcutActive {
            mic.keyEquivalent = shortcuts.micShortcut.menuKeyEquivalent
            mic.keyEquivalentModifierMask = shortcuts.micShortcut.flags
        }
        menu.addItem(mic)
        let reset = NSMenuItem(title: "Reset All App Volumes", action: #selector(resetAll), keyEquivalent: "")
        reset.target = self
        reset.isEnabled = !mixer.pinnedEntries.isEmpty
        menu.addItem(reset)

        // Excluded apps play straight to their device: never tapped, no added delay (the
        // equalizer, while it changes the sound, is the one exception).
        let excludedItem = NSMenuItem(title: "Excluded Apps", action: nil, keyEquivalent: "")
        let excludedMenu = NSMenu()
        let note = NSMenuItem(title: "Checked apps play straight to their device (EQ off: no delay)", action: nil, keyEquivalent: "")
        note.isEnabled = false
        excludedMenu.addItem(note)
        excludedMenu.addItem(.separator())
        let items = mixer.exclusionItems
        if items.isEmpty {
            let none = NSMenuItem(title: "No apps are playing sound", action: nil, keyEquivalent: "")
            none.isEnabled = false
            excludedMenu.addItem(none)
        }
        for item in items {
            let mi = NSMenuItem(title: item.name, action: #selector(toggleExcluded(_:)), keyEquivalent: "")
            mi.target = self
            mi.state = item.excluded ? .on : .off
            mi.representedObject = [item.key, item.name]
            if let icon = item.icon?.copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                mi.image = icon
            }
            excludedMenu.addItem(mi)
        }
        excludedItem.submenu = excludedMenu
        menu.addItem(excludedItem)

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Levels", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
        // The menu opened on mouse down and took the mouse up, while the status button is still
        // tracking that click: hand it the mouse up, so it stops tracking and the app goes back to
        // its normal event loop. Otherwise global shortcuts wait for the next click.
        if let trigger, let window = button.window,
           let up = NSEvent.mouseEvent(with: trigger.type == .rightMouseDown ? .rightMouseUp : .leftMouseUp,
                                       location: trigger.locationInWindow, modifierFlags: trigger.modifierFlags,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 0) {
            NSApp.postEvent(up, atStart: true)
        }
    }

    @objc private func toggleMic() { devices.toggleMicMute() }

    @objc private func toggleExcluded(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String], info.count == 2 else { return }
        mixer.setExcluded(info[0], name: info[1], sender.state != .on)
    }

    @objc private func resetAll() {
        for entry in mixer.pinnedEntries { mixer.reset(entry) }
    }

    @objc private func openSettings() {
        closePanel()
        SettingsWindow.shared.show()
    }

    // MARK: Launch at login

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                NSSound.beep()
            }
        }
    }
}
