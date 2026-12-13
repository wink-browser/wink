import SwiftUI

/// Listen to Page's player, over the page being read (View › Listen to Page): back a sentence, pause or go on,
/// on a sentence, the speed, and stop.
struct ListenBarView: View {
    let listening = Listening.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let paused = listening.phase == .paused
        HStack(spacing: 2) {
            Image(systemName: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: listening.phase == .speaking && !reduceMotion)
                .foregroundStyle(Color(nsColor: Theme.coralNS))
                .frame(width: 24)
                .help(listening.voiceName.isEmpty ? "Listening" : "Read by \(listening.voiceName)")
                .accessibilityHidden(true)
            button("backward.fill", "Previous Sentence") { listening.previous() }
            button(paused ? "play.fill" : "pause.fill", paused ? "Resume" : "Pause") { listening.togglePause() }
                .disabled(listening.phase == .preparing)
            button("forward.fill", "Next Sentence") { listening.next() }
            Menu {
                ForEach(Listening.speeds, id: \.self) { speed in
                    Toggle(Self.text(speed), isOn: Binding(get: { listening.speed == speed }, set: { if $0 { listening.speed = speed } }))
                }
            } label: {
                Text(Self.text(listening.speed)).font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(minWidth: 36)
            .help("Speed")
            .accessibilityLabel("Speed, \(Self.text(listening.speed))")
            button("xmark", "Stop Listening") { listening.stop() }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(Theme.hairline))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .padding(2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Listen to Page")
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "xmark" ? 10 : 11, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    /// "1×", "1.25×".
    static func text(_ speed: Double) -> String {
        var number = String(format: "%.2f", speed)
        while number.hasSuffix("0") { number.removeLast() }
        if number.hasSuffix(".") { number.removeLast() }
        return number + "×"
    }
}
