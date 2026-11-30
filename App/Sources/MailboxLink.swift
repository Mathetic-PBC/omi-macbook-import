import AppKit
import Foundation
import OmiImportCore

/// The secret the phone is given once, kept in the login keychain.
let PairingCode = Secret(service: "com.mathetic.OmiImport.phone", account: "pairing-code", debugVariable: "OMI_IMPORT_PAIRING")

/// The Mac's side of the mailbox. While the app runs it looks in once a
/// minute, and when the Mac wakes: collects what the phone left, reads what
/// the phone says about the pendant, and leaves word of its own.
///
/// This Mac never talks to the pendant. Settings changed here are left in
/// the mailbox as wishes; the phone carries them out.
@MainActor
final class MailboxLink {
    static var interval: TimeInterval {
        #if DEBUG
        if let seconds = ProcessInfo.processInfo.environment["OMI_IMPORT_MAILBOX_EVERY"].flatMap(Double.init) { return seconds }
        #endif
        return 60
    }
    /// How often the phone is told the Mac is still collecting.
    static let reportEvery: TimeInterval = 10 * 60

    private weak var controller: ImportController?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var running = false
    private var again = false
    private var opened = false
    private var lastReport = Date.distantPast
    /// Items this Mac couldn't open. Left in the mailbox and not downloaded
    /// again until the app next starts or the code changes.
    private var unopenable: Set<UUID> = []

    init(controller: ImportController) {
        self.controller = controller
    }

    private var client: MailboxClient? {
        guard let controller, let address = controller.settings.mailboxURL,
              let code = PairingCode.value.flatMap(Pairing.normalize) else { return nil }
        return MailboxClient(address: address, keys: MailboxKeys(code: code))
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.visit() }
        }
        // The Mac has been asleep: look as soon as the network is back.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self?.visit() }
        }
        visit()
    }

    /// The address, the code or the folder changed.
    func restart() {
        opened = false
        unopenable = []
        visit()
    }

    /// One look in the mailbox, unless one is under way; then one more after it.
    func visit() {
        guard let controller else { return }
        guard !running else { again = true; return }
        guard let folder = controller.settings.destinationURL else { return }
        guard let client else {
            controller.setMailboxStatus(controller.settings.mailbox == nil ? nil : "No pairing code", problem: controller.settings.mailbox != nil)
            return
        }
        running = true
        let keep = controller.settings.keepInCloud
        let store = HandoffStore(layout: RecordingLayout(folder: folder))
        Task {
            do {
                if !opened {
                    await store.sweep()
                    try await client.open()
                    opened = true
                    Log.write("mailbox: open at \(client.address.host ?? "?")")
                }
                let visit = try await client.sync()
                controller.setMailbox(counts: visit.count)
                if let report = visit.note(MailboxNote.pendant, as: PendantReport.self, keys: client.keys) {
                    controller.setPendant(report)
                }
                if let words = visit.note(MailboxNote.vocabulary, as: VocabularyNote.self, keys: client.keys) {
                    controller.adopt(words)
                }
                var arrived = 0
                let items = visit.items.filter { !unopenable.contains($0.id) }
                for (index, item) in items.enumerated() {
                    controller.setMailboxStatus(nil)
                    do {
                        let recording = try await client.collect(item, into: store, keep: keep) { done, total in
                            Task { @MainActor in controller.setProgress(.init(done: done, total: total)) }
                        }
                        Log.write("mailbox: collected \(recording.file): \(Int(recording.seconds)) s, \(recording.bytes) bytes")
                        #if DEBUG
                        print("mailbox: collected \(recording.file)")
                        #endif
                        controller.didReceive(recording)
                        arrived += 1
                    } catch let error as SealedError {
                        // Sealed with another code, or spoiled on the way. Left
                        // in the mailbox; the rest are still collected.
                        Log.write("mailbox: \(item.id) couldn't be opened: \(error)")
                        unopenable.insert(item.id)
                    }
                    controller.setProgress(nil)
                }
                if arrived > 0 || Date().timeIntervalSince(lastReport) > Self.reportEvery {
                    try await client.leave(MacReport(lastArrival: controller.settings.lastImport), as: MailboxNote.mac)
                    lastReport = Date()
                }
                if arrived > 0, let counts = try? await client.count() { controller.setMailbox(counts: counts) }
                if unopenable.isEmpty {
                    controller.setMailboxStatus(nil)
                } else {
                    controller.setMailboxStatus("\(unopenable.count) in the mailbox sealed with another code", problem: true)
                }
            } catch let error as MailboxError {
                if case .wrongCode = error { opened = false }
                Log.write("mailbox: \(error)")
                controller.setMailboxStatus(error.text, problem: true)
            } catch {
                Log.write("mailbox: \(error)")
                controller.setMailboxStatus("Not filed: \(error.localizedDescription)", problem: true)
            }
            controller.setProgress(nil)
            running = false
            if again {
                again = false
                self.visit()
            }
        }
    }

    /// Leaves settings for the phone to put on the pendant.
    func send(_ wishes: PendantWishes) {
        leave(wishes, as: MailboxNote.wishes)
    }

    /// Leaves a sealed note under a name.
    func leave<Value: Encodable>(_ value: Value, as name: String) {
        guard let client else { return }
        Task {
            do {
                try await client.leave(value, as: name)
                Log.write("mailbox: left \(name)")
            } catch {
                controller?.setMailboxStatus((error as? MailboxError)?.text ?? error.localizedDescription, problem: true)
            }
        }
    }

    /// Leaves a firmware file for the phone to put on the pendant.
    func sendFirmware(_ zip: URL, version: String) async throws {
        guard let client else { throw MailboxError.refused("No mailbox") }
        try await client.sendFirmware(zip, version: version)
    }

    /// Moves the mailbox to a new code. What is waiting under the old one is
    /// collected first, since the new code can't open it.
    func move(from old: String, to new: String) async throws {
        guard let address = controller?.settings.mailboxURL else { return }
        let before = MailboxClient(address: address, keys: MailboxKeys(code: old))
        if let folder = controller?.settings.destinationURL, let items = try? await before.list() {
            let store = HandoffStore(layout: RecordingLayout(folder: folder))
            for item in items {
                if let recording = try? await before.collect(item, into: store, keep: controller?.settings.keepInCloud ?? false) {
                    controller?.didReceive(recording)
                }
            }
        }
        try await MailboxClient(address: address, keys: MailboxKeys(code: new)).open(replacing: before.keys)
        opened = true
    }

    /// Deletes what was collected and left in the mailbox.
    func clearKept() {
        guard let client else { return }
        Task {
            do {
                let cleared = try await client.clear()
                Log.write("mailbox: deleted \(cleared) kept recordings")
                controller?.setMailbox(counts: try await client.count())
            } catch {
                controller?.setMailboxStatus((error as? MailboxError)?.text ?? error.localizedDescription, problem: true)
            }
        }
    }
}
