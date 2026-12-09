import AppKit

/// The menu bar icon: the speaker of the system Sound menu. It never changes (not with the volume,
/// not with the microphone), so it keeps its width and the panel under it never moves.
enum StatusIcon {
    static func image() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let speaker = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Levels")?
            .withSymbolConfiguration(config) else { return nil }
        // Drawn into an image of the symbol's size with the symbol's alignment rect, like
        // ScreenControl's icon: the status button centres an image on its alignment rect.
        let image = NSImage(size: speaker.size, flipped: false) { rect in
            speaker.draw(in: rect)
            return true
        }
        image.alignmentRect = speaker.alignmentRect
        image.isTemplate = true
        image.accessibilityDescription = "Levels"
        return image
    }
}
