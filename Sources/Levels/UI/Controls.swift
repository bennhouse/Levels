import AppKit
import SwiftUI

extension Color {
    static var systemAccent: Color { Color(nsColor: .controlAccentColor) }
}

// MARK: - Slider

/// Control Center slider (the same as ScreenControl's): a 22 pt capsule, white fill up to a
/// white knob, an SF Symbol glyph at the start.
struct CCSlider: View {
    var value: Double
    var enabled: Bool
    var symbol: String
    var label = "Volume"
    var onChange: (Double) -> Void
    var onDragging: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @State private var dragging = false
    /// Where on the knob it was grabbed: dragging keeps that point under the pointer, so
    /// grabbing the knob off-centre doesn't make the value jump.
    @State private var grabOffset: CGFloat = 0

    static let height: CGFloat = 22
    private var height: CGFloat { Self.height }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let knobCenter = height / 2 + CGFloat(min(max(value, 0), 1)) * (width - height)
            ZStack(alignment: .leading) {
                Capsule().fill(trackColor)
                // Fill and knob fade out when the slider is greyed out, rather than vanish.
                Capsule().fill(Color.white).frame(width: knobCenter + height / 2)
                    .opacity(enabled ? 1 : 0)
                // The system draws its thin grey outline over the white fill too.
                Capsule().strokeBorder(rimColor, lineWidth: 1)
                do {
                    // 1 pt smaller all round than the track, so it sits inside the thin outline.
                    // Its dark edge fades out on the left as the knob reaches the glyph, so it
                    // never cuts across it, and comes back as the knob moves away.
                    let size = height - 2
                    let clear = min(max((knobCenter - 28) / 7, 0), 1)
                    ZStack {
                        Circle()
                            .fill(Color.white)
                            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.25), radius: 0.8, x: 0, y: 0.3)
                            .frame(width: size, height: size)
                            .padding(3)
                            .mask(LinearGradient(stops: [.init(color: .black.opacity(clear), location: 0),
                                                         .init(color: .black.opacity(clear), location: 0.45),
                                                         .init(color: .black, location: 0.7)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .padding(-3)
                        Circle()
                            .fill(Color.white)
                            .frame(width: size, height: size)
                    }
                    .offset(x: knobCenter - height / 2 + 1)
                    .opacity(enabled ? 1 : 0)
                }
                glyph
                    .allowsHitTesting(false)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard enabled else { return }
                        if !dragging {
                            dragging = true
                            let offset = knobCenter - drag.startLocation.x
                            grabOffset = abs(offset) <= height / 2 ? offset : 0
                            onDragging(true)
                        }
                        let fraction = (drag.location.x + grabOffset - height / 2) / max(width - height, 1)
                        onChange(Double(min(max(fraction, 0), 1)))
                    }
                    .onEnded { _ in
                        guard dragging else { return }
                        dragging = false
                        onDragging(false)
                    }
            )
        }
        .frame(height: height)
        // VoiceOver (and Accessibility clients) see a standard slider.
        .accessibilityRepresentation {
            Slider(value: Binding(get: { min(max(value, 0), 1) }, set: { onChange($0) }), in: 0...1) {
                Text(label)
            }
            .accessibilityLabel(label)
            .disabled(!enabled)
        }
    }

    /// Speaker glyphs share one left edge, set so that the slashed speaker, shown at 0, sits in
    /// the middle of the knob. Other glyphs (the microphone) are centred on the knob.
    @ViewBuilder private var glyph: some View {
        // Speaker levels are one symbol, speaker.wave.3.fill, with its waves lit by the level
        // (variable value), as in Control Center: the glyph never changes size, so it never moves.
        let image = (symbol.hasPrefix("speaker.wave")
                     ? Image(systemName: "speaker.wave.3.fill", variableValue: min(max(value, 0.001), 1))
                     : Image(systemName: symbol))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color(white: scheme == .dark ? 0.55 : 0.6))
        if symbol.hasPrefix("speaker") {
            image
                .fixedSize()
                .padding(.leading, Self.speakerLeading)
                // speaker.slash.fill is drawn 1 pt higher than the other speakers: lowered, its
                // body lines up with theirs and it sits in the middle of the slider.
                .offset(y: symbol == "speaker.slash.fill" ? 1 : 0)
                .frame(height: height)
        } else {
            image.frame(width: height, height: height)
        }
    }

    /// speaker.slash.fill's ink spans 0.75–10.0 pt of its 11 pt image (10 pt semibold): its
    /// centre lands on the knob's centre (11 pt) with the image's left edge here.
    static let speakerLeading: CGFloat = 5.6

    private var trackColor: Color {
        switch (enabled, scheme) {
        case (true, .dark): return Color.white.opacity(0.17)
        case (true, _): return Color.black.opacity(0.13)
        case (false, .dark): return Color.white.opacity(0.07)
        case (false, _): return Color.white.opacity(0.22)
        }
    }

    private var rimColor: Color {
        switch (enabled, scheme) {
        case (true, .dark): return Color.white.opacity(0.06)
        case (true, _): return Color.black.opacity(0.2)
        case (false, .dark): return Color.white.opacity(0.12)
        case (false, _): return Color.black.opacity(0.17)
        }
    }

    /// The speaker glyph for a level, as Control Center shows it.
    static func speakerSymbol(_ level: Double, muted: Bool = false) -> String {
        if muted || level < 0.001 { return "speaker.slash.fill" }
        if level < 0.34 { return "speaker.wave.1.fill" }
        if level < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

// MARK: - Icon button

/// A small borderless SF Symbol button with a tooltip, grey until hovered; the accent colour (or
/// `onColor`) while `isOn`.
struct IconButton: View {
    var symbol: String
    var help: String
    var isOn = false
    var onColor: Color = .systemAccent
    var size: CGFloat = 12
    var enabled = true
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(isOn ? onColor : Color.primary.opacity(hovering && enabled ? 0.8 : 0.5))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - Device menu

/// An icon that opens a menu of devices, with a check mark on the current one. With a `title`,
/// the whole row is the button: the device name on the left, the icon on the right.
struct DeviceMenu: View {
    var symbol: String
    var help: String
    var devices: [AudioDevice]
    var selectedUID: String?
    /// A first item, e.g. "Follow System Output" (selected when `selectedUID` is nil).
    var defaultTitle: String?
    var isOn = false
    var title: String?
    /// Room kept free left of the icon for a button laid over the row (the microphone's mute).
    var trailingInset: CGFloat = 0
    var onSelect: (AudioDevice?) -> Void
    @State private var hovering = false

    var body: some View {
        let menu = Menu {
            if let defaultTitle {
                Toggle(defaultTitle, isOn: Binding(get: { selectedUID == nil }, set: { _ in onSelect(nil) }))
                Divider()
            }
            ForEach(devices) { device in
                Toggle(isOn: Binding(get: { selectedUID == device.uid }, set: { _ in onSelect(device) })) {
                    Label(device.name, systemImage: device.symbol)
                }
            }
        } label: {
            if let title {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4 + trailingInset)
                    icon
                }
                .frame(maxWidth: .infinity, minHeight: 18)
                .contentShape(Rectangle())
            } else {
                icon.contentShape(Rectangle())
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .help(help)
        if title == nil { menu.fixedSize() } else { menu.frame(maxWidth: .infinity) }
    }

    private var icon: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isOn ? Color.systemAccent : Color.primary.opacity(hovering ? 0.8 : 0.5))
            .frame(width: 20, height: 18)
    }
}

/// A device section's title row: the device name and the chevrons open the device menu from
/// anywhere on the row. `accessory` sits over the row, just left of the chevrons, and keeps
/// its own clicks.
struct DeviceTitle<Accessory: View>: View {
    var title: String
    var help: String
    var devices: [AudioDevice]
    var selectedUID: String?
    var accessoryWidth: CGFloat = 0
    var onSelect: (AudioDevice?) -> Void
    var accessory: Accessory

    init(title: String, help: String, devices: [AudioDevice], selectedUID: String?, accessoryWidth: CGFloat = 0,
         onSelect: @escaping (AudioDevice?) -> Void, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.help = help
        self.devices = devices
        self.selectedUID = selectedUID
        self.accessoryWidth = accessoryWidth
        self.onSelect = onSelect
        self.accessory = accessory()
    }

    var body: some View {
        DeviceMenu(symbol: "chevron.up.chevron.down", help: help, devices: devices, selectedUID: selectedUID,
                   title: title, trailingInset: accessoryWidth == 0 ? 0 : accessoryWidth + 2, onSelect: onSelect)
            .overlay(alignment: .trailing) {
                accessory.padding(.trailing, 22)
            }
            .frame(height: 16)
            .padding(.top, 13.5)
            .padding(.bottom, 10.5)
    }
}

// MARK: - Section title

/// Bold section title with the spacing of the system menu (as in ScreenControl).
struct SectionTitle<Accessory: View>: View {
    var text: String
    var accessory: Accessory

    init(text: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.text = text
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            accessory
        }
        .frame(height: 16)
        .padding(.top, 13.5)
        .padding(.bottom, 10.5)
    }
}
