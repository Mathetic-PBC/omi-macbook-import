import SwiftUI

// The pieces both screens are made of, after Engelbart's: rows in a grey
// group with no lines between them, a small capital label above each group,
// one blue for what can be pressed, a row that washes grey while pressed.

/// A group of rows under a small capital label.
struct RowGroup<Content: View>: View {
    @Environment(\.theme) private var theme
    var title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .medium))
                    .tracking(1.2)
                    .foregroundStyle(theme.fnt)
                    .padding(.leading, 16)
            }
            VStack(spacing: 0) { content }
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel2))
        }
    }
}

/// A label and its value on one line.
struct Line: View {
    @Environment(\.theme) private var theme
    var label: String
    var value: String
    var tone: Tone = .plain

    enum Tone { case plain, problem, accent }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(theme.ink)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(tone == .problem ? theme.del : tone == .accent ? theme.acc : theme.mut)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
        .font(Fonts.row)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }
}

/// A row that does something: blue, or red for what can't be undone.
struct ActionRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    var title: String
    /// When given, the title is a plain label and this is the action ("Ask").
    var value: String?
    var destructive = false
    var chevron = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title).foregroundStyle(value != nil || chevron ? theme.ink : destructive ? theme.del : theme.acc)
                Spacer(minLength: 8)
                if let value { Text(value).foregroundStyle(theme.acc).monospacedDigit() }
                if chevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.fnt)
                }
            }
            .font(Fonts.row)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(WashStyle())
    }
}

/// A row with a switch.
struct SwitchRow: View {
    @Environment(\.theme) private var theme
    var title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { Text(title).foregroundStyle(theme.ink) }
            .tint(theme.acc)
            .font(Fonts.row)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
    }
}

/// A row with a slider under its label and value.
struct SliderRow: View {
    @Environment(\.theme) private var theme
    var title: String
    var value: String
    @Binding var level: Double
    var range: ClosedRange<Double>
    var step: Double
    var done: () -> Void

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).foregroundStyle(theme.ink)
                Spacer()
                Text(value).foregroundStyle(theme.mut).monospacedDigit()
            }
            Slider(value: $level, in: range, step: step) { editing in if !editing { done() } }
                .tint(theme.acc)
        }
        .font(Fonts.row)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// A thin bar for how far something has got.
struct Bar: View {
    @Environment(\.theme) private var theme
    var value: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.bd)
                Capsule().fill(theme.acc).frame(width: max(4, proxy.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: 4)
    }
}

/// A compact button: filled blue for the one thing to do, else grey.
struct Pill: View {
    @Environment(\.theme) private var theme
    var title: String
    var filled = false
    var destructive = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Fonts.button)
                .foregroundStyle(filled ? Color.white : destructive ? theme.del : theme.ink)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(filled ? theme.acc : theme.hov))
        }
        .buttonStyle(.plain)
    }
}

/// Washes grey while pressed; no fade, no scale.
struct WashStyle: ButtonStyle {
    @Environment(\.theme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? theme.hov : Color.clear)
    }
}

extension Date {
    /// "just now", "4 min ago", "3 h ago".
    var ago: String {
        let seconds = -timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 48 * 3600 { return "\(Int(seconds / 3600)) h ago" }
        return "\(Int(seconds / 86_400)) days ago"
    }
}
