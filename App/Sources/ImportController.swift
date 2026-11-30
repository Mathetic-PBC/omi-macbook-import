import AppKit
import Combine
import OmiImportCore
import SwiftUI

/// The app's state: the chosen folder, Engelbart, the mailbox, the pendant
/// as the phone reports it, Omi's cloud, and what is held: recordings, the
/// conversations they make, what was said in them and who said it.
/// Everything the window and the menu show comes from here.
@MainActor
final class ImportController: ObservableObject {
    static let shared = ImportController()

    @Published var settings = Settings.load() { didSet { if settings != oldValue { settings.save() } } }
    /// Every conversation, newest first: the pendant's and the cloud's.
    @Published private(set) var conversations: [ConversationRow] = []
    @Published private(set) var transcripts: [String: Transcript] = [:]
    @Published private(set) var people = People()
    /// Voices waiting for a name, the most heard first.
    @Published private(set) var unnamed: [Unnamed] = []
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
    @Published private(set) var firmwareStatus: String?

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
    private var watcher: FolderWatcher?
    private(set) var recordings: [String: Recording] = [:]
    private var folderState = FolderState()
    private var observers: [NSObjectProtocol] = []
    private var arrangePending = false

    var isBusy: Bool { progress != nil || transcribing != nil }
    var layout: RecordingLayout? { settings.destinationURL.map { RecordingLayout(folder: $0) } }

    func start() {
        reloadLibrary(quarantine: true)
        refreshEngelbartStatus()
        // An app quitting may be Engelbart letting go of its library.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.addToEngelbartIfWaiting() }
        })
        // Engelbart may have closed while this app wasn't running.
        addToEngelbartIfWaiting()
        watch()
        let cloud = CloudLink(controller: self)
        self.cloud = cloud
        cloud.start()
        let speech = SpeechQueue(controller: self)
        speech.options = settings.speechOptions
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
        panel.directoryURL = settings.destinationURL ?? Self.suggestedParent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        use(url)
    }

    func createFolder() {
        let panel = NSSavePanel()
        panel.title = "New Folder"
        panel.prompt = "Create"
        panel.nameFieldLabel = "Folder name:"
        panel.nameFieldStringValue = "Recordings"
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
        Player.shared.stop()
        reloadLibrary(quarantine: true)
        watch()
        refreshEngelbartStatus()
        askAboutEngelbart()
        if phoneCode == nil { makePhoneCode() }
        mailbox?.restart()
        cloud?.reset()
        speech?.addBacklog()
    }

    /// Notices files deleted, moved or edited outside the app.
    private func watch() {
        watcher = settings.destinationURL.map { folder in
            FolderWatcher(folder: folder) { [weak self] in self?.folderChanged() }
        }
    }

    private func folderChanged() {
        let gone = Set(recordings.keys.filter { audioURL($0) == nil })
        Player.shared.stop(ifPlayingAny: gone)
        rebuildRows()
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
        var message = "Engelbart lists the conversations in “\(name)” where they are. Nothing is copied."
        if !Engelbart.canList(folder) {
            message += "\n\nThis folder is outside your home folder, which Engelbart doesn't list from."
        }
        engelbartQuestion = Question(title: "Add “\(name)” to Engelbart?", message: message)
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
                engelbartStatus = .failed("Engelbart didn't close")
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
        if let layout, let moved = try? Quarantine(layout: layout).run(only: [recording.file]), !moved.isEmpty {
            Log.write("quarantine: \(recording.file) arrived damaged (\(moved[0].reason.rawValue)); set aside")
            return
        }
        recordings[recording.file] = recording
        arrange()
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
                setMailboxStatus(nil)
            } catch {
                setMailboxStatus("Code not changed: \((error as? MailboxError)?.text ?? error.localizedDescription)", problem: true)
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

    /// Hands a firmware file to the phone, which installs it on the pendant.
    func sendFirmware(_ zip: URL) {
        let version = zip.deletingPathExtension().lastPathComponent
        firmwareStatus = "Sending \(zip.lastPathComponent)"
        Task {
            do {
                try await mailbox?.sendFirmware(zip, version: version)
                firmwareStatus = "Sent \(zip.lastPathComponent)"
                Log.write("firmware: left \(zip.lastPathComponent) for the phone")
            } catch {
                firmwareStatus = error.localizedDescription
                Log.write("firmware: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Recordings, conversations, notes

    /// Reads the folder again. With `quarantine`, first sets damaged
    /// recordings aside (at launch and when the folder changes).
    func reloadLibrary(quarantine: Bool = false) {
        guard let layout else {
            conversations = []
            transcripts = [:]
            recordings = [:]
            people = People()
            unnamed = []
            return
        }
        if quarantine {
            do {
                let moved = try Quarantine(layout: layout).run()
                if !moved.isEmpty {
                    // A recording can be both; each count is of its own test.
                    let shapes = moved.filter { $0.reason == .shape }.count
                    let dates = moved.filter { !Quarantine.isPossible($0.recording.start) }.count
                    Log.write("quarantine: set \(moved.count) damaged recordings aside (\(shapes) not the pendant's audio, \(dates) with impossible dates)")
                }
            } catch {
                Log.write("quarantine: \(error)")
            }
        }
        let ledger = Ledger.load(from: layout.ledgerURL).recordings
        recordings = Dictionary(ledger.map { ($0.file, $0) }, uniquingKeysWith: { $1 })
        people = People.load(from: layout.peopleURL)
        people.learnFrom = settings.learnFrom
        folderState = FolderState.load(from: layout.folderStateURL)
        transcripts = Dictionary(ledger.compactMap { recording in
            Transcript.load(from: layout.transcriptURL(for: recording.file)).map { (recording.file, $0) }
        }, uniquingKeysWith: { $1 })
        arrangeNow()
    }

    /// Recordings whose audio is in the folder, as conversations.
    private var pendantConversations: [Conversation] {
        Conversation.group(recordings.values.filter { audioURL($0.file) != nil })
    }

    /// Speech in a conversation, from what of it is transcribed; nil while
    /// none of it is. With transcribing off, the length of its audio.
    private func speech(of files: [String], seconds: Double) -> (speech: Double?, media: Bool) {
        let heard = files.compactMap { transcripts[$0] }
        guard settings.transcribe else { return (seconds, heard.contains { $0.media }) }
        guard !heard.isEmpty else { return (nil, false) }
        func spoken(_ transcript: Transcript) -> Double { transcript.voices.reduce(0) { $0 + $1.seconds } }
        let total = heard.reduce(0) { $0 + spoken($1) }
        let media = heard.filter(\.media).reduce(0) { $0 + spoken($1) }
        return (total, total > 0 && media * 2 > total)
    }

    private func verdict(_ conversation: Conversation) -> EngelbartRule.Verdict {
        let (speech, media) = speech(of: conversation.files, seconds: conversation.seconds)
        return settings.rule.verdict(speech: speech, media: media, choice: folderState.choice(for: conversation.files))
    }

    private var placements: [String: NoteArranger.Placement] = [:]

    /// Puts every note where it belongs, soon: several changes in a row
    /// arrange the folder once.
    func arrange() {
        guard !arrangePending else { return }
        arrangePending = true
        DispatchQueue.main.async { [weak self] in
            self?.arrangePending = false
            self?.arrangeNow()
        }
    }

    private func arrangeNow() {
        guard let layout else { return }
        let arranger = NoteArranger(layout: layout)
        var state = folderState
        do {
            let result = try arranger.arrange(pendantConversations, include: { self.verdict($0).reaches },
                                              transcripts: transcripts, people: people, state: &state)
            placements = result.placements
            var summary = result.summary
            for item in CloudState.load(from: layout.cloudStateURL).items.values {
                let verdict = settings.rule.verdict(speech: item.seconds, media: false, choice: state.choice(for: [item.file]))
                placements[item.file] = try arranger.placeCloudNote(item, include: verdict.reaches, summary: &summary)
            }
            if summary != NoteArranger.Summary() {
                Log.write("notes: \(summary.written) written, \(summary.moved) moved, \(summary.superseded) replaced by a conversation's, \(summary.edited) edited by hand and left")
            }
        } catch {
            Log.write("notes: \(error)")
        }
        folderState = state
        try? state.save(to: layout.folderStateURL)
        rebuildRows()
    }

    private func rebuildRows() {
        guard let layout else { conversations = []; return }
        let pendant = pendantConversations.map { conversation -> ConversationRow in
            let (speech, media) = speech(of: conversation.files, seconds: conversation.seconds)
            var spoke: [String: Double] = [:]
            var preview = ""
            for part in conversation.parts {
                guard let transcript = transcripts[part.file] else { continue }
                for voice in transcript.voices where !voice.person.isEmpty { spoke[voice.person, default: 0] += voice.seconds }
                if preview.isEmpty { preview = transcript.lines.prefix(3).map(\.text).joined(separator: " ") }
            }
            let placement = placements[conversation.id]
            return ConversationRow(
                id: conversation.id, fromCloud: false, start: conversation.start, end: conversation.end,
                seconds: conversation.seconds,
                parts: conversation.parts.map { .init(file: $0.file, start: $0.start, seconds: $0.seconds, transcribed: transcripts[$0.file] != nil) },
                speech: speech, speakers: spoke.sorted { $0.value > $1.value }.map(\.key), preview: preview, media: media,
                verdict: verdict(conversation), note: placement?.path, edited: placement?.isEdited ?? false)
        }
        let cloud = CloudState.load(from: layout.cloudStateURL).items.values.compactMap { item -> ConversationRow? in
            let placement = placements[item.file]
            let note = placement?.path ?? item.file
            guard FileManager.default.fileExists(atPath: layout.folder.appendingPathComponent(note).path) else { return nil }
            return ConversationRow(
                id: item.file, fromCloud: true, start: item.start, end: item.start.addingTimeInterval(item.seconds),
                seconds: item.seconds, parts: [], speech: item.seconds, speakers: [], preview: item.title, media: false,
                verdict: settings.rule.verdict(speech: item.seconds, media: false, choice: folderState.choice(for: [item.file])),
                note: note, edited: placement?.isEdited ?? false)
        }
        conversations = (pendant + cloud).sorted { $0.start > $1.start }
        rebuildUnnamed()
    }

    func conversation(_ id: String?) -> ConversationRow? {
        guard let id else { return nil }
        return conversations.first { $0.id == id }
    }

    /// Puts a conversation in Engelbart or leaves it out by hand; nil goes
    /// back to the rule.
    func choose(_ include: Bool?, for row: ConversationRow) {
        let files = row.fromCloud ? [row.id] : row.parts.map(\.file)
        folderState.choose(include, for: files)
        Log.write("engelbart: \(row.id) \(include.map { $0 ? "put in" : "left out" } ?? "back to the rule") by hand")
        arrangeNow()
    }

    func setRule(_ rule: EngelbartRule) {
        guard rule != settings.rule else { return }
        settings.rule = rule
        arrangeNow()
    }

    /// Moves a conversation's audio and note to the Trash. The ledger keeps
    /// its lines, so the mailbox never hands the same recording over again.
    func trash(_ row: ConversationRow) {
        guard let folder = settings.destinationURL else { return }
        var urls = row.parts.map { folder.appendingPathComponent($0.file) }
        if let note = row.note { urls.append(folder.appendingPathComponent(note)) }
        Player.shared.stop(ifPlayingAny: Set(row.parts.map(\.file)))
        Player.shared.stop(owner: row.id)
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                Log.write("trash: \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        Log.write("trash: \(row.id), \(urls.count) files")
        arrangeNow()
    }

    /// A cloud conversation's note as it is now, wherever it is kept.
    func noteText(_ row: ConversationRow) -> String {
        guard let folder = settings.destinationURL, let note = row.note else { return "" }
        return (try? String(contentsOf: folder.appendingPathComponent(note), encoding: .utf8)) ?? ""
    }

    // MARK: Transcripts and people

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
        arrange()
    }

    func transcribeAgain(_ files: [String]) {
        for file in files.reversed() { speech?.add(file, first: true) }
    }

    /// The speech helper is done with a recording: match its voices to
    /// people, keep the transcript, and write the conversation's note again.
    ///
    /// A recording that began before `learnFrom` only matches voices to
    /// people already known. One transcribed before keeps the names given
    /// by hand: each goes to the new voice that sounds most like it.
    func didTranscribe(_ file: String, _ result: SpeechResult) {
        transcribing = nil
        guard let layout, let recording = recordings[file] else { return }
        var transcript: Transcript
        if recording.start < settings.learnFrom {
            var copy = people
            transcript = Transcript(result, audio: file, people: &copy)
            let matched = people.match(result.voices, model: result.voiceModel)
            for index in transcript.voices.indices { transcript.voices[index].person = matched[index] }
        } else {
            transcript = Transcript(result, audio: file, people: &people)
        }
        if let before = transcripts[file] {
            for voice in before.voices where voice.confirmed && people[voice.person] != nil {
                guard let print = voice.print else { continue }
                let nearest = transcript.voices.indices
                    .compactMap { index in transcript.voices[index].print.map { (index, People.distance($0, print)) } }
                    .min { $0.1 < $1.1 }
                if let nearest, nearest.1 <= People.sureVoice {
                    transcript.voices[nearest.0].person = voice.person
                    transcript.voices[nearest.0].confirmed = true
                }
            }
        }
        transcripts[file] = transcript
        try? transcript.save(to: layout.transcriptURL(for: file))
        try? people.save(to: layout.peopleURL)
        arrange()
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

    /// Saves these transcripts and the people, and writes the notes again.
    private func save(_ files: Set<String>) {
        guard let layout else { return }
        try? people.save(to: layout.peopleURL)
        for file in files {
            try? transcripts[file]?.save(to: layout.transcriptURL(for: file))
        }
        arrange()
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
        save(touched)
    }

    /// Moves one line to another of the recording's voices.
    func setVoice(ofLine line: Int, in file: String, to voice: Int) {
        guard var transcript = transcripts[file], transcript.lines.indices.contains(line),
              transcript.voices.indices.contains(voice) else { return }
        transcript.lines[line].voice = voice
        transcripts[file] = transcript
        save([file])
    }

    func rename(person id: String, to name: String) {
        let left = people.name(id, name)
        save(left == id ? files(mentioning: id) : replaceEverywhere(id, with: left))
    }

    func merge(person id: String, into other: String) {
        people.merge(id, into: other)
        save(replaceEverywhere(id, with: other))
    }

    /// Forgets a person: their voice is no longer recognised, and what they
    /// said is marked unknown.
    func forget(person id: String) {
        people.remove(id)
        save(replaceEverywhere(id, with: ""))
    }

    /// Names whatever waits in "Who's this?".
    func name(_ item: Unnamed, _ name: String) {
        switch item.kind {
        case .person(let id): rename(person: id, to: name)
        case .voice(let file, let index): assign(voice: index, in: file, to: name)
        }
    }

    func setLearnFrom(_ date: Date) {
        settings.learnFrom = date
        people.learnFrom = date
        rebuildUnnamed()
    }

    /// Learns voices again from `learnFrom` on; see `People.relearn`.
    func relearn() {
        guard let layout else { return }
        var all = transcripts
        people.relearn(transcripts: &all, starts: recordings.mapValues(\.start), since: settings.learnFrom)
        people.learnFrom = settings.learnFrom
        transcripts = all
        Log.write("people: relearned voices from \(settings.learnFrom.formatted()); \(people.persons.count) people")
        try? people.save(to: layout.peopleURL)
        for (file, transcript) in all { try? transcript.save(to: layout.transcriptURL(for: file)) }
        arrangeNow()
    }

    /// How much someone has been heard: seconds of speech and in which recordings, newest first.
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

    /// Voices worth a name: people heard but never named, and voices nobody
    /// was matched to that spoke for ten seconds or more, both only from
    /// recordings since `learnFrom` that don't sound like TV.
    private func rebuildUnnamed() {
        let since = settings.learnFrom
        var found: [Unnamed] = []
        var persons: [String: (seconds: Double, file: String, line: Transcript.Line?)] = [:]
        for (file, transcript) in transcripts {
            guard let recording = recordings[file], recording.start >= since, !transcript.media, audioURL(file) != nil else { continue }
            for (index, voice) in transcript.voices.enumerated() {
                let longest = transcript.lines.filter { $0.voice == index }.max { ($0.end - $0.start) < ($1.end - $1.start) }
                if voice.person.isEmpty {
                    guard voice.seconds >= Unnamed.least, voice.print != nil else { continue }
                    found.append(Unnamed(id: "\(file)#\(index)", kind: .voice(file: file, index: index), seconds: voice.seconds,
                                         file: file, start: recording.start, line: longest))
                } else if people[voice.person]?.name == nil, people[voice.person] != nil {
                    var entry = persons[voice.person] ?? (0, file, longest)
                    entry.seconds += voice.seconds
                    if let longest, (longest.end - longest.start) > ((entry.line?.end ?? 0) - (entry.line?.start ?? 0)) {
                        entry.file = file
                        entry.line = longest
                    }
                    persons[voice.person] = entry
                }
            }
        }
        for (id, entry) in persons where entry.seconds >= Unnamed.least {
            found.append(Unnamed(id: id, kind: .person(id), seconds: entry.seconds, file: entry.file,
                                 start: recordings[entry.file]?.start ?? Date(), line: entry.line))
        }
        unnamed = found.sorted { $0.seconds > $1.seconds }
    }

    func label(_ item: Unnamed) -> String {
        if case .person(let id) = item.kind { return people.label(id) }
        return "Unknown"
    }

    // MARK: Words and language

    /// Saves the words and the language, leaves them in the mailbox, and
    /// transcribes again what was recorded since `learnFrom`.
    func setVocabulary(_ words: [String], language: String?) {
        let words = words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard words != settings.vocabulary || language != settings.language else { return }
        settings.vocabulary = words
        settings.language = language
        settings.vocabularyAt = Date()
        speech?.options = settings.speechOptions
        mailbox?.leave(VocabularyNote(at: settings.vocabularyAt!, words: words, language: language), as: MailboxNote.vocabulary)
        Log.write("speech: \(words.count) custom words, language \(language ?? "automatic"); transcribing again since \(settings.learnFrom.formatted())")
        transcribeRecent()
    }

    /// The words as the mailbox has them, when they are newer than these.
    func adopt(_ note: VocabularyNote) {
        guard note.at > (settings.vocabularyAt ?? .distantPast).addingTimeInterval(1) else { return }
        settings.vocabulary = note.words
        settings.language = note.language
        settings.vocabularyAt = note.at
        speech?.options = settings.speechOptions
        transcribeRecent()
    }

    private func transcribeRecent() {
        let recent = recordings.values.filter { $0.start >= settings.learnFrom && audioURL($0.file) != nil }
            .sorted { $0.start > $1.start }.map(\.file)
        for file in recent { speech?.add(file) }
    }

    // MARK: Status

    /// A few true numbers for the foot of the rail.
    var statusLines: [(text: String, problem: Bool)] {
        var lines: [(text: String, problem: Bool)] = []
        if let progress { lines.append(("Collecting \(Int(progress.fraction * 100))%", false)) }
        if let last = settings.lastImport { lines.append(("Received \(last.ago)", false)) }
        if let waiting = mailboxCounts?.waiting, waiting.items > 0 {
            lines.append(("\(waiting.items) in the mailbox", false))
        }
        if let speech = speechStatus { lines.append((speech, speechProblem)) }
        if mailboxProblem, let status = mailboxStatus { lines.append((status, true)) }
        if cloudProblem, let status = cloudStatus { lines.append((status, true)) }
        return lines
    }

    // MARK: Omi's cloud

    func setCloudStatus(_ text: String?, problem: Bool = false) {
        cloudStatus = text
        cloudProblem = problem
    }

    func cloudChanged() {
        arrange()
    }

    /// Keeps the developer key and checks the cloud with it at once.
    func connectCloud(key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard CloudKey.save(key) else {
            setCloudStatus("Not saved to the keychain", problem: true)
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
    /// starts nothing that reaches out.
    func loadForSnapshot() {
        let environment = ProcessInfo.processInfo.environment
        if let media = environment["OMI_IMPORT_MEDIA"] { PendingSample.markMedia(Set(media.split(separator: ",").map(String.init))) }
        reloadLibrary(quarantine: environment["OMI_IMPORT_QUARANTINE"] == "1")
        refreshEngelbartStatus()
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
            mailboxCounts = MailboxCounts(waiting: .init(items: 2, bytes: 4_200_000), kept: .init(items: 12, bytes: 148_000_000),
                                          sending: .init(items: 0, bytes: 0))
            pendant = PendantReport(at: Date().addingTimeInterval(-40), connected: true, name: "Omi", firmware: "3.0.21",
                                    battery: 82, charging: false, muted: false, brightness: 40, gain: 6, tapMutes: true,
                                    lastAudio: Date().addingTimeInterval(-95), onPhone: 1,
                                    oldestOnPhone: Date().addingTimeInterval(-600))
            pendant?.ringUnread = 76_000
            pendant?.ringCapacity = 1_115_064
            pendant?.ringWritten = 1_204_000
            pendant?.ringDropped = 0
            pendant?.model = "Omi CV1"
            pendant?.hardwareRevision = "CV1 rev 2"
            pendant?.serial = "A1B2C3"
            pendant?.copiedToday = CopiedToday(day: CopiedToday.key(for: Date()), bytes: 84_000_000, seconds: 3_900)
            pendant?.latestFirmware = "3.0.21"
            settings.lastImport = Date().addingTimeInterval(-12 * 60)
            transcribing = conversations.first { !$0.fromCloud }?.parts.first?.file
            if transcribing != nil { speechStatus = "Transcribing 3 of 9" }
        }
    }
    #endif
}

/// One line of the Recordings list: a conversation from the pendant, or one
/// copied from Omi's cloud.
struct ConversationRow: Identifiable, Equatable {
    /// The first recording's audio file, or the cloud note's file.
    var id: String
    var fromCloud: Bool
    var start: Date
    var end: Date
    /// Length of the audio, adding up the parts.
    var seconds: Double
    var parts: [Part]
    /// Seconds of speech, nil before any of it is transcribed.
    var speech: Double?
    /// Who spoke, most first, as `Person.id`s.
    var speakers: [String]
    /// The first words said, or a cloud conversation's title.
    var preview: String
    /// Sounds like TV, film or video.
    var media: Bool
    var verdict: EngelbartRule.Verdict
    /// Where its note is, relative to the folder.
    var note: String?
    /// Its note was edited by hand and is left as it is.
    var edited: Bool

    struct Part: Identifiable, Equatable {
        var id: String { file }
        var file: String
        var start: Date
        var seconds: Double
        var transcribed: Bool
    }

    /// Its note is where Engelbart reads.
    var inEngelbart: Bool { note.map { !$0.hasPrefix(".omi-import/") } ?? verdict.reaches }
    var files: [String] { parts.map(\.file) }
}

extension NoteArranger.Placement {
    var isEdited: Bool {
        if case .edited = self { return true }
        return false
    }
}

/// A voice waiting for a name.
struct Unnamed: Identifiable, Equatable {
    /// Speech a voice needs before it is asked about: under ten seconds a
    /// voiceprint says little (docs/speech.md).
    static let least: Double = 10

    enum Kind: Equatable {
        /// Someone heard before and enrolled, never named.
        case person(String)
        /// A voice in one recording nobody was matched to.
        case voice(file: String, index: Int)
    }

    var id: String
    var kind: Kind
    var seconds: Double
    /// The recording the sample is from, and its start.
    var file: String
    var start: Date
    /// Their longest line, to listen to.
    var line: Transcript.Line?
}

/// The custom words and the language, as left in the mailbox.
struct VocabularyNote: Codable, Equatable {
    var at: Date
    var words: [String]
    var language: String?
}

extension MailboxNote {
    /// Mac ↔ mailbox: the custom words and the transcription language.
    static let vocabulary = "vocabulary"
}
