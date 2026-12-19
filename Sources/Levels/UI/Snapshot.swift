import AppKit
import SwiftUI

/// `Levels --snapshot out.png [--dark] [--collapsed] [--many]`: renders the panel with sample
/// data and exits (no blur: a flat grey stands in for the material).
enum Snapshot {
    @MainActor
    static func render(to path: String, dark: Bool) {
        let args = CommandLine.arguments
        let speakers = AudioDevice(id: 1, uid: "spk", name: "MacBook Pro Speakers", symbol: "laptopcomputer")
        let airpods = AudioDevice(id: 2, uid: "air", name: "AirPods Pro", symbol: "airpodspro")
        let mic = AudioDevice(id: 3, uid: "mic", name: "MacBook Pro Microphone", symbol: "mic")
        let devices = DeviceController(mockOutput: args.contains("--airpods") ? airpods : speakers, outputs: [speakers, airpods], input: mic, inputs: [mic],
                                       volume: args.firstIndex(of: "--volume").flatMap { Double(args[$0 + 1]) } ?? (args.contains("--volume0") ? 0 : 0.62), micVolume: 0.7, micMuted: args.contains("--micmuted"))
        func app(_ name: String, _ path: String, volume: Double = 1, muted: Bool = false, output: String? = nil) -> AppEntry {
            AppEntry(key: name, name: name, icon: NSWorkspace.shared.icon(forFile: path),
                     setting: AppSetting(volume: volume, muted: muted, outputUID: output))
        }
        var entries: [(AppEntry, Bool)] = [
            (app("Music", "/System/Applications/Music.app", volume: 0.4), true),
            (app("Safari", "/Applications/Safari.app", muted: true), true),
            (app("FaceTime", "/System/Applications/FaceTime.app", output: "air"), false),
            (app("Podcasts", "/System/Applications/Podcasts.app"), true),
            (app("TV", "/System/Applications/TV.app"), true),
        ]
        if args.contains("--many") {
            entries += [(app("Books", "/System/Applications/Books.app"), true),
                        (app("Maps", "/System/Applications/Maps.app"), true),
                        (app("Photos", "/System/Applications/Photos.app"), true)]
        }
        if args.contains("--none") { entries = [] }
        let mixer = Mixer(mock: entries, devices: devices, showAll: !args.contains("--collapsed"))
        EQKnob.snapshot = true
        let eq = Equalizer(mock: args.contains("--eq") ? [2.5, 0, -1.5] : [0, 0, 0], on: true, open: args.contains("--eq"))
        let view = PanelView(devices: devices, mixer: mixer, shortcuts: ShortcutSettings(), eq: eq)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color(white: 0.17) : Color(white: 0.80))

        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            print("render failed")
            return
        }
        try? png.write(to: URL(fileURLWithPath: path))
        print("wrote \(path) \(image.size)")
    }
}
