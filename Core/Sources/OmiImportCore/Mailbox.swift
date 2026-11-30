import Foundation

/// The mailbox: a small server the phone leaves encrypted recordings in and
/// the Mac collects them from, so the two never need to be on one network or
/// awake at the same time. `supabase/functions/mailbox` is the server.
///
/// Every request is one POST of JSON with a `do` field. The caller is let in
/// by `MailboxKeys.token`; the server never sees the key that opens what it
/// holds. The files themselves go straight to and from storage through
/// short-lived links the server hands out.
///
///     phone   put   → links to upload each part to
///             (uploads the parts)
///             sent  → the server checks the sizes and marks it ready
///     Mac     list  → what is ready
///             get   → links to download each part from
///             took  → the server deletes it, or keeps it and stops offering it
public struct MailboxClient {
    public let address: URL
    public let keys: MailboxKeys
    private let session: URLSession

    public init(address: URL, keys: MailboxKeys, session: URLSession = .shared) {
        self.address = address
        self.keys = keys
        self.session = session
    }

    // MARK: Requests

    private struct Refusal: Decodable { var error: String }

    private func call<Reply: Decodable>(_ body: [String: Any], _ type: Reply.Type) async throws -> Reply {
        var request = URLRequest(url: address)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(keys.token, forHTTPHeaderField: "x-mailbox-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MailboxError.unreachable(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let why = (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "The mailbox answered \(status)."
            switch status {
            case 401: throw MailboxError.wrongCode
            case 403: throw MailboxError.taken(why)
            case 400..<500: throw MailboxError.refused(why)
            default: throw MailboxError.unreachable(why)
            }
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw MailboxError.unreachable("The mailbox's answer couldn't be read.")
        }
    }

    private struct Opened: Decodable { var mailbox: String }
    private struct Put: Decodable { var have: Bool; var urls: [URL]? }
    private struct Listed: Decodable { var items: [MailboxItem] }
    private struct Got: Decodable { var urls: [URL] }
    private struct Cleared: Decodable { var cleared: Int }
    private struct Notes: Decodable {
        struct Note: Decodable { var name: String; var body: String }
        var notes: [Note]
        var now: String
    }
    private struct Anything: Decodable {}

    /// Makes the mailbox on first use, or finds it. With `replacing`, moves
    /// it from the old code to this one.
    public func open(replacing old: MailboxKeys? = nil) async throws {
        var body: [String: Any] = ["do": "open"]
        if let old { body["replaces"] = old.token }
        _ = try await call(body, Opened.self)
    }

    /// Where to upload an item's parts; nil when the mailbox has it already.
    public func put(id: UUID, bytes: Int, parts: Int) async throws -> [URL]? {
        let reply = try await call(["do": "put", "id": id.uuidString.lowercased(), "bytes": bytes, "parts": parts], Put.self)
        return reply.have ? nil : (reply.urls ?? [])
    }

    /// Every part is up. Throws `refused` when the mailbox counts otherwise.
    public func sent(id: UUID) async throws {
        _ = try await call(["do": "sent", "id": id.uuidString.lowercased()], Anything.self)
    }

    /// What is waiting to be collected, oldest first. With `kept`, also what
    /// was collected and left in the mailbox.
    public func list(kept: Bool = false) async throws -> [MailboxItem] {
        try await call(["do": "list", "kept": kept], Listed.self).items
    }

    public func links(for id: UUID) async throws -> [URL] {
        try await call(["do": "get", "id": id.uuidString.lowercased()], Got.self).urls
    }

    /// The item is safely somewhere else. Deleted here unless `keep`.
    public func took(id: UUID, keep: Bool) async throws {
        _ = try await call(["do": "took", "id": id.uuidString.lowercased(), "keep": keep], Anything.self)
    }

    /// Deletes what was collected and left here. Gives how many.
    public func clear() async throws -> Int {
        try await call(["do": "clear"], Cleared.self).cleared
    }

    public func count() async throws -> MailboxCounts {
        try await call(["do": "count"], MailboxCounts.self)
    }

    /// Deletes the mailbox and everything in it.
    public func close() async throws {
        _ = try await call(["do": "close"], Anything.self)
    }

    /// Leaves a small encrypted value for the other device under a name.
    public func leave<Value: Encodable>(_ value: Value, as name: String) async throws {
        _ = try await call(["do": "note", "name": name, "body": try Sealed.note(value, keys: keys)], Anything.self)
    }

    /// A note whose body is already sealed text, or empty to clear it
    /// (PendantNotes.swift: firmware parts).
    func leaveRaw(name: String, body: String) async throws {
        _ = try await call(["do": "note", "name": name, "body": body], Anything.self)
    }

    /// The notes left here, still encrypted, and the mailbox's clock for
    /// asking next time only for what changed since.
    public func notes(after: String? = nil) async throws -> (notes: [String: String], now: String) {
        var body: [String: Any] = ["do": "notes"]
        if let after { body["after"] = after }
        let reply = try await call(body, Notes.self)
        return (Dictionary(reply.notes.map { ($0.name, $0.body) }, uniquingKeysWith: { $1 }), reply.now)
    }

    /// One visit's worth: what is waiting, how much is in the mailbox, and
    /// the notes changed since `after` (the `now` of the visit before).
    public func sync(after: String? = nil) async throws -> MailboxVisit {
        var body: [String: Any] = ["do": "sync"]
        if let after { body["after"] = after }
        let reply = try await call(body, Synced.self)
        return MailboxVisit(items: reply.items, count: reply.count,
                            notes: Dictionary(reply.notes.map { ($0.name, $0.body) }, uniquingKeysWith: { $1 }), now: reply.now)
    }

    private struct Synced: Decodable {
        var items: [MailboxItem]
        var count: MailboxCounts
        var notes: [Notes.Note]
        var now: String
    }

    // MARK: Whole recordings

    /// Uploads one part to the link the mailbox gave for it.
    public func upload(_ part: URL, to link: URL) async throws {
        var request = URLRequest(url: link)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        let response: URLResponse
        do {
            (_, response) = try await session.upload(for: request, fromFile: part)
        } catch {
            throw MailboxError.unreachable(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw MailboxError.unreachable("An upload was answered \(status).") }
    }

    /// The phone's side, start to finish: encrypt, upload, confirm. The
    /// encrypted copy is made in `staging` and removed afterwards. On
    /// return the mailbox holds the whole recording.
    public func send(_ offer: HandoffOffer, audio: URL, staging: URL) async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let parts = try Sealed.seal(offer, audio: audio, keys: keys, into: staging)
        let bytes = parts.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? Int) ?? 0) }
        guard let links = try await put(id: offer.mailboxID, bytes: bytes, parts: parts.count) else { return }
        guard links.count == parts.count else { throw MailboxError.unreachable("The mailbox gave the wrong number of links.") }
        for (part, link) in zip(parts, links) { try await upload(part, to: link) }
        try await sent(id: offer.mailboxID)
    }

    /// The Mac's side: download, decrypt, check, file, and tell the mailbox.
    /// The mailbox is told only after the recording is on disk with its
    /// ledger line. `progress` is called with bytes so far and in all.
    public func collect(_ item: MailboxItem, into store: HandoffStore, keep: Bool,
                        progress: ((Int, Int) -> Void)? = nil) async throws -> Recording {
        let staging = try await store.staging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let links = try await links(for: item.id)
        var parts: [URL] = []
        var done = 0
        for (index, link) in links.enumerated() {
            let downloaded: URL, response: URLResponse
            do {
                (downloaded, response) = try await session.download(from: link)
            } catch {
                throw MailboxError.unreachable(error.localizedDescription)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw MailboxError.unreachable("A download was answered \(status).") }
            let part = staging.appendingPathComponent("\(index)")
            try FileManager.default.moveItem(at: downloaded, to: part)
            parts.append(part)
            done += ((try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int) ?? 0
            progress?(done, item.bytes)
        }
        let audio = staging.appendingPathComponent("audio.opus")
        let opened = try Sealed.open(parts, keys: keys, audio: audio)
        let recording = try await store.place(opened.offer, temporary: audio, digest: opened.digest)
        try await took(id: item.id, keep: keep)
        return recording
    }
}

public enum MailboxError: Error, Equatable {
    /// The mailbox doesn't know this pairing code.
    case wrongCode
    /// The project's mailbox was opened with another code.
    case taken(String)
    case refused(String)
    case unreachable(String)

    /// For showing to a person.
    public var text: String {
        switch self {
        case .wrongCode: return "The mailbox doesn't know this pairing code."
        case .taken(let why), .refused(let why): return why
        case .unreachable(let why): return "Couldn't reach the mailbox: \(why)"
        }
    }
}

public struct MailboxVisit {
    public var items: [MailboxItem]
    public var count: MailboxCounts
    /// By name, still encrypted.
    public var notes: [String: String]
    public var now: String

    /// One of the notes, opened; nil when it isn't there or can't be read.
    public func note<Value: Decodable>(_ name: String, as type: Value.Type, keys: MailboxKeys) -> Value? {
        notes[name].flatMap { try? Sealed.read(type, note: $0, keys: keys) }
    }
}

public struct MailboxItem: Codable, Equatable, Identifiable {
    public var id: UUID
    public var bytes: Int
    public var parts: Int
    /// ready, or taken: collected and left in the mailbox.
    public var state: String
}

public struct MailboxCounts: Codable, Equatable {
    public struct Count: Codable, Equatable {
        public var items: Int
        public var bytes: Int

        public init(items: Int, bytes: Int) {
            self.items = items
            self.bytes = bytes
        }
    }

    /// Whole and not yet collected.
    public var waiting: Count
    /// Collected and left there.
    public var kept: Count
    /// Being uploaded.
    public var sending: Count

    public init(waiting: Count, kept: Count, sending: Count) {
        self.waiting = waiting
        self.kept = kept
        self.sending = sending
    }
}

// MARK: - What the two devices tell each other

/// The mailbox also carries three small encrypted notes, so the Mac can show
/// the pendant and change its settings without ever talking to it.
public enum MailboxNote {
    /// Phone → Mac: the pendant as the phone last saw it.
    public static let pendant = "pendant"
    /// Mac → phone: settings to change on the pendant.
    public static let wishes = "wishes"
    /// Mac → phone: when the Mac last collected.
    public static let mac = "mac"
}

public struct PendantReport: Codable, Equatable {
    public var at: Date
    public var connected: Bool
    public var name: String?
    public var firmware: String?
    public var battery: Int?
    public var charging: Bool?
    /// Nil when the pendant's firmware can't be muted from outside.
    public var muted: Bool?
    /// The light, 0 to 100.
    public var brightness: Int?
    /// The microphone, 0 to 8.
    public var gain: Int?
    /// One tap on the pendant mutes and unmutes.
    public var tapMutes: Bool
    /// When audio last came off the pendant.
    public var lastAudio: Date?
    /// Recordings on the phone that the mailbox doesn't have yet.
    public var onPhone: Int
    public var oldestOnPhone: Date?
    /// The `at` of the last wishes the phone carried out.
    public var appliedWishes: Date?

    // Everything below is optional, so a note from an older phone still reads.

    /// The pendant's ring when last asked, in records of 444 bytes (about
    /// 0.091 s of audio each, `CopiedTally.secondsPerRecord`): not yet copied,
    /// how many it holds, written since it was made, overwritten before they
    /// were copied.
    public var ringUnread: Int?
    public var ringCapacity: Int?
    public var ringWritten: Int?
    public var ringDropped: Int?
    /// From the pendant's device information: "Omi CV1", "5.0", and its
    /// serial when the firmware gives one.
    public var model: String?
    public var hardwareRevision: String?
    public var serial: String?
    /// What came off the pendant today, by the phone's calendar.
    public var copiedToday: CopiedToday?
    /// The newest official firmware the official app would offer this pendant.
    public var latestFirmware: String?
    /// A custom firmware file the phone holds, ready to install: its version.
    public var customFirmware: String?
    /// The last firmware update: "updating 42%", "updated to 3.0.24", or why it stopped.
    public var firmwareStatus: String?
    /// The phone copies from the pendant by itself; off, only when asked.
    public var autoSync: Bool?
    /// The mute is the phone's (firmware with no mute of its own): it holds
    /// only while the phone is connected.
    public var muteOnPhone: Bool?

    public init(at: Date = Date(), connected: Bool = false, name: String? = nil, firmware: String? = nil,
                battery: Int? = nil, charging: Bool? = nil, muted: Bool? = nil, brightness: Int? = nil,
                gain: Int? = nil, tapMutes: Bool = false, lastAudio: Date? = nil, onPhone: Int = 0,
                oldestOnPhone: Date? = nil, appliedWishes: Date? = nil,
                ringUnread: Int? = nil, ringCapacity: Int? = nil, ringWritten: Int? = nil, ringDropped: Int? = nil,
                model: String? = nil, hardwareRevision: String? = nil, serial: String? = nil,
                copiedToday: CopiedToday? = nil, latestFirmware: String? = nil, customFirmware: String? = nil,
                firmwareStatus: String? = nil, autoSync: Bool? = nil, muteOnPhone: Bool? = nil) {
        self.ringUnread = ringUnread
        self.ringCapacity = ringCapacity
        self.ringWritten = ringWritten
        self.ringDropped = ringDropped
        self.model = model
        self.hardwareRevision = hardwareRevision
        self.serial = serial
        self.copiedToday = copiedToday
        self.latestFirmware = latestFirmware
        self.customFirmware = customFirmware
        self.firmwareStatus = firmwareStatus
        self.autoSync = autoSync
        self.muteOnPhone = muteOnPhone
        self.at = at
        self.connected = connected
        self.name = name
        self.firmware = firmware
        self.battery = battery
        self.charging = charging
        self.muted = muted
        self.brightness = brightness
        self.gain = gain
        self.tapMutes = tapMutes
        self.lastAudio = lastAudio
        self.onPhone = onPhone
        self.oldestOnPhone = oldestOnPhone
        self.appliedWishes = appliedWishes
    }
}

/// Settings the Mac wants on the pendant. Only what is set is changed.
public struct PendantWishes: Codable, Equatable {
    public var at: Date
    public var muted: Bool?
    public var brightness: Int?
    public var gain: Int?
    public var tapMutes: Bool?
    /// A firmware version to install: the latest official one, or the custom
    /// file sent with `MailboxClient.sendFirmware`. The phone copies what the
    /// pendant holds first, and refuses below half a battery.
    public var firmwareUpdate: String?
    /// Clear the pendant's storage; when it was asked. Done once, after any
    /// copy under way has finished.
    public var clearStorage: Date?
    /// Copy from the pendant by itself; off, only when asked.
    public var autoSync: Bool?

    public init(at: Date = Date(), muted: Bool? = nil, brightness: Int? = nil, gain: Int? = nil, tapMutes: Bool? = nil,
                firmwareUpdate: String? = nil, clearStorage: Date? = nil, autoSync: Bool? = nil) {
        self.at = at
        self.muted = muted
        self.brightness = brightness
        self.gain = gain
        self.tapMutes = tapMutes
        self.firmwareUpdate = firmwareUpdate
        self.clearStorage = clearStorage
        self.autoSync = autoSync
    }
}

public struct MacReport: Codable, Equatable {
    public var at: Date
    public var lastArrival: Date?

    public init(at: Date = Date(), lastArrival: Date? = nil) {
        self.at = at
        self.lastArrival = lastArrival
    }
}
