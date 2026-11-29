import AppKit
import OmiImportCore
import SwiftUI

/// The pendant, as the phone last described it, and its settings. This Mac
/// never talks to the pendant: a change made here is left in the mailbox and
/// the phone carries it out the next time it looks, within about a minute
/// while it is with the pendant.
struct PendantPane: View {
    @EnvironmentObject private var controller: ImportController
    @State private var brightness = 50.0
    @State private var gain = 5.0

    var body: some View {
        Page(title: controller.pendant?.name ?? "Pendant") {
            if let pendant = controller.pendant {
                Block(title: "Now") {
                    Setting(label: state(pendant), problem: !pendant.connected) {
                        if let muted = pendant.muted {
                            Button(showsMuted(muted) ? "Unmute" : "Mute") { controller.wish { $0.muted = !showsMuted(muted) } }
                                .buttonStyle(InkButton())
                        }
                    }
                    if let battery = pendant.battery {
                        Setting(label: "Battery") { Text("\(battery)%\(pendant.charging == true ? ", charging" : "")").foregroundStyle(Palette.grey) }
                    }
                    if let last = pendant.lastAudio {
                        Setting(label: "Last audio off the pendant") { Text(last.ago).foregroundStyle(Palette.grey) }
                    }
                    Setting(label: "Waiting on your phone") {
                        Text(pendant.onPhone == 0 ? "Nothing" : "\(pendant.onPhone), oldest \(pendant.oldestOnPhone?.ago ?? "")")
                            .foregroundStyle(Palette.grey)
                    }
                    if let counts = controller.mailboxCounts {
                        Setting(label: "Waiting in the mailbox") {
                            Text(counts.waiting.items == 0 ? "Nothing" : "\(counts.waiting.items), \(formatBytes(counts.waiting.bytes))")
                                .foregroundStyle(Palette.grey)
                        }
                    }
                }

                Block(title: "Settings") {
                    if pendant.muted != nil {
                        Setting(label: "One tap mutes, one more unmutes") {
                            InkToggle(isOn: Binding(
                                get: { controller.wishes?.tapMutes ?? pendant.tapMutes },
                                set: { on in controller.wish { $0.tapMutes = on } }))
                        }
                    }
                    if pendant.brightness != nil {
                        Setting(label: "Light") {
                            Slider(value: $brightness, in: 0...100, step: 5) { editing in
                                if !editing { controller.wish { $0.brightness = Int(brightness) } }
                            }
                            .tint(Palette.ink)
                            .frame(width: 220)
                            Text("\(Int(brightness))%").foregroundStyle(Palette.grey).frame(width: 44, alignment: .trailing)
                        }
                    }
                    if pendant.gain != nil {
                        Setting(label: "Microphone") {
                            Slider(value: $gain, in: 0...8, step: 1) { editing in
                                if !editing { controller.wish { $0.gain = Int(gain) } }
                            }
                            .tint(Palette.ink)
                            .frame(width: 220)
                            Text("\(Int(gain))").foregroundStyle(Palette.grey).frame(width: 44, alignment: .trailing)
                        }
                    }
                    if pendant.muted == nil, pendant.brightness == nil, pendant.gain == nil {
                        Text("This pendant's firmware has no settings to change.").foregroundStyle(Palette.grey)
                    }
                    if controller.wishes != nil {
                        Text("Sent. Your phone changes it the next time it looks.").font(.small).foregroundStyle(Palette.grey)
                    }
                }

                Block(title: "About") {
                    if let firmware = pendant.firmware {
                        Setting(label: "Firmware") { Text(firmware).foregroundStyle(Palette.grey) }
                    }
                    Setting(label: "Your phone last said") { Text(pendant.at.ago).foregroundStyle(Palette.grey) }
                }
            } else {
                Text(controller.settings.mailbox == nil
                     ? "Add the mailbox in Setup and pair your phone. The pendant shows here once the phone has seen it."
                     : "Nothing from your phone yet.")
                    .foregroundStyle(Palette.grey)
            }
        }
        .onAppear(perform: adopt)
        .onChange(of: controller.pendant) { _, _ in if controller.wishes == nil { adopt() } }
    }

    /// Mute as asked for, until the phone says what it is.
    private func showsMuted(_ reported: Bool) -> Bool { controller.wishes?.muted ?? reported }

    private func state(_ pendant: PendantReport) -> String {
        guard pendant.connected else { return "Not with your phone since \(pendant.at.formatted(date: .abbreviated, time: .shortened))" }
        return showsMuted(pendant.muted ?? false) ? "Muted" : "Recording"
    }

    private func adopt() {
        brightness = Double(controller.pendant?.brightness ?? 50)
        gain = Double(controller.pendant?.gain ?? 5)
    }
}
