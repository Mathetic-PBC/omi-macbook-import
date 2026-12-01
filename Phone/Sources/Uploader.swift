import Foundation
import OmiImportCore
import UIKit

/// Leaves finished recordings in the mailbox for the Mac.
///
/// One recording at a time: encrypt it into parts, ask the mailbox where to
/// put them, upload each, and have the mailbox confirm it has the whole
/// thing. Only then is the phone's copy deleted. Anything short of that
/// leaves the recording where it was, to be tried again.
///
/// Each part goes up straight away, while the app is awake, which with a
/// pendant connected is every few seconds. Only a part that fails is also
/// handed to iOS (a background session), which can carry on with it while
/// the app is suspended. Nothing waits on that: iOS starts a transfer asked
/// for in the background when it sees fit, and on 1 Dec one waited 2 h 10 min,
/// past its link's 2-hour life (400), with every other recording held behind
/// it. The next try asks for fresh links and goes straight up again.
final class Uploader: NSObject {
    static let sessionID = "com.mathetic.OmiRelay.uploads"

    private weak var relay: Relay?
    private let layout: RecordingLayout
    private let lock = NSLock()
    private var session: URLSession!
    private var link: PairingLink?
    private var running = false
    private var again = false
    /// For parts sent while the app is awake: no waiting for connectivity,
    /// no deferring.
    private let direct: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
    /// What iOS wants called once it has delivered a batch of upload results.
    /// Main queue only. The session can finish delivering before the app
    /// delegate hands this over (the app's start creates the session first),
    /// so that is remembered and the handler called as soon as it comes.
    var whenEventsDelivered: (() -> Void)? {
        didSet {
            guard eventsDelivered, let handler = whenEventsDelivered else { return }
            eventsDelivered = false
            whenEventsDelivered = nil
            handler()
        }
    }
    private var eventsDelivered = false

    /// Where recordings are encrypted before they go.
    private var outbox: URL { layout.stateFolder.appendingPathComponent("outbox", isDirectory: true) }

    init(relay: Relay, layout: RecordingLayout) {
        self.relay = relay
        self.layout = layout
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    private struct Staged: Codable {
        var id: UUID
        var bytes: Int
        var parts: Int
    }

    func configure(link: PairingLink?) {
        lock.lock()
        let changed = self.link != link
        self.link = link
        lock.unlock()
        if changed {
            // Sealed with the old code: no use to anyone now.
            try? FileManager.default.removeItem(at: outbox)
            session.getAllTasks { $0.forEach { $0.cancel() } }
        }
        kick()
    }

    var client: MailboxClient? {
        lock.lock()
        defer { lock.unlock() }
        return link.map { MailboxClient(address: $0.mailbox, keys: MailboxKeys(code: $0.code)) }
    }

    /// Recordings whose audio is still on the phone, oldest first.
    private func waiting() -> [Recording] {
        Ledger.load(from: layout.ledgerURL).recordings
            .filter { FileManager.default.fileExists(atPath: layout.folder.appendingPathComponent($0.file).path) }
            .sorted { $0.start < $1.start }
    }

    /// Send what is waiting, unless that is already under way.
    func kick() {
        lock.lock()
        if running {
            again = true
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            // Encrypting, the uploads and the requests around them take a few
            // seconds; asked for, iOS lets them finish when the phone locks.
            let time = BackgroundTime("send")
            await pump()
            time.end()
            if finished() { kick() }
        }
    }

    /// Marks the run over; true if another was asked for meanwhile.
    private func finished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        running = false
        let more = again
        again = false
        return more
    }

    private func tell(_ text: String, problem: Bool = false) {
        Task { @MainActor [weak relay] in relay?.setMailboxStatus(text, problem: problem) }
    }

    private func pump() async {
        guard let client else { return }
        var failures = 0
        while let recording = waiting().first, failures < 3 {
            do {
                tell("Sending \(RecordingLayout.length(recording.seconds)) from \(recording.start.formatted(date: .omitted, time: .shortened))")
                try await send(recording, with: client)
                Log.write("in the mailbox: \(recording.file)")
                let manager = FileManager.default
                try? manager.removeItem(at: layout.folder.appendingPathComponent(recording.file))
                try? manager.removeItem(at: layout.noteURL(for: recording.file))
                await MainActor.run { [weak relay] in relay?.didSend() }
                failures = 0
            } catch let error as MailboxError {
                Log.write("mailbox: \(error)")
                switch error {
                case .wrongCode:
                    tell("The mailbox doesn't know this code. Scan the Mac's code again.", problem: true)
                    return
                case .unreachable:
                    tell("\(waiting().count) waiting for a connection")
                    return
                case .refused, .taken:
                    // What is staged doesn't match what the mailbox expects: start it over.
                    try? FileManager.default.removeItem(at: outbox)
                    failures += 1
                }
            } catch {
                Log.write("couldn't send \(recording.file): \(error)")
                try? FileManager.default.removeItem(at: outbox)
                failures += 1
            }
        }
        if waiting().isEmpty { tell("Everything is in the mailbox") }
    }

    private func send(_ recording: Recording, with client: MailboxClient) async throws {
        let offer = try HandoffOffer(recording, in: layout.folder)
        let id = offer.mailboxID
        let folder = outbox.appendingPathComponent(id.uuidString, isDirectory: true)
        let metaURL = folder.appendingPathComponent("meta.json")
        var staged = (try? Data(contentsOf: metaURL)).flatMap { try? JSONDecoder().decode(Staged.self, from: $0) }
        if staged == nil {
            // Anything else staged belongs to a recording since deleted.
            try? FileManager.default.removeItem(at: outbox)
            let parts = try Sealed.seal(offer, audio: layout.folder.appendingPathComponent(recording.file), keys: client.keys, into: folder)
            let bytes = parts.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? Int) ?? 0) }
            let made = Staged(id: id, bytes: bytes, parts: parts.count)
            try JSONEncoder().encode(made).write(to: metaURL, options: .atomic)
            staged = made
        }
        guard let staged else { return }

        guard let links = try await client.put(id: id, bytes: staged.bytes, parts: staged.parts) else {
            // The mailbox has it already.
            try? FileManager.default.removeItem(at: folder)
            return
        }
        guard links.count == staged.parts else { throw MailboxError.refused("The mailbox gave the wrong number of links.") }

        // A part's file is deleted when its upload succeeds, so the files
        // left are the parts still to go.
        let inFlight = Set(await session.allTasks.filter { $0.state == .running }.compactMap(\.taskDescription))
        let delivered = await withTaskGroup(of: Bool.self) { group -> Bool in
            for index in 0..<staged.parts {
                let part = folder.appendingPathComponent("\(index)")
                guard FileManager.default.fileExists(atPath: part.path) else { continue }
                let name = "\(id.uuidString)/\(index)"
                group.addTask { [self] in
                    var request = URLRequest(url: links[index])
                    request.httpMethod = "PUT"
                    request.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
                    // Cellular too: overnight, away from Wi-Fi, is when it matters.
                    request.allowsCellularAccess = true
                    do {
                        let (_, response) = try await direct.upload(for: request, fromFile: part)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if (200..<300).contains(status) {
                            try? FileManager.default.removeItem(at: part)
                            // A slower copy of it handed to iOS earlier is no longer wanted.
                            for task in await session.allTasks where task.taskDescription == name { task.cancel() }
                            return true
                        }
                        Log.write("upload \(name): answered \(status)")
                    } catch {
                        Log.write("upload \(name): \(Self.describe(error))")
                    }
                    if !inFlight.contains(name) {
                        let task = session.uploadTask(with: request, fromFile: part)
                        task.taskDescription = name
                        task.resume()
                    }
                    return false
                }
            }
            return await group.allSatisfy { $0 }
        }
        guard delivered else { throw MailboxError.unreachable("An upload didn't finish.") }
        try await client.sent(id: id)
        try? FileManager.default.removeItem(at: folder)
    }
}

extension Uploader: URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let name = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if error == nil && (200..<300).contains(status) {
            try? FileManager.default.removeItem(at: outbox.appendingPathComponent(name))
        } else if (error as? URLError)?.code != .cancelled {
            Log.write("upload \(name), in the background: \(error.map(Self.describe) ?? "answered \(status)")")
        }
        // Delivered or not, the next step is the same: try what is left.
        kick()
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code) \(error.localizedDescription)"
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            if let handler = self.whenEventsDelivered {
                self.whenEventsDelivered = nil
                handler()
            } else {
                self.eventsDelivered = true
            }
        }
    }
}
