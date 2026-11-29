import AppKit
import OmiImportCore
import ServiceManagement
import SwiftUI

/// Everything that is set once: the folder, Engelbart, the mailbox and the
/// phone's pairing, Omi's cloud, and how the app behaves.
struct SetupPane: View {
    @EnvironmentObject private var controller: ImportController
    @State private var address = ""
    @State private var addressRefused = false
    @State private var cloudKey = ""
    @State private var confirmingCode = false
    @State private var copied = false
    @State private var loginOn = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Page(title: "Setup") {
            Block(title: "Folder") {
                Setting(label: controller.settings.destinationURL.map { $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? "Where recordings are kept") {
                    Button("Choose…") { controller.chooseFolder() }.buttonStyle(QuietButton())
                    Button("New Folder…") { controller.createFolder() }
                        .buttonStyle(controller.settings.destination == nil ? AnyButtonStyle(InkButton()) : AnyButtonStyle(QuietButton()))
                }
                if controller.engelbart != nil { engelbart }
            }

            Block(title: "Phone") {
                HStack(spacing: 8) {
                    TextField("Mailbox address", text: $address, prompt: Text("your-project.supabase.co"))
                        .filled()
                        .onSubmit(saveAddress)
                    Button("Save", action: saveAddress)
                        .buttonStyle(controller.settings.mailbox == nil ? AnyButtonStyle(InkButton()) : AnyButtonStyle(QuietButton()))
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty
                                  || MailboxAddress.url(from: address)?.absoluteString == controller.settings.mailbox)
                }
                if addressRefused {
                    Text("That isn't an https address.").font(.small).foregroundStyle(Palette.red)
                }
                if let link = controller.pairingLink {
                    HStack(alignment: .top, spacing: 18) {
                        if let code = QRCode.image(link.text) {
                            Image(nsImage: code)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 148, height: 148)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Scan with Omi Relay on your iPhone.")
                            if let status = controller.mailboxStatus {
                                Text(status).font(.small).foregroundStyle(controller.mailboxProblem ? Palette.red : Palette.grey)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 8) {
                                Button(copied ? "Copied" : "Copy Link") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(link.text, forType: .string)
                                    copied = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                                }
                                .buttonStyle(QuietButton())
                                Button("New Code…") { confirmingCode = true }.buttonStyle(QuietButton())
                            }
                        }
                    }
                    .padding(.top, 4)
                } else if controller.settings.destination == nil {
                    Text("Choose a folder first.").foregroundStyle(Palette.grey)
                }
            }

            Block(title: "Cloud copies") {
                Setting(label: "Delete from the mailbox once on this Mac") {
                    InkToggle(isOn: Binding(get: { !controller.settings.keepInCloud }, set: { controller.setKeepInCloud(!$0) }))
                }
                if let kept = controller.mailboxCounts?.kept, kept.items > 0 {
                    Setting(label: "\(kept.items) kept in the mailbox, \(formatBytes(kept.bytes))") {
                        Button("Delete Them") { controller.clearKept() }.buttonStyle(QuietButton(tone: Palette.red))
                    }
                }
            }

            Block(title: "On this Mac") {
                Setting(label: "Transcribe recordings and tell voices apart") {
                    InkToggle(isOn: Binding(get: { controller.settings.transcribe }, set: { controller.setTranscribe($0) }))
                }
                Setting(label: "Open at login") {
                    InkToggle(isOn: Binding(get: { loginOn }, set: setLogin))
                }
                if let loginError { Text(loginError).font(.small).foregroundStyle(Palette.red) }
            }

            Block(title: "Omi's cloud") {
                if controller.cloudConnected {
                    Setting(label: controller.cloudStatus ?? "Connected", problem: controller.cloudProblem) {
                        Button("Disconnect") { controller.disconnectCloud() }.buttonStyle(QuietButton())
                    }
                } else {
                    HStack(spacing: 8) {
                        SecureField("Developer key", text: $cloudKey, prompt: Text("omi_dev_… for what the Omi app already took"))
                            .filled()
                        Button("Connect") {
                            controller.connectCloud(key: cloudKey)
                            cloudKey = ""
                        }
                        .buttonStyle(QuietButton())
                        .disabled(cloudKey.trimmingCharacters(in: .whitespaces).isEmpty || controller.settings.destination == nil)
                    }
                    if let status = controller.cloudStatus, controller.cloudProblem {
                        Text(status).font(.small).foregroundStyle(Palette.red)
                    }
                }
            }
        }
        .onAppear { address = controller.settings.mailboxURL?.host ?? controller.settings.mailbox ?? "" }
        .confirmationDialog("Make a new pairing code?", isPresented: $confirmingCode) {
            Button("New Code") { controller.newPhoneCode() }
        } message: {
            Text("Your phone stops being able to send until it scans the new code.")
        }
    }

    @ViewBuilder
    private var engelbart: some View {
        switch controller.engelbartStatus {
        case .added:
            Setting(label: "In Engelbart's library") {
                Image(systemName: "checkmark").foregroundStyle(Palette.ink)
            }
        case .waitingForQuit:
            Setting(label: "Added to Engelbart when it next closes") {
                Button("Quit Engelbart and Add") { controller.quitEngelbartAndAdd() }
                    .buttonStyle(QuietButton())
                    .disabled(controller.engelbartBusy)
            }
        case .notAdded:
            Setting(label: "Not in Engelbart's library") {
                Button("Add to Engelbart") { controller.answerEngelbart(add: true) }
                    .buttonStyle(QuietButton())
                    .disabled(controller.settings.destination == nil || controller.engelbartBusy)
            }
        case .failed(let message):
            Setting(label: message, problem: true) {
                Button("Try Again") { controller.answerEngelbart(add: true) }
                    .buttonStyle(QuietButton())
                    .disabled(controller.engelbartBusy)
            }
        }
    }

    private func saveAddress() {
        addressRefused = !controller.setMailbox(address: address)
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginOn = SMAppService.mainApp.status == .enabled
    }
}

/// Lets one button take either of two styles.
struct AnyButtonStyle: ButtonStyle {
    private let body: (Configuration) -> AnyView

    init<Style: ButtonStyle>(_ style: Style) {
        body = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { body(configuration) }
}
