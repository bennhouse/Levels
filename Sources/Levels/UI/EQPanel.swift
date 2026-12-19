import AppKit
import SwiftUI

/// "EQ" at the bottom right of the panel: lit in the accent colour while the equalizer changes the
/// sound. A click opens or closes the equalizer section above it (the panel grows with it).
struct EQChip: View {
    @ObservedObject var eq: Equalizer
    @State private var hovering = false

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: PanelWindow.resizeDuration)) { eq.open.toggle() }
        } label: {
            Text("EQ")
                .font(.system(size: 12, weight: eq.active ? .semibold : .medium))
                .foregroundStyle(eq.active ? Color.systemAccent : Color.primary)
                // Dimmed with an opacity, not a fainter colour: a new colour redraws the text,
                // and when the hover ended halfway through the panel's closing (the button
                // sliding away from the pointer), SwiftUI drew it straight at its final place,
                // so "EQ" jumped ahead of the rest and came back.
                .opacity(eq.active ? 1 : (hovering || eq.open ? 0.8 : 0.5))
                .padding(.horizontal, 5)
                .frame(height: 18)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
        .animation(.easeInOut(duration: 0.2), value: eq.active)
        .help(eq.open ? "Hide Equalizer" : "Show Equalizer")
        .accessibilityLabel(eq.open ? "Hide Equalizer" : "Show Equalizer")
    }
}

/// The system-wide equalizer, as in CD: an on/off switch, the level trim, and three knobs. Every
/// change goes straight to the taps' filters (see Equalizer.swift).
struct EQSection: View {
    @ObservedObject var eq: Equalizer
    /// The trim last shown, kept while the label fades out (so it never reads "0 dB").
    @State private var shownTrim: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.13))
                .frame(height: 1)
                .padding(.top, 2)
            SectionTitle(text: "Equalizer") {
                // The level is lowered by the response's highest point, so boosts don't clip.
                Text(Self.dB(shownTrim))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .contentTransition(.identity)
                    .opacity(eq.on && eq.trim < 0 ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: eq.on && eq.trim < 0)
                    .help("Level lowered so that boosts don't clip")
                    .onAppear { shownTrim = eq.trim }
                    .onChange(of: eq.trim) { _, t in if t < 0 { shownTrim = t } }
                Toggle("Equalizer", isOn: Binding(get: { eq.on }, set: { eq.setOn($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
            HStack(spacing: 14) {
                ForEach(EQBand.allCases, id: \.self) { b in
                    let g = eq.gains[b.rawValue]
                    let lit = abs(g) >= 0.05 && eq.on
                    VStack(spacing: 0) {
                        EQKnob(eq: eq, band: b)
                            .frame(width: EQKnob.size, height: EQKnob.size)
                            .padding(.bottom, 7)
                        Text(b.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.85))
                        // A band that changes the sound shows its value in the accent colour.
                        Text(Self.dB(g))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(lit ? Color.systemAccent : Color.primary.opacity(0.5))
                            .contentTransition(.identity)
                            .padding(.top, 2)
                            .animation(.easeInOut(duration: 0.2), value: lit)
                    }
                    .frame(width: 74)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 12)
        }
        .padding(.horizontal, 14)
    }

    static func dB(_ v: Double) -> String {
        if abs(v) < 0.05 { return "0 dB" }
        return (v > 0 ? "+" : "−") + String(format: "%.1f dB", abs(v))
    }
}

/// One band: CD's rotary knob. 270° of travel: 0 dB straight up, −6 dB at the lower left, +6 dB at
/// the lower right; the pointer takes the accent colour when the band is not at 0 dB. Dragging right
/// (or up) turns it clockwise, relative to where the drag began; ⌥ turns it slowly; the scroll wheel
/// turns it; a double click puts it back at 0 dB, gliding. Drawn in SwiftUI (it follows light and
/// dark), with an AppKit view on top for the mouse.
struct EQKnob: View {
    static let size: CGFloat = 46
    /// Snapshots: ImageRenderer can't draw AppKit views, so the mouse layer is left out.
    nonisolated(unsafe) static var snapshot = false
    @ObservedObject var eq: Equalizer
    let band: EQBand
    @State private var dragging = false
    /// The angle shown: follows the value directly, gliding only on a jump (a double click's reset).
    @State private var shown: Double?

    private var value: Double { eq.gains[band.rawValue] }

    var body: some View {
        let capR = Self.size / 2 - 3
        let range = EQBand.range
        let degrees = (value - range.lowerBound) / (range.upperBound - range.lowerBound) * 270 - 135
        let accent = eq.on && abs(value) >= 0.05
        ZStack {
            Circle()
                .fill(Color.primary.opacity(dragging ? 0.13 : 0.08))
                .frame(width: capR * 2, height: capR * 2)
            Circle()
                .strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.75)
                .frame(width: capR * 2, height: capR * 2)
            // The pointer: a short groove from near the edge towards the centre.
            Capsule()
                .fill(accent ? Color.systemAccent : Color.primary.opacity(0.85))
                .frame(width: 2.5, height: capR * 0.40 + 2.5)
                .offset(y: -capR * 0.60)
                .rotationEffect(.degrees(shown ?? degrees))
                .animation(.easeInOut(duration: 0.2), value: accent)
        }
        .frame(width: Self.size, height: Self.size)
        .onChange(of: degrees) { old, new in
            // Like CD: a jump of more than 1.5 dB glides there in 0.22 s; small steps follow at once.
            if !dragging && abs(new - old) > 1.5 / 12 * 270 {
                withAnimation(.easeOut(duration: 0.22)) { shown = new }
            } else {
                shown = new
            }
        }
        .overlay {
            if !Self.snapshot { knobInput }
        }
        .accessibilityElement()
        .accessibilityLabel(band.title)
        .accessibilityValue(EQSection.dB(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: eq.set(band, value + 0.5)
            case .decrement: eq.set(band, value - 0.5)
            @unknown default: break
            }
        }
    }

    private var knobInput: some View {
        KnobInput(value: { eq.gains[band.rawValue] },
                  onDrag: { d in dragging = d },
                  onChange: { v in
                      // Turning a band while the equalizer is off turns it on: that's what turning it means.
                      if !eq.on { eq.setOn(true) }
                      eq.set(band, v)
                  })
    }
}

/// The knob's mouse: relative drags (the knob never jumps under the pointer), scroll, double click.
private struct KnobInput: NSViewRepresentable {
    let value: () -> Double
    let onDrag: (Bool) -> Void
    let onChange: (Double) -> Void

    func makeNSView(context: Context) -> KnobInputView { KnobInputView() }

    func updateNSView(_ v: KnobInputView, context: Context) {
        v.value = value
        v.onDrag = onDrag
        v.onChange = onChange
    }
}

final class KnobInputView: NSView {
    /// Points of drag for the whole range.
    private static let dragRange: CGFloat = 170
    var value: () -> Double = { 0 }
    var onDrag: (Bool) -> Void = { _ in }
    var onChange: (Double) -> Void = { _ in }
    private var raw = 0.0
    private var range: ClosedRange<Double> { EQBand.range }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Sends a new value: 0.1 dB steps, with a soft notch at 0 dB.
    private func send(_ v: Double) {
        var v = (v * 10).rounded() / 10
        if abs(v) < 0.25 { v = 0 }
        v = min(range.upperBound, max(range.lowerBound, v))
        guard v != value() else { return }
        onChange(v)
    }

    override func mouseDown(with event: NSEvent) {
        // Double click: back to 0 dB (the knob glides there).
        if event.clickCount == 2 {
            onDrag(false)
            onChange(0)
            return
        }
        onDrag(true)
        raw = value()
    }
    override func mouseDragged(with event: NSEvent) {
        let dx = event.deltaX, dy = -event.deltaY
        let fine: Double = event.modifierFlags.contains(.option) ? 0.2 : 1
        raw += Double(dx + dy) / Double(Self.dragRange) * (range.upperBound - range.lowerBound) * fine
        raw = min(range.upperBound + 1, max(range.lowerBound - 1, raw))
        send(raw)
    }
    override func mouseUp(with event: NSEvent) { onDrag(false) }
    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY, dx = -event.scrollingDeltaX
        let d = abs(dy) > abs(dx) ? dy : dx
        let step = event.hasPreciseScrollingDeltas ? Double(d) / 40 : Double(d) * 0.5
        send(value() + step)
    }
}
