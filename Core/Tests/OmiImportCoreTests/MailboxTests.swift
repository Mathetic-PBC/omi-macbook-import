import XCTest
@testable import OmiImportCore

/// A phone leaving recordings in the mailbox and a Mac collecting them.
final class MailboxTests: XCTestCase {
    var mac: URL!
    var phone: URL!
    var layout: RecordingLayout!
    let code = "0123456789ABCDEFGHJK"
    let start = Date(timeIntervalSince1970: 1_795_000_000.25) // 2026-11-18 11:06:40 UTC

    override func setUpWithError() throws {
        FakeMailbox.reset()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omi-mailbox-\(UUID().uuidString)")
        mac = root.appendingPathComponent("mac")
        phone = root.appendingPathComponent("phone")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: phone, withIntermediateDirectories: true)
        layout = RecordingLayout(folder: mac, timeZone: TimeZone(identifier: "UTC")!)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: mac.deletingLastPathComponent())
    }

    func client(_ code: String? = nil) -> MailboxClient {
        MailboxClient(address: FakeMailbox.address, keys: MailboxKeys(code: code ?? self.code), session: FakeMailbox.session)
    }

    /// A recording on the phone: random bytes standing in for audio.
    func recording(_ name: String = "a", bytes: Int = 300_000, at offset: TimeInterval = 0) throws -> (HandoffOffer, URL) {
        let url = phone.appendingPathComponent("\(name).opus")
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        try data.write(to: url)
        let offer = HandoffOffer(start: start.addingTimeInterval(offset), seconds: 75, bytes: bytes,
                                 sha256: try FileDigest.sha256(of: url), device: "Omi", firmware: "3.0.21",
                                 clockNote: "set 12 s late")
        return (offer, url)
    }

    func send(_ pair: (HandoffOffer, URL), with client: MailboxClient? = nil) async throws {
        try await (client ?? self.client()).send(pair.0, audio: pair.1, staging: phone.appendingPathComponent("staging-\(UUID().uuidString)"))
    }

    func testARecordingGoesFromPhoneToMacWhole() async throws {
        let box = client()
        try await box.open()
        let pair = try recording()
        try await send(pair)

        let waiting = try await box.list()
        XCTAssertEqual(waiting.count, 1)
        let counts = try await box.count()
        XCTAssertEqual(counts.waiting.items, 1)

        let store = HandoffStore(layout: layout)
        var progress: [Int] = []
        let kept = try await box.collect(waiting[0], into: store, keep: false) { done, _ in progress.append(done) }

        XCTAssertEqual(kept.file, "2026-11-18/2026-11-18 11-06-40.opus")
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent(kept.file)), try Data(contentsOf: pair.1))
        XCTAssertEqual(kept.seconds, 75)
        XCTAssertEqual(kept.device, "Omi")
        XCTAssertEqual(kept.firmware, "3.0.21")
        XCTAssertEqual(kept.clockNote, "set 12 s late")
        XCTAssertEqual(kept.digest, pair.0.sha256)
        // The ledger keeps times to the second.
        XCTAssertEqual(Ledger.load(from: layout.ledgerURL).recordings.first?.start.timeIntervalSince1970 ?? 0,
                       start.timeIntervalSince1970, accuracy: 1)
        let note = try String(contentsOf: layout.noteURL(for: kept.file), encoding: .utf8)
        XCTAssertTrue(note.contains("- Started: 2026-11-18 11:06:40 +00:00"), note)
        XCTAssertTrue(note.contains("- Length: 1 min 15 s"), note)
        XCTAssertFalse(progress.isEmpty)

        // Collected, so gone from the mailbox, and nothing left in the way.
        let after = try await box.list(kept: true)
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(FakeMailbox.storedObjects, 0)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: layout.incomingFolder.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
    }

    func testTheMailboxSeesNothingReadable() async throws {
        let box = client()
        try await box.open()
        let url = phone.appendingPathComponent("plain.opus")
        let text = Data(String(repeating: "the quick brown fox ", count: 5000).utf8)
        try text.write(to: url)
        let offer = HandoffOffer(start: start, seconds: 5, bytes: text.count, sha256: try FileDigest.sha256(of: url), device: "Mara's Omi")
        try await send((offer, url))
        for stored in FakeMailbox.storedBytes {
            XCTAssertNil(stored.range(of: Data("quick brown".utf8)))
            XCTAssertNil(stored.range(of: Data("Mara".utf8)))
        }
    }

    func testKeptInTheMailboxWhenAsked() async throws {
        let box = client()
        try await box.open()
        try await send(try recording())
        let store = HandoffStore(layout: layout)
        let waiting = try await box.list()
        _ = try await box.collect(waiting[0], into: store, keep: true)

        let again = try await box.list()
        XCTAssertTrue(again.isEmpty, "a kept item is not offered again")
        let kept = try await box.list(kept: true)
        XCTAssertEqual(kept.map(\.state), ["taken"])
        XCTAssertGreaterThan(FakeMailbox.storedObjects, 0)

        let cleared = try await box.clear()
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(FakeMailbox.storedObjects, 0)
    }

    func testSentTwiceKeptOnce() async throws {
        let box = client()
        try await box.open()
        let pair = try recording()
        try await send(pair)
        try await send(pair)
        let waiting = try await box.list()
        XCTAssertEqual(waiting.count, 1)

        let store = HandoffStore(layout: layout)
        _ = try await box.collect(waiting[0], into: store, keep: false)
        // The phone lost track and sends it again after the Mac took it.
        try await send(pair)
        let second = try await box.list()
        XCTAssertEqual(second.count, 1)
        let same = try await box.collect(second[0], into: store, keep: false)
        XCTAssertEqual(same.file, "2026-11-18/2026-11-18 11-06-40.opus")
        XCTAssertEqual(Ledger.load(from: layout.ledgerURL).recordings.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac.appendingPathComponent("2026-11-18").path).sorted(),
                       ["2026-11-18 11-06-40.md", "2026-11-18 11-06-40.opus"])
    }

    func testDeletedOnTheMacStaysDeleted() async throws {
        let box = client()
        try await box.open()
        let pair = try recording()
        try await send(pair)
        let store = HandoffStore(layout: layout)
        let first = try await box.list()
        let kept = try await box.collect(first[0], into: store, keep: false)
        try FileManager.default.removeItem(at: mac.appendingPathComponent(kept.file))

        try await send(pair)
        let second = try await box.list()
        _ = try await box.collect(second[0], into: store, keep: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.appendingPathComponent(kept.file).path))
    }

    func testTwoInOneSecondGetTwoNames() async throws {
        let box = client()
        try await box.open()
        try await send(try recording("a"))
        try await send(try recording("b", at: 0.4))
        let store = HandoffStore(layout: layout)
        var files: [String] = []
        for item in try await box.list() { files.append(try await box.collect(item, into: store, keep: false).file) }
        XCTAssertEqual(files.sorted(), ["2026-11-18/2026-11-18 11-06-40 2.opus", "2026-11-18/2026-11-18 11-06-40.opus"])
    }

    func testAnotherCodeIsTurnedAway() async throws {
        try await client().open()
        try await send(try recording())
        let stranger = client("ZZZZZZZZZZZZZZZZZZZZ")
        do {
            _ = try await stranger.list()
            XCTFail("a stranger listed the mailbox")
        } catch let error as MailboxError {
            XCTAssertEqual(error, .wrongCode)
        }
        do {
            try await stranger.open()
            XCTFail("a stranger opened a second mailbox")
        } catch let error as MailboxError {
            guard case .taken = error else { return XCTFail("\(error)") }
        }
    }

    func testANewCodeTakesOverFromTheOld() async throws {
        let old = client()
        try await old.open()
        let new = client("ABCDEFGHJKMNPQRSTVWX")
        try await new.open(replacing: old.keys)
        _ = try await new.list()
        do {
            _ = try await old.list()
            XCTFail("the old code still works")
        } catch let error as MailboxError {
            XCTAssertEqual(error, .wrongCode)
        }
    }

    func testDamagedInTheMailboxIsRefusedAndLeftThere() async throws {
        let box = client()
        try await box.open()
        try await send(try recording())
        FakeMailbox.spoil = { _, data in
            var data = data
            data[data.count / 2] ^= 0x01
            return data
        }
        let store = HandoffStore(layout: layout)
        let waiting = try await box.list()
        do {
            _ = try await box.collect(waiting[0], into: store, keep: false)
            XCTFail("a damaged recording was kept")
        } catch let error as SealedError {
            XCTAssertEqual(error, .damaged)
        }
        XCTAssertTrue(Ledger.load(from: layout.ledgerURL).recordings.isEmpty)
        let still = try await box.list()
        XCTAssertEqual(still.count, 1, "the mailbox keeps what the Mac couldn't take")
    }

    func testNotesCrossEncrypted() async throws {
        let box = client()
        try await box.open()
        let report = PendantReport(at: start, connected: true, name: "Omi", firmware: "3.0.24", battery: 82,
                                   muted: false, brightness: 40, gain: 6, tapMutes: true, onPhone: 2)
        try await box.leave(report, as: MailboxNote.pendant)
        try await box.leave(PendantWishes(at: start, muted: true), as: MailboxNote.wishes)

        let visit = try await box.sync()
        XCTAssertEqual(visit.note(MailboxNote.pendant, as: PendantReport.self, keys: box.keys), report)
        XCTAssertEqual(visit.count.waiting.items, 0)
        XCTAssertNil(visit.note(MailboxNote.mac, as: MacReport.self, keys: box.keys))

        let (notes, _) = try await box.notes()
        XCTAssertFalse(notes[MailboxNote.pendant]!.contains("Omi"))
        XCTAssertEqual(try Sealed.read(PendantReport.self, note: notes[MailboxNote.pendant]!, keys: box.keys), report)
        XCTAssertEqual(try Sealed.read(PendantWishes.self, note: notes[MailboxNote.wishes]!, keys: box.keys).muted, true)
        XCTAssertThrowsError(try Sealed.read(PendantReport.self, note: notes[MailboxNote.pendant]!, keys: MailboxKeys(code: "ZZZZZZZZZZZZZZZZZZZZ")))
    }

    func testClosingEmptiesIt() async throws {
        let box = client()
        try await box.open()
        try await send(try recording())
        try await box.close()
        XCTAssertEqual(FakeMailbox.storedObjects, 0)
        try await client("ABCDEFGHJKMNPQRSTVWX").open()
    }

    func testPairingLink() {
        let link = PairingLink(mailbox: URL(string: "https://abc.supabase.co/functions/v1/mailbox")!, code: code)
        XCTAssertEqual(link.text, "omirelay://pair?at=https://abc.supabase.co/functions/v1/mailbox&code=0123456789ABCDEFGHJK")
        XCTAssertEqual(PairingLink(link.text), link)
        XCTAssertEqual(PairingLink("  omirelay://pair?at=https%3A%2F%2Fabc.supabase.co%2Ffunctions%2Fv1%2Fmailbox&code=01234-56789-abcde-fghjk\n"), link)
        XCTAssertNil(PairingLink("https://abc.supabase.co"))
        XCTAssertNil(PairingLink("omirelay://pair?at=https://abc.supabase.co&code=short"))

        XCTAssertEqual(MailboxAddress.url(from: "abc.supabase.co")?.absoluteString, "https://abc.supabase.co/functions/v1/mailbox")
        XCTAssertEqual(MailboxAddress.url(from: " https://abc.supabase.co/ ")?.absoluteString, "https://abc.supabase.co/functions/v1/mailbox")
        XCTAssertEqual(MailboxAddress.url(from: "https://box.example.com/api/mailbox")?.absoluteString, "https://box.example.com/api/mailbox")
        XCTAssertNil(MailboxAddress.url(from: "http://abc.supabase.co"))
        XCTAssertNil(MailboxAddress.url(from: "nonsense"))
    }

    func testPairingCodes() {
        let code = Pairing.newCode()
        XCTAssertEqual(code.count, 20)
        XCTAssertEqual(Pairing.normalize(code), code)
        XCTAssertNotEqual(Pairing.newCode(), code)
        XCTAssertEqual(Pairing.display("0123456789ABCDEFGHJK"), "01234-56789-ABCDE-FGHJK")
        XCTAssertEqual(Pairing.normalize(" o1234-5678l abcde-fghjk "), "0123456781ABCDEFGHJK")
        XCTAssertNil(Pairing.normalize("0123456789ABCDEFGHJ"))
        XCTAssertNil(Pairing.normalize("0123456789ABCDEFGH!K"))
        // The token and the content key are different things from one code.
        XCTAssertEqual(MailboxKeys(code: code).token.count, 43)
        XCTAssertNotEqual(MailboxKeys(code: code).token, MailboxKeys(code: Pairing.newCode()).token)
    }

    /// The same journey through the real mailbox. Skipped unless
    /// OMI_MAILBOX_URL and OMI_MAILBOX_CODE say which; the mailbox must be
    /// empty or already opened with that code. Leaves it as it found it.
    func testAgainstTheRealMailbox() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["OMI_MAILBOX_URL"].flatMap(MailboxAddress.url(from:)),
              let code = environment["OMI_MAILBOX_CODE"].flatMap(Pairing.normalize) else {
            throw XCTSkip("OMI_MAILBOX_URL and OMI_MAILBOX_CODE not set")
        }
        let box = MailboxClient(address: address, keys: MailboxKeys(code: code))
        try await box.open()
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "voice-20ms", withExtension: "opus", subdirectory: "Fixtures"))
        let offer = HandoffOffer(start: Date(), seconds: 3, bytes: try Data(contentsOf: fixture).count,
                                 sha256: try FileDigest.sha256(of: fixture), device: "Test pendant", firmware: "test")
        try await box.send(offer, audio: fixture, staging: phone.appendingPathComponent("staging"))
        // OMI_MAILBOX_ONLY=send plays the phone and stops there, for a
        // running Mac app to collect.
        if environment["OMI_MAILBOX_ONLY"] == "send" {
            try await box.leave(PendantReport(connected: true, name: "Test pendant", firmware: "test", battery: 77, muted: false,
                                              brightness: 40, gain: 6, tapMutes: true, lastAudio: Date(), onPhone: 0),
                                as: MailboxNote.pendant)
            return
        }
        let waiting = try await box.list()
        let item = try XCTUnwrap(waiting.first { $0.id == offer.mailboxID })
        let kept = try await box.collect(item, into: HandoffStore(layout: layout), keep: false)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent(kept.file)), try Data(contentsOf: fixture))
        let after = try await box.list(kept: true)
        XCTAssertNil(after.first { $0.id == offer.mailboxID })

        try await box.leave(PendantWishes(muted: true), as: MailboxNote.wishes)
        let visit = try await box.sync()
        XCTAssertEqual(visit.note(MailboxNote.wishes, as: PendantWishes.self, keys: box.keys)?.muted, true)
        XCTAssertNil(visit.items.first { $0.id == offer.mailboxID })
        let later = try await box.sync(after: visit.now)
        XCTAssertTrue(later.notes.isEmpty, "nothing changed since the last visit")
        if environment["OMI_MAILBOX_CLOSE"] == "1" { try await box.close() }
    }
}
