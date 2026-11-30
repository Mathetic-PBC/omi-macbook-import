import Foundation

/// Copies every unread record off the pendant into a journal, a window at a
/// time, telling the pendant to free each window only once it is on disk.
///
///     INFO → [ADVANCE to what is already saved] → READ window → DATA… → DONE
///          → save and sync → ADVANCE → INFO → … until read_seq == write_seq
///
/// Firmware 3.0.24 and later frees a record only when told (ADVANCE with the
/// ring's id). Earlier firmware (3.0.20–3.0.23) frees records itself as it
/// sends them, so for it the ADVANCE is a formality and a transfer cut short
/// loses what was in flight; nothing can be done about that from here.
///
/// Not thread-safe: call everything on one queue.
public final class DrainSession {
    public enum Event: Equatable {
        case info(RingInfo)
        /// Records copied so far this session, and how many there were to copy.
        case progress(done: Int, total: Int)
        /// A window is on disk: how many records, how long it took from the
        /// READ to the DONE, and how many were thrown out as damaged.
        case saved(records: Int, seconds: TimeInterval, rejected: Int)
        /// Every record is copied: the pendant has nothing unread.
        case caughtUp(copied: Int)
        case failed(String)
        /// Something worth a line in the log: a reply that wasn't expected.
        case note(String)
    }

    private enum Phase: Equatable {
        case idle
        case awaitingInfo
        case awaitingBegin(start: UInt64)
        case reading(start: UInt64)
        case awaitingAdvance
        case finished

        var name: String {
            switch self {
            case .idle: "idle"
            case .awaitingInfo: "waiting for INFO"
            case .awaitingBegin: "waiting for READ_BEGIN"
            case .reading: "reading"
            case .awaitingAdvance: "waiting for the ADVANCE's ACK"
            case .finished: "finished"
            }
        }
    }

    /// The official app reads 2700 records (about 1.2 MB) at a time.
    public static let window: UInt32 = 2700

    private let send: (Data) -> Void
    private let journalFor: (RingInfo) -> RecordJournal
    private let orphanJournal: (() -> RecordJournal)?
    /// DATA that arrived outside a READ of ours: the rest of a transfer an
    /// earlier run started (the app was killed or restarted mid-copy). On
    /// 3.0.21 the pendant has already freed those records, so this is the
    /// only copy.
    private var orphan = Data()
    /// Where a transfer we didn't start ended (its DONE's next): records
    /// below this were in the orphaned DATA, so they aren't read again.
    private var orphanNext: UInt64?
    private let events: (Event) -> Void
    private let window: UInt32

    private var phase: Phase = .idle
    private var journal: RecordJournal?
    private var info: RingInfo?
    private var buffer = Data()
    private var pending: [PendantRecord] = []
    private var total = 0
    private var copied = 0
    private var emptyWindows = 0
    private var readAt = Date()
    private var refusals = 0
    private var notes = 0
    /// Records of the current window that have arrived, saved or not.
    private var received = 0
    /// Of those, damaged ones set aside so far.
    private var windowRejected = 0
    /// On firmware that frees records as it sends them, a window is put on
    /// disk this often (in records, ~6 s of audio) while it arrives, so an
    /// app killed mid-window loses seconds rather than the whole window.
    public static let flushEvery = 64
    public private(set) var lastActivity = Date()
    /// What the pendant last said it holds.
    public var latest: RingInfo? { info }

    public init(window: UInt32 = DrainSession.window,
                send: @escaping (Data) -> Void,
                journalFor: @escaping (RingInfo) -> RecordJournal,
                orphanJournal: (() -> RecordJournal)? = nil,
                events: @escaping (Event) -> Void) {
        self.window = window
        self.send = send
        self.journalFor = journalFor
        self.orphanJournal = orphanJournal
        self.events = events
    }

    public var isFinished: Bool { phase == .finished }

    /// Begins. The storage characteristic's notifications must already be on:
    /// the pendant drops replies it can't notify.
    public func start() {
        askForInfo()
    }

    private func askForInfo() {
        phase = .awaitingInfo
        lastActivity = Date()
        send(StorageCommand.info())
    }

    private func finish(_ event: Event) {
        keepOrphans()
        phase = .finished
        events(event)
    }

    /// Saves orphaned DATA as records. Notifications don't line up with
    /// records and the first one seen may start mid-record, so the alignment
    /// is found by trying every offset and keeping the one that yields the
    /// most sound records; anything else is set aside.
    private func keepOrphans() {
        guard !orphan.isEmpty, let orphanJournal else { orphan = Data(); return }
        let bytes = orphan
        orphan = Data()
        let size = PendantRecord.size
        guard bytes.count >= size else { return }
        func records(at offset: Int) -> [PendantRecord] {
            stride(from: offset, through: bytes.count - size, by: size).map {
                PendantRecord(seq: 0, bytes: bytes.subdata(in: $0..<($0 + size)))
            }
        }
        var best = (offset: 0, sound: -1)
        for offset in 0..<size {
            let sound = records(at: offset).filter { $0.isSound() }.count
            if sound > best.sound { best = (offset, sound) }
        }
        let journal = orphanJournal()
        let first = journal.nextSeq ?? 0
        let found = records(at: best.offset).enumerated().map {
            PendantRecord(seq: first + UInt64($0.offset), bytes: $0.element.bytes)
        }
        let sound = found.filter { $0.isSound() }
        journal.reject(found.filter { !$0.frames.isEmpty && !$0.isSound() })
        try? journal.append(sound)
        if let last = found.last { try? journal.markHandled(through: last.seq) }
        events(.note("kept \(sound.count) records sent outside a READ (\(bytes.count) bytes, offset \(best.offset))"))
    }

    public func received(_ data: Data) {
        guard phase != .finished else { return }
        let reply = StorageReply.parse(data)
        // Only a reply that moves things on counts as the pendant answering;
        // a stream of anything else must not hold off the timeout.
        switch (phase, reply) {
        case (.awaitingInfo, .info), (.awaitingBegin, .readBegin), (.awaitingBegin, .ack),
             (.reading, .data), (.reading, .done), (.awaitingAdvance, .ack):
            lastActivity = Date()
        default:
            if case .done(_, let next) = reply, orphanJournal != nil {
                orphanNext = max(orphanNext ?? 0, next)
            }
            if case .data(let bytes) = reply, orphanJournal != nil {
                if orphan.count < 4 * 1024 * 1024 { orphan.append(bytes) }
                lastActivity = Date() // the pendant is busy sending; let it finish
            } else if notes < 12 {
                notes += 1
                events(.note("unexpected \(reply.kind) while \(phase.name)"))
            }
        }
        switch (phase, reply) {
        case (.awaitingInfo, .info(let info)):
            handle(info)

        case (.awaitingInfo, .ack):
            // The pendant answers some commands twice, and an ACK can arrive
            // after the reply it belongs to (3.0.21 does this after a READ and
            // an ADVANCE). The official app ignores ACKs it isn't waiting for;
            // so does this. If INFO never comes, the timeout says so.
            break

        case (.awaitingBegin, .readBegin(let start, _)):
            keepOrphans()
            buffer = Data()
            pending = []
            received = 0
            windowRejected = 0
            readAt = Date()
            refusals = 0
            phase = .reading(start: start)

        case (.awaitingBegin, .ack(0)):
            // A late ACK for an earlier command, not an answer to the READ.
            break

        case (.awaitingBegin, .ack(let status)):
            // 9: a transfer is already running (one left over from before,
            // e.g. by an app that was killed mid-copy); 10: the start is no
            // longer in the ring. Either way, start over, a few times.
            refusals += 1
            guard refusals <= 6 else {
                finish(.failed("The pendant refused to send its storage (code \(status), \(refusals) times)."))
                return
            }
            if status == StorageReply.notReady { send(StorageCommand.stop()) }
            askForInfo()

        case (.reading(let start), .data(let bytes)):
            buffer.append(bytes)
            let whole = buffer.count / PendantRecord.size
            if whole > 0 {
                for index in 0..<whole {
                    let range = (index * PendantRecord.size)..<((index + 1) * PendantRecord.size)
                    pending.append(PendantRecord(seq: start + UInt64(received), bytes: buffer.subdata(in: range)))
                    received += 1
                }
                buffer.removeSubrange(0..<(whole * PendantRecord.size))
                // Firmware that frees records as it sends them keeps no copy:
                // what is only in memory here is the only copy anywhere.
                if info?.freesOnConfirmation != true, pending.count >= Self.flushEvery {
                    do {
                        try store(pending)
                        pending = []
                    } catch {
                        finish(.failed("Couldn't save what the pendant sent: \(error.localizedDescription)"))
                        return
                    }
                }
                events(.progress(done: copied + received, total: max(total, copied + received)))
            }

        case (.reading(let start), .done(_, let next)):
            // The pendant says how far it got. If that isn't what arrived, a
            // notification went missing and the records after it are out of
            // step. Firmware that waits for confirmation still has them, so
            // the window is read again; older firmware has freed them, and
            // what did arrive whole is kept.
            let arrived = start + UInt64(received)
            if (next != arrived || !buffer.isEmpty), info?.freesOnConfirmation == true {
                pending = []
                received = 0
                buffer = Data()
                emptyWindows += 1
                askForInfo()
            } else {
                saveWindow(start: start)
            }

        case (.awaitingAdvance, .ack):
            // 0: done. 10 on older firmware: it had freed them already.
            // 11: the ring was wiped meanwhile; INFO shows the new one.
            askForInfo()

        case (_, .liveMark), (_, .unknown):
            break

        default:
            break
        }
    }

    private func handle(_ info: RingInfo) {
        let first = self.info == nil
        self.info = info
        let journal = journal ?? journalFor(info)
        self.journal = journal
        if first {
            total = Int(info.unread)
            events(.info(info))
        }
        // Records already saved by an earlier run that the pendant was never
        // told about (the app stopped between saving and the ADVANCE).
        if info.freesOnConfirmation, let ring = info.ringID, let next = journal.nextSeq,
           next > info.readSeq, next <= info.writeSeq {
            phase = .awaitingAdvance
            send(StorageCommand.advance(ring: ring, to: next))
            return
        }
        guard info.unread > 0 else {
            finish(.caughtUp(copied: copied))
            return
        }
        guard emptyWindows < 3 else {
            finish(.failed("The pendant says it has audio but sent none. It will be tried again."))
            return
        }
        total = max(total, copied + Int(info.unread))
        // The pendant's INFO can lag a transfer it was still finishing for an
        // earlier run; what that transfer sent is already kept.
        let start = min(max(info.readSeq, orphanNext ?? 0), info.writeSeq)
        guard start < info.writeSeq else {
            finish(.caughtUp(copied: copied))
            return
        }
        let count = UInt32(min(UInt64(window), info.writeSeq - start))
        phase = .awaitingBegin(start: start)
        send(StorageCommand.read(from: start, count: count))
    }

    /// Puts records on disk. Records with no audio aren't kept, but count as
    /// handled. Damaged ones (frames that aren't the pendant's Opus, or a time
    /// that can't be) are set aside, not made into recordings. Anything below
    /// orphanNext is already in the orphan journal.
    private func store(_ records: [PendantRecord]) throws {
        guard let journal, let last = records.last else { return }
        let fresh = records.filter { $0.seq >= (orphanNext ?? 0) }
        let audible = fresh.filter { !$0.frames.isEmpty }
        let sound = audible.filter { $0.isSound() }
        if sound.count < audible.count {
            windowRejected += audible.count - sound.count
            journal.reject(audible.filter { !$0.isSound() })
        }
        try journal.append(sound)
        try journal.markHandled(through: last.seq)
    }

    /// Puts the rest of the window on disk, then lets the pendant free it.
    private func saveWindow(start: UInt64) {
        let records = pending
        let count = received
        pending = []
        received = 0
        buffer = Data()
        guard journal != nil, let info else { return }
        do {
            try store(records)
        } catch {
            finish(.failed("Couldn't save what the pendant sent: \(error.localizedDescription)"))
            return
        }
        events(.saved(records: count, seconds: Date().timeIntervalSince(readAt), rejected: windowRejected))
        windowRejected = 0
        copied += count
        emptyWindows = count == 0 ? emptyWindows + 1 : 0
        let next = start + UInt64(count)
        guard count > 0 else {
            askForInfo()
            return
        }
        phase = .awaitingAdvance
        if let ring = info.ringID {
            send(StorageCommand.advance(ring: ring, to: next))
        } else {
            send(StorageCommand.advance(to: next))
        }
    }

    /// Called when nothing has come back for a while (the app's timer: 5 s
    /// for a reply, 15 s between DATA notifications).
    public func timedOut() {
        switch phase {
        case .reading(let start):
            // Keep what arrived; tell the pendant to stop; carry on from there.
            send(StorageCommand.stop())
            saveWindow(start: start)
        case .awaitingAdvance:
            // The pendant commits an ADVANCE before it answers; INFO shows
            // whether this one took.
            askForInfo()
        case .awaitingInfo, .awaitingBegin:
            finish(.failed("The pendant stopped answering."))
        case .idle, .finished:
            break
        }
    }

    /// The connection dropped. What is in the journal stays; a window that
    /// was still arriving is saved as far as it got.
    public func connectionLost() {
        keepOrphans()
        if case .reading = phase, !pending.isEmpty { try? store(pending) }
        pending = []
        received = 0
        phase = .finished
    }

    /// How long the current wait may last before `timedOut()`.
    public var patience: TimeInterval {
        if case .reading = phase { return 15 }
        return 5
    }
}
