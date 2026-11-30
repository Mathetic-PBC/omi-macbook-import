import SwiftUI

/// The one large control: Recording (blue) or Muted (red).
///
/// The old screen's Mute button jumped. Muting a pendant whose firmware has
/// no mute of its own added "muted only while this phone is connected" to
/// the line above the button, which wrapped to a second line and pushed the
/// button down under the finger by a line; the headline, its colour and the
/// button's title swapped at once with no transition, all of it during the
/// plain button style's press fade. And a mute read sent before the write
/// could come back after it with the old value and flip everything back.
///
/// Here nothing around the control changes size: the disc and the word sit
/// in fixed frames. The red grows out from the middle over the blue, the
/// microphone turns into a struck-out one, and the word cross-fades, all
/// driven by one number from 0 (recording) to 1 (muted), so any moment of
/// the change can be drawn and looked at. The two words and the two
/// microphones hand over in turn rather than cross-fading on top of each
/// other, which drew "Recording" and "Muted" as one smudge half-way.
struct MuteControl: View {
    @Environment(\.theme) private var theme
    var muted: Bool
    /// Dimmed while the pendant is away; still pressable, which sets what
    /// it will be once it is back.
    var present: Bool
    /// Draws the change stopped at this point, for snapshots.
    var frozenAt: Double?
    var action: () -> Void
    @State private var presses = 0

    static let diameter: CGFloat = 168

    var body: some View {
        Button {
            presses += 1
            action()
        } label: {
            MuteFace(progress: frozenAt ?? (muted ? 1 : 0), blue: theme.acc, red: theme.del, ink: theme.ink, dim: !present)
        }
        .buttonStyle(PressStyle())
        .animation(.easeInOut(duration: 0.26), value: muted)
        .animation(.easeInOut(duration: 0.2), value: present)
        .sensoryFeedback(.impact(weight: .medium), trigger: presses)
        .accessibilityLabel(muted ? "Muted" : "Recording")
        .accessibilityHint(muted ? "Records again" : "Mutes the pendant")
    }
}

/// The disc and the word at one point of the change.
struct MuteFace: View, Animatable {
    var progress: Double
    var blue: Color
    var red: Color
    var ink: Color
    var dim: Bool

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    /// The recording side, gone by 0.45; the muted side, from 0.55.
    private var outgoing: Double { max(0, 1 - progress / 0.45) }
    private var incoming: Double { max(0, (progress - 0.55) / 0.45) }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(blue)
                Circle().fill(red).scaleEffect(progress)
                Image(systemName: "mic.fill")
                    .opacity(outgoing)
                    .scaleEffect(1 - 0.15 * progress)
                Image(systemName: "mic.slash.fill")
                    .opacity(incoming)
                    .scaleEffect(0.85 + 0.15 * progress)
            }
            .font(.system(size: 54, weight: .medium))
            .foregroundStyle(Color.white)
            .frame(width: MuteControl.diameter, height: MuteControl.diameter)
            .opacity(dim ? 0.4 : 1)
            // One word leaves before the other arrives, a few points apart,
            // so the two are never drawn over each other.
            ZStack {
                Text("Recording").foregroundStyle(ink).opacity(outgoing).offset(y: -6 * progress)
                Text("Muted").foregroundStyle(red).opacity(incoming).offset(y: 6 * (1 - progress))
            }
            .font(.system(size: 28, weight: .medium))
            .tracking(-0.3)
            .frame(width: 240, height: 34)
            .opacity(dim ? 0.55 : 1)
        }
        .contentShape(Rectangle())
    }
}

/// A little smaller while pressed; nothing else.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
