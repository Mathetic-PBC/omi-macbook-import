import AppKit
import OmiImportCore
import ServiceManagement
import SwiftUI

/// Everything set once: the folder and what reaches Engelbart, the phone,
/// transcription, the look, and Omi's cloud.
struct SetupPane: View {
    @EnvironmentObject private var controller: ImportController
    @State private var address = ""
    @State private var addressRefused = false
    @State private var cloudKey = ""
    @State private var words = ""
    @State private var confirmingCode = false
    @State private var copied = false
    @State private var loginOn = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    /// Least speech a conversation needs to reach Engelbart.
    static let speechChoices: [(Double, String)] = [(0, "Any"), (30, "30 s"), (60, "1 min"), (120, "2 min"), (300, "5 min"), (600, "10 min")]

    /// Parakeet TDT v3's 25 languages, by code (FluidAudio's `Language`).
    static let languages: [(String, String)] = [
        ("bg", "Bulgarian"), ("hr", "Croatian"), ("cs", "Czech"), ("da", "Danish"), ("nl", "Dutch"), ("en", "English"),
        ("et", "Estonian"), ("fi", "Finnish"), ("fr", "French"), ("de", "German"), ("el", "Greek"), ("hu", "Hungarian"),
        ("it", "Italian"), ("lv", "Latvian"), ("lt", "Lithuanian"), ("mt", "Maltese"), ("pl", "Polish"), ("pt", "Portuguese"),
        ("ro", "Romanian"), ("ru", "Russian"), ("sk", "Slovak"), ("sl", "Slovenian"), ("es", "Spanish"), ("sv", "Swedish"),
        ("uk", "Ukrainian"),
    ]

    var body: some View {
        Page(title: "Setup") {
            Block(title: "Folder") {
                Setting(label: controller.settings.destinationURL.map { $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? "None") {
                    Button("Choose…") { controller.chooseFolder() }.buttonStyle(QuietButton())
                    Button("New…") { controller.createFolder() }
                        .buttonStyle(controller.settings.destination == nil ? AnyButtonStyle(InkButton()) : AnyButtonStyle(QuietButton()))
                }
                if controller.engelbart != nil { engelbart }
            }

            Block(title: "What reaches Engelbart") {
                Setting(label: "Speech at least") {
                    Picker("", selection: Binding(get: { controller.settings.rule.leastSpeech },
                                                  set: { value in var rule = controller.settings.rule; rule.leastSpeech = value; controller.setRule(rule) })) {
                        ForEach(Self.speechChoices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Setting(label: "Leave out TV and video") {
                    InkToggle(isOn: Binding(get: { controller.settings.rule.leaveOutMedia },
                                            set: { on in var rule = controller.settings.rule; rule.leaveOutMedia = on; controller.setRule(rule) }))
                }
                let pendant = controller.conversations.filter { !$0.fromCloud }
                let cloud = controller.conversations.filter(\.fromCloud)
                Setting(label: "In Engelbart") {
                    Text("\(pendant.filter(\.inEngelbart).count) of \(pendant.count) · cloud \(cloud.filter(\.inEngelbart).count) of \(cloud.count)")
                        .foregroundStyle(Palette.grey).monospacedDigit()
                }
            }

            Block(title: "Phone") {
                HStack(spacing: 8) {
                    TextField("", text: $address)
                        .placeholder("your-project.supabase.co", when: address.isEmpty)
                        .filled()
                        .onSubmit(saveAddress)
                    Button("Save", action: saveAddress)
                        .buttonStyle(controller.settings.mailbox == nil ? AnyButtonStyle(InkButton()) : AnyButtonStyle(QuietButton()))
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty
                                  || MailboxAddress.url(from: address)?.absoluteString == controller.settings.mailbox)
                }
                if addressRefused {
                    Text("Not an https address").font(.small).foregroundStyle(Palette.red)
                }
                if let link = controller.pairingLink {
                    HStack(alignment: .top, spacing: 18) {
                        if let code = QRCode.image(link.text) {
                            Image(nsImage: code)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 132, height: 132)
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Scan with Engelbart on your iPhone")
                            if controller.mailboxProblem, let status = controller.mailboxStatus {
                                Text(status).font(.small).foregroundStyle(Palette.red)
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
                }
                Setting(label: "Keep copies in the mailbox") {
                    InkToggle(isOn: Binding(get: { controller.settings.keepInCloud }, set: { controller.setKeepInCloud($0) }))
                }
                if let kept = controller.mailboxCounts?.kept, kept.items > 0 {
                    Setting(label: "\(kept.items) kept · \(formatBytes(kept.bytes))") {
                        Button("Delete") { controller.clearKept() }.buttonStyle(QuietButton(tone: Palette.red))
                    }
                }
            }

            Block(title: "Transcription") {
                Setting(label: "Transcribe on this Mac") {
                    InkToggle(isOn: Binding(get: { controller.settings.transcribe }, set: { controller.setTranscribe($0) }))
                }
                Setting(label: "Language") {
                    Picker("", selection: Binding(get: { controller.settings.language ?? "" },
                                                  set: { controller.setVocabulary(controller.settings.vocabulary, language: $0.isEmpty ? nil : $0) })) {
                        Text("Automatic").tag("")
                        ForEach(Self.languages, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                HStack(spacing: 8) {
                    TextField("", text: $words)
                        .placeholder("Custom words: Engelbart, Matuschak", when: words.isEmpty)
                        .filled()
                        .onSubmit(saveWords)
                    Button("Save", action: saveWords)
                        .buttonStyle(QuietButton())
                        .disabled(Self.split(words) == controller.settings.vocabulary)
                }
            }

            Block(title: "This Mac") {
                Setting(label: "Look") {
                    Segmented(selection: Binding(get: { controller.settings.theme }, set: { controller.settings.theme = $0 }),
                              options: Theme.allCases.map { ($0, $0.title) })
                        .frame(width: 160)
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
                        SecureField("", text: $cloudKey)
                            .placeholder("Developer key", when: cloudKey.isEmpty)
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
        .onAppear {
            address = controller.settings.mailboxURL?.host ?? controller.settings.mailbox ?? ""
            words = controller.settings.vocabulary.joined(separator: ", ")
        }
        .confirmationDialog("Make a new pairing code?", isPresented: $confirmingCode) {
            Button("New Code") { controller.newPhoneCode() }
        } message: {
            Text("Your phone can't send until it scans the new one.")
        }
    }

    static func split(_ typed: String) -> [String] {
        typed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func saveWords() {
        controller.setVocabulary(Self.split(words), language: controller.settings.language)
        words = controller.settings.vocabulary.joined(separator: ", ")
    }

    @ViewBuilder
    private var engelbart: some View {
        switch controller.engelbartStatus {
        case .added:
            Setting(label: "In Engelbart's library") {
                Image(systemName: "checkmark").foregroundStyle(Palette.ink)
            }
        case .waitingForQuit:
            Setting(label: "Added when Engelbart closes") {
                Button("Quit Engelbart and Add") { controller.quitEngelbartAndAdd() }
                    .buttonStyle(QuietButton())
                    .disabled(controller.engelbartBusy)
            }
        case .notAdded:
            Setting(label: "Not in Engelbart's library") {
                Button("Add") { controller.answerEngelbart(add: true) }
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
