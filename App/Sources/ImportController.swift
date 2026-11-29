import AppKit
import Combine
import OmiImportCore
import SwiftUI

/// The app's state: the chosen folder, Engelbart, the mailbox, the pendant
/// as the phone reports it, Omi's cloud, and what is held: recordings, what
/// was said in them, and who said it. Everything the window and the menu
/// show comes from here.
@MainActor
final class ImportController: ObservableObject {
    static let shared = ImportController()

    @Published var settings = Settings.load() { didSet { if settings != oldValue { settings.save() } } }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var transcripts: [String: Transcript] = [:]
    @Published private(set) var people = People()
    /// The recording being transcribed now.
    @Published private(set) var transcribing: String?
    @Published private(set) var speechStatus: String?
    @Published private(set) var speechProblem = false

    @Published private(set) var mailboxStatus: String?
    @Published private(set) var mailboxProblem = false
    @Published private(set) var mailboxCounts: MailboxCounts?
    /// The pairing code; shown to the phone as a QR code with the address.
    @Published private(set) var phoneCode = PairingCode.value.flatMap(Pairing.normalize)
    /// The pendant, as the phone last described it.
    @Published private(set) var pendant: PendantReport?
    /// Settings sent to the phone that it hasn't said it carried out.
    @Published private(set) var wishes: PendantWishes?
    @Published private(set) var progress: Progress?

    /// What Omi's cloud last said; nil with no key.
    @Published private(set) var cloudStatus: String?
    @Published private(set) var cloudProblem = false
    @Published private(set) var cloudConnected = CloudKey.value?.isEmpty == false

    @Published var engelbartQuestion: Question?
    @Published private(set) var engelbartStatus: EngelbartStatus = .notAdded
    @Published private(set) var engelbartBusy = false
    private(set) var engelbart = Engelbart.detect()

    struct Progress: Equatable {
        var done: Int
        var total: Int
        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    }

    /// One line of the Recordings list: audio from the pendant, or a
    /// conversation from Omi's cloud.
    struct Row: Identifiable, Equatable {
        var id: String { file }
        var file: String
        var start: Date
        var seconds: Double
        var fromCloud: Bool
        /// Who spoke, most first, as `Person.id`s.
        var speakers: [String] = []
        /// The first words said.
        var preview = ""
        var transcribed = false
    }

    struct Question: Equatable {
        var title: String
        var message: String
    }

    enum EngelbartStatus: Equatable {
        case notAdded, waitingForQuit, added
        case failed(String)
    }

    private var mailbox: MailboxLink?
    private var cloud: CloudLink?
    private var speech: SpeechQueue?
    private var recordings: [String: Recording] = [:]
    private var observers: [NSObjectProtocol] = []

    var isBusy: Bool { progress != nil || transcribing != nil }
    private var layout: RecordingLayout? { settings.destinationURL.map { RecordingLayout(folder: $0) } }

    func start() {
        reloadLibrary()
        refreshEngelbartStatus()
        // An app quitting may be Engelbart letting go of its library.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.addToEngelbartIfWaiting() }
        })
        // Engelbart may have closed while this app wasn't running.
        addToEngelbartIfWaiting()
        let cloud = CloudLink(controller: self)
        self.cloud = cloud
        cloud.start()
        let speech = SpeechQueue(controller: self)
        self.speech = speech
        speech.addBacklog()
        let mailbox = MailboxLink(controller: self)
        self.mailbox = mailbox
        if phoneCode == nil, settings.destination != nil { makePhoneCode() }
        mailbox.start()
    }

    // MARK: Folder

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose the folder recordings are kept in."
        panel.directoryURL = settings.destinationURL ?? Self.suggestedParent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        use(url)
    }

    func createFolder() {
        let panel = NSSavePanel()
        panel.title = "New Folder for Recordings"
        panel.prompt = "Create"
        panel.nameFieldLabel = "Folder name:"
        panel.nameFieldStringValue = "Omi"
        panel.canCreateDirectories = true
        panel.directoryURL = Self.suggestedParent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            use(url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// ~/personal, the Personal project's folder in Engelbart, when it is
    /// there; else the home folder.
    private static var suggestedParent: URL {
        let personal = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("personal", isDirectory: true)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: personal.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? personal : FileManager.default.homeDirectoryForCurrentUser
    }

    private func use(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard path != settings.destination else { return }
        settings.destination = path
        Log.write("folder: \(path)")
        speech?.stop()
        reloadLibrary()
        refreshEngelbartStatus()
        askAboutEngelbart()
        if phoneCode == nil { makePhoneCode() }
        mailbox?.restart()
        cloud?.reset()
        speech?.addBacklog()
    }

    func openFolder() {
        guard let url = settings.destinationURL else { return }
        NSWorkspace.shared.open(url)
    }

    func reveal(_ file: String) {
        guard let folder = settings.destinationURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(file)])
    }

    func audioURL(_ file: String) -> URL? {
        guard let url = settings.destinationURL?.appendingPathComponent(file),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    // MARK: Engelbart

    private func askAboutEngelbart() {
        engelbart = Engelbart.detect()
        guard engelbart != nil, let folder = settings.destinationURL, !settings.inEngelbart else { return }
        let name = folder.lastPathComponent
        var message = "Engelbart will list the recordings in “\(name)” where they are. Nothing is copied, and later recordings appear there too."
        if !Engelbart.canList(folder) {
            message += "\n\nThis folder is outside your home folder, which Engelbart doesn't list from. It would show as missing."
        }
        engelbartQuestion = Question(title: "Add “\(name)” to Engelbart's library?", message: message)
    }

    func answerEngelbart(add: Bool) {
        engelbartQuestion = nil
        settings.engelbart = add ? .yes : .no
        guard add else { refreshEngelbartStatus(); return }
        addToEngelbart()
    }

    private func refreshEngelbartStatus() {
        if settings.inEngelbart {
            engelbartStatus = .added
        } else if settings.engelbart == .yes, settings.destination != nil {
            engelbartStatus = .waitingForQuit
        } else {
            engelbartStatus = .notAdded
        }
    }

    private func addToEngelbartIfWaiting() {
        guard engelbartStatus == .waitingForQuit, !engelbartBusy else { return }
        addToEngelbart()
    }

    /// Writes the row now if no copy of Engelbart has the library open;
    /// otherwise waits for Engelbart to close.
    private func addToEngelbart() {
        guard let install = Engelbart.detect() ?? engelbart, let folder = settings.destinationURL else { return }
        engelbart = install
        engelbartBusy = true
        let destination = folder.path
        Task.detached(priority: .utility) {
            let outcome: Result<Engelbart.State, Error>
            do {
                outcome = .success(try Engelbart.run("add", folder: folder, name: folder.lastPathComponent, install: install))
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run { self.finishEngelbart(outcome, folder: destination) }
        }
    }

    private func finishEngelbart(_ outcome: Result<Engelbart.State, Error>, folder: String) {
        engelbartBusy = false
        switch outcome {
        case .success(.present(let id)):
            settings.engelbartFolder = folder
            settings.engelbartRowID = id
            Log.write("engelbart: folder is in the library as \(id)")
        case .success(.absent):
            break
        case .failure(Engelbart.Problem.inUse):
            Log.write("engelbart: library is open; adding when Engelbart closes")
        case .failure(let error):
            Log.write("engelbart: \(error.localizedDescription)")
            engelbartStatus = .failed(error.localizedDescription)
            return
        }
        refreshEngelbartStatus()
    }

    func quitEngelbartAndAdd() {
        guard let install = engelbart else { return }
        engelbartBusy = true
        Task {
            let (released, reopen) = await Engelbart.quitHolders(of: install)
            engelbartBusy = false
            guard released else {
                engelbartStatus = .failed("Engelbart didn't close. Quit it yourself and the folder is added then.")
                return
            }
            addToEngelbart()
            // Open Engelbart again once the row is written.
            if let reopen {
                while engelbartBusy { try? await Task.sleep(nanoseconds: 300_000_000) }
                NSWorkspace.shared.openApplication(at: reopen, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            }
        }
    }

    // MARK: The mailbox

    /// What the phone scans: where the mailbox is, and the code.
    var pairingLink: PairingLink? {
        guard let address = settings.mailboxURL, let code = phoneCode else { return nil }
        return PairingLink(mailbox: address, code: code)
    }

    /// Takes a mailbox address as typed. False when it isn't one.
    func setMailbox(address typed: String) -> Bool {
        guard let url = MailboxAddress.url(from: typed) else { return false }
        guard url.absoluteString != settings.mailbox else { return true }
        settings.mailbox = url.absoluteString
        mailboxCounts = nil
        if phoneCode == nil { makePhoneCode() }
        mailbox?.restart()
        return true
    }

    func checkNow() {
        mailbox?.visit()
        cloud?.reset()
    }

    func setMailboxStatus(_ text: String?, problem: Bool = false) {
        mailboxStatus = text
        mailboxProblem = problem
    }

    func setMailbox(counts: MailboxCounts) {
        mailboxCounts = counts
    }

    func setProgress(_ value: Progress?) {
        progress = value
    }

    func didReceive(_ recording: Recording) {
        settings.lastImport = Date()
        recordings[recording.file] = recording
        rebuildRows()
        speech?.add(recording.file, first: true)
    }

    private func makePhoneCode() {
        let code = Pairing.newCode()
        guard PairingCode.save(code) else { return }
        phoneCode = code
    }

    /// A new code: the phone paired before can no longer send until it is
    /// shown this one. What is waiting under the old code is collected first.
    func newPhoneCode() {
        let old = phoneCode
        let new = Pairing.newCode()
        Task {
            do {
                if let old { try await mailbox?.move(from: old, to: new) }
                guard PairingCode.save(new) else { return }
                phoneCode = new
                setMailboxStatus("New code. Show it to your phone.")
            } catch {
                setMailboxStatus("The code wasn't changed: \((error as? MailboxError)?.text ?? error.localizedDescription)", problem: true)
            }
            mailbox?.restart()
        }
    }

    func setKeepInCloud(_ keep: Bool) {
        settings.keepInCloud = keep
    }

    func clearKept() {
        mailbox?.clearKept()
    }

    // MARK: The pendant

    func setPendant(_ report: PendantReport) {
        pendant = report
        if let sent = wishes, let applied = report.appliedWishes, applied >= sent.at.addingTimeInterval(-0.5) { wishes = nil }
    }

    /// Asks the phone to change something on the pendant. Each change is
    /// added to what was already asked and not yet done.
    func wish(_ change: (inout PendantWishes) -> Void) {
        var next = wishes ?? PendantWishes()
        change(&next)
        next.at = Date()
        wishes = next
        mailbox?.send(next)
    }

    // MARK: Recordings, transcripts, people

    func reloadLibrary() {
        guard let layout else {
            rows = []
            transcripts = [:]
            recordings = [:]
            people = People()
            return
        }
        let ledger = Ledger.load(from: layout.ledgerURL).recordings
        recordings = Dictionary(ledger.map { ($0.file, $0) }, uniquingKeysWith: { $1 })
        people = People.load(from: layout.peopleURL)
        transcripts = Dictionary(ledger.compactMap { recording in
            Transcript.load(from: layout.transcriptURL(for: recording.file)).map { (recording.file, $0) }
        }, uniquingKeysWith: { $1 })
        rebuildRows()
    }

    private func rebuildRows() {
        guard let layout else { rows = []; return }
        let pendant = recordings.values.map { recording -> Row in
            var row = Row(file: recording.file, start: recording.start, seconds: recording.seconds, fromCloud: false)
            if let transcript = transcripts[recording.file] {
                row.transcribed = true
                row.speakers = transcript.personIDs
                row.preview = transcript.lines.prefix(3).map(\.text).joined(separator: " ")
            }
            return row
        }
        let cloud = CloudState.load(from: layout.cloudStateURL).items.values.map {
            Row(file: $0.file, start: $0.start, seconds: $0.seconds, fromCloud: true,
                preview: Self.title(ofCloudNote: $0.file), transcribed: true)
        }
        rows = (pendant + cloud).sorted { $0.start > $1.start }
    }

    /// A cloud note's title: its file name without the time it starts with.
    static func title(ofCloudNote file: String) -> String {
        let name = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let match = name.range(of: #"^\d{4}-\d\d-\d\d \d\d-\d\d-\d\d( \d+)? (?=\D)"#, options: .regularExpression) else { return name }
        return String(name[match.upperBound...])
    }

    func cloudChanged() {
        rebuildRows()
    }

    func setTranscribing(_ file: String?) {
        transcribing = file
    }

    func setSpeechStatus(_ text: String?, problem: Bool = false) {
        speechStatus = text
        speechProblem = problem
    }

    func setTranscribe(_ on: Bool) {
        settings.transcribe = on
        if on { speech?.addBacklog() } else { speech?.stop() }
    }

    func transcribeAgain(_ file: String) {
        speech?.add(file, first: true)
    }

    /// The speech helper is done with a recording: match its voices to
    /// people, keep the transcript, and write the words into the note.
    func didTranscribe(_ file: String, _ result: SpeechResult) {
        transcribing = nil
        guard let layout, recordings[file] != nil else { return }
        transcripts[file] = Transcript(result, audio: file, people: &people)
        try? people.save(to: layout.peopleURL)
        write([file])
        rebuildRows()
    }

    /// Saves these transcripts and writes their notes again.
    private func write(_ files: Set<String>) {
        guard let layout else { return }
        for file in files {
            guard var transcript = transcripts[file], let recording = recordings[file] else { continue }
            do {
                let note = layout.note(for: recording, transcript: transcript, people: people)
                if let digest = try layout.write(note: note, for: recording, previous: transcript.noteDigest) {
                    transcript.noteDigest = digest
                } else {
                    Log.write("note: \(file) was edited by hand; left as it is")
                }
                transcripts[file] = transcript
                try transcript.save(to: layout.transcriptURL(for: file))
            } catch {
                Log.write("note: \(file): \(error)")
            }
        }
    }

    private func files(mentioning person: String) -> Set<String> {
        Set(transcripts.filter { $0.value.voices.contains { $0.person == person } }.keys)
    }

    /// Everywhere `from` was heard, it was `into`.
    private func replaceEverywhere(_ from: String, with into: String) -> Set<String> {
        var touched = Set<String>()
        for file in Array(transcripts.keys) {
            if transcripts[file]?.replace(person: from, with: into) == true { touched.insert(file) }
        }
        return touched.union(files(mentioning: into))
    }

    private func savePeople(andWrite files: Set<String>) {
        if let layout { try? people.save(to: layout.peopleURL) }
        write(files)
        rebuildRows()
    }

    /// Says who a voice in a recording is, by name. A name someone already
    /// has means that person. A nameless voice given a new name keeps it
    /// everywhere it was heard.
    func assign(voice index: Int, in file: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, var transcript = transcripts[file], transcript.voices.indices.contains(index) else { return }
        let current = transcript.voices[index].person
        var touched: Set<String> = [file]
        if let known = people.persons.first(where: { $0.name?.caseInsensitiveCompare(name) == .orderedSame }) {
            let merged = transcript.assign(voice: index, to: known.id, people: &people)
            transcripts[file] = transcript
            if let merged { touched.formUnion(replaceEverywhere(merged.from, with: merged.into)) }
            touched.formUnion(files(mentioning: known.id))
        } else if let person = people[current], person.name == nil {
            people.name(current, name)
            transcript.voices[index].confirmed = true
            transcripts[file] = transcript
            touched.formUnion(files(mentioning: current))
        } else {
            let voice = transcript.voices[index]
            transcript.voices[index].person = people.enroll(voice.print ?? [], seconds: voice.seconds, name: name,
                                                             model: transcript.voiceModel)
            transcript.voices[index].confirmed = true
            transcripts[file] = transcript
        }
        Log.write("people: a voice in \(file) is \(name)")
        savePeople(andWrite: touched)
    }

    /// Moves one line to another of the recording's voices.
    func setVoice(ofLine line: Int, in file: String, to voice: Int) {
        guard var transcript = transcripts[file], transcript.lines.indices.contains(line),
              transcript.voices.indices.contains(voice) else { return }
        transcript.lines[line].voice = voice
        transcripts[file] = transcript
        write([file])
        rebuildRows()
    }

    func rename(person id: String, to name: String) {
        let left = people.name(id, name)
        savePeople(andWrite: left == id ? files(mentioning: id) : replaceEverywhere(id, with: left))
    }

    func merge(person id: String, into other: String) {
        people.merge(id, into: other)
        savePeople(andWrite: replaceEverywhere(id, with: other))
    }

    /// Forgets a person: their voice is no longer recognised, and what they
    /// said is marked unknown.
    func forget(person id: String) {
        people.remove(id)
        savePeople(andWrite: replaceEverywhere(id, with: ""))
    }

    /// How much someone has been heard: seconds of speech and in how many recordings.
    func heard(_ id: String) -> (seconds: Double, recordings: [String]) {
        var seconds = 0.0
        var files: [String] = []
        for (file, transcript) in transcripts {
            let theirs = transcript.voices.filter { $0.person == id }.reduce(0) { $0 + $1.seconds }
            if theirs > 0 {
                seconds += theirs
                files.append(file)
            }
        }
        return (seconds, files.sorted(by: >))
    }

    // MARK: Omi's cloud

    func setCloudStatus(_ text: String?, problem: Bool = false) {
        cloudStatus = text
        cloudProblem = problem
    }

    /// Keeps the developer key and checks the cloud with it at once.
    func connectCloud(key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard CloudKey.save(key) else {
            setCloudStatus("The key couldn't be saved to your keychain.", problem: true)
            return
        }
        cloudConnected = true
        cloud?.reset()
    }

    func disconnectCloud() {
        CloudKey.remove()
        cloudConnected = false
        setCloudStatus(nil)
    }

    #if DEBUG
    /// For snapshots: shows what is on disk and what the environment says,
    /// starts nothing.
    func loadForSnapshot() {
        let environment = ProcessInfo.processInfo.environment
        reloadLibrary()
        refreshEngelbartStatus()
        mailboxStatus = environment["OMI_IMPORT_STATUS"] ?? "Up to date at 14:02"
        phoneCode = phoneCode ?? "0123456789ABCDEFGHJK"
        if let status = environment["OMI_IMPORT_CLOUD_STATUS"] {
            cloudConnected = true
            cloudStatus = status
        }
        // OMI_IMPORT_ASSIGN="<file>|<voice>|<name>" names a voice, as a click would.
        if let parts = environment["OMI_IMPORT_ASSIGN"]?.split(separator: "|").map(String.init), parts.count == 3,
           let voice = Int(parts[1]) {
            assign(voice: voice, in: parts[0], to: parts[2])
        }
        if environment["OMI_IMPORT_SAMPLE"] == "1" {
            mailboxCounts = MailboxCounts(waiting: .init(items: 0, bytes: 0), kept: .init(items: 12, bytes: 148_000_000),
                                          sending: .init(items: 0, bytes: 0))
            pendant = PendantReport(at: Date().addingTimeInterval(-40), connected: true, name: "Omi", firmware: "3.0.24",
                                    battery: 82, charging: false, muted: false, brightness: 40, gain: 6, tapMutes: true,
                                    lastAudio: Date().addingTimeInterval(-95), onPhone: 1,
                                    oldestOnPhone: Date().addingTimeInterval(-600))
            transcribing = rows.first { !$0.transcribed && !$0.fromCloud }?.file
            if transcribing != nil { speechStatus = "Transcribing 1 of 2" }
        }
    }
    #endif
}
