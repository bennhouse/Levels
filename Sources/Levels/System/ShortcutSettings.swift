import Carbon
import Cocoa

/// The global shortcut that mutes and unmutes the microphone (⌃⌥⌘M by default).
final class ShortcutSettings: ObservableObject {
    @Published private(set) var micShortcut: Shortcut
    /// False when the shortcut could not be registered (another app owns it).
    @Published private(set) var micShortcutActive = true

    static let defaultMicShortcut = Shortcut(keyCode: UInt16(kVK_ANSI_M),
                                             modifiers: NSEvent.ModifierFlags([.control, .option, .command]).rawValue)
    private static let key = "micMuteShortcut"
    private var hotKey: HotKey?
    var onMicShortcut: () -> Void = {}

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Shortcut.self, from: data) {
            micShortcut = saved
        } else {
            micShortcut = Self.defaultMicShortcut
        }
    }

    func register() {
        hotKey = nil
        hotKey = HotKey(keyCode: UInt32(micShortcut.keyCode), modifiers: micShortcut.carbonModifiers) { [weak self] in self?.onMicShortcut() }
        micShortcutActive = hotKey != nil
    }

    /// Unregisters the shortcut while a new one is being recorded, so its keys reach the recorder.
    func pause() {
        hotKey = nil
    }

    func set(_ new: Shortcut) -> Bool {
        hotKey = nil
        guard let key = HotKey(keyCode: UInt32(new.keyCode), modifiers: new.carbonModifiers, action: { [weak self] in self?.onMicShortcut() }) else {
            register()
            return false
        }
        hotKey = key
        micShortcut = new
        micShortcutActive = true
        UserDefaults.standard.set(try? JSONEncoder().encode(new), forKey: Self.key)
        return true
    }
}
