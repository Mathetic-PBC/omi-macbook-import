import CryptoKit
import XCTest
@testable import OmiImportCore

/// A firmware file from the Mac to the phone through the mailbox, the new
/// optional fields on the notes, and the per-day tally of what was copied.
final class PendantNotesTests: XCTestCase {
    var folder: URL!
    let code = "0123456789ABCDEFGHJK"

    override func setUpWithError() throws {
        FakeMailbox.reset()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("omi-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func client(_ code: String? = nil) -> MailboxClient {
        MailboxClient(address: FakeMailbox.address, keys: MailboxKeys(code: code ?? self.code), session: FakeMailbox.session)
    }

    /// Bytes standing in for a pendant's update file: about the size of
    /// Omi_CV1_OTA_v3.0.21.zip (424,966 bytes).
    func firmwareFile(bytes: Int = 424_966) throws -> (URL, Data) {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        let url = folder.appendingPathComponent("omi-cv1-tapmute-3.0.24.zip")
        try data.write(to: url)
        return (url, data)
    }

    func testAFirmwareFileGoesFromMacToPhoneWhole() async throws {
        let mac = client(), phone = client()
        try await mac.open()
        let (zip, data) = try firmwareFile()
        let offer = try await mac.sendFirmware(zip, version: "3.0.24 tap to mute")
        XCTAssertEqual(offer.parts, 9) // 424,966 / 48,000, rounded up
        XCTAssertEqual(offer.name, "omi-cv1-tapmute-3.0.24.zip")

        let fetched = try await phone.fetchFirmware(into: folder.appendingPathComponent("phone"))
        XCTAssertEqual(fetched?.version, "3.0.24 tap to mute")
        XCTAssertEqual(try fetched.map { try Data(contentsOf: $0.url) }, data)
    }

    func testTheRecordingCollectorNeverSeesAFirmwareFile() async throws {
        let mac = client()
        try await mac.open()
        let (zip, _) = try firmwareFile()
        try await mac.sendFirmware(zip, version: "3.0.24")
        // What the Mac collects as recordings: items. A firmware file is notes only.
        let items = try await mac.list(kept: true)
        XCTAssertTrue(items.isEmpty)
        let counts = try await mac.count()
        XCTAssertEqual(counts.waiting.items + counts.kept.items + counts.sending.items, 0)
        XCTAssertEqual(FakeMailbox.storedObjects, 0)
        let visit = try await mac.sync()
        XCTAssertTrue(visit.items.isEmpty)
    }

    func testEveryNoteFitsTheTable() throws {
        let (_, data) = try firmwareFile(bytes: FirmwareNotes.partBytes * 3 + 1)
        let sealed = try FirmwareNotes.seal(data, version: "x", name: "x.zip", keys: MailboxKeys(code: code))
        XCTAssertEqual(sealed.notes.count, 5)
        for note in sealed.notes {
            XCTAssertLessThanOrEqual(note.body.count, 65_536, note.name)
            XCTAssertNotNil(note.name.range(of: "^[a-z][a-z0-9-]{0,31}$", options: .regularExpression))
        }
        // The offer goes last, after every part it names.
        XCTAssertEqual(sealed.notes.last?.name, MailboxNote.firmware)
    }

    func testAPartMissingMeansNotYet() throws {
        let keys = MailboxKeys(code: code)
        let (_, data) = try firmwareFile(bytes: 100_000)
        var notes = Dictionary(uniqueKeysWithValues: try FirmwareNotes.seal(data, version: "1", name: "a.zip", keys: keys).notes.map { ($0.name, $0.body) })
        notes["firmware-2"] = nil
        XCTAssertNil(try FirmwareNotes.open(notes, keys: keys))
        notes["firmware-2"] = ""
        XCTAssertNil(try FirmwareNotes.open(notes, keys: keys))
    }

    func testPartsOfAnEarlierFileAreNotMixedIn() throws {
        let keys = MailboxKeys(code: code)
        let (_, old) = try firmwareFile(bytes: 100_000)
        let (_, new) = try firmwareFile(bytes: 100_000)
        let first = Dictionary(uniqueKeysWithValues: try FirmwareNotes.seal(old, version: "1", name: "a.zip", keys: keys).notes.map { ($0.name, $0.body) })
        var second = Dictionary(uniqueKeysWithValues: try FirmwareNotes.seal(new, version: "2", name: "b.zip", keys: keys).notes.map { ($0.name, $0.body) })
        // The new offer has arrived but one of its parts is still the old file's.
        second["firmware-2"] = first["firmware-2"]
        XCTAssertNil(try FirmwareNotes.open(second, keys: keys))
        // Parts moved around are refused the same way.
        var swapped = Dictionary(uniqueKeysWithValues: try FirmwareNotes.seal(new, version: "2", name: "b.zip", keys: keys).notes.map { ($0.name, $0.body) })
        (swapped["firmware-1"], swapped["firmware-2"]) = (swapped["firmware-2"], swapped["firmware-1"])
        XCTAssertNil(try FirmwareNotes.open(swapped, keys: keys))
    }

    func testAnotherCodeCannotReadIt() async throws {
        let mac = client()
        try await mac.open()
        let (zip, _) = try firmwareFile(bytes: 50_000)
        try await mac.sendFirmware(zip, version: "3.0.24")
        let sealed = try await mac.notes().notes
        XCTAssertNil(try FirmwareNotes.open(sealed, keys: MailboxKeys(code: "ZZZZZZZZZZZZZZZZZZZZ")))
    }

    func testAnOfferThatDisagreesWithItsPartsIsDamaged() throws {
        let keys = MailboxKeys(code: code)
        let (_, data) = try firmwareFile(bytes: 60_000)
        let sealed = try FirmwareNotes.seal(data, version: "1", name: "a.zip", keys: keys)
        var notes = Dictionary(uniqueKeysWithValues: sealed.notes.map { ($0.name, $0.body) })
        var offer = sealed.offer
        offer.sha256 = String(repeating: "0", count: 64)
        notes[MailboxNote.firmware] = try Sealed.note(offer, keys: keys)
        XCTAssertThrowsError(try FirmwareNotes.open(notes, keys: keys)) { XCTAssertEqual($0 as? SealedError, .damaged) }
    }

    func testWithdrawnFirmwareIsGoneForBoth() async throws {
        let mac = client(), phone = client()
        try await mac.open()
        let (zip, _) = try firmwareFile()
        try await mac.sendFirmware(zip, version: "3.0.24")
        try await mac.withdrawFirmware()
        let fetched = try await phone.fetchFirmware(into: folder)
        XCTAssertNil(fetched)
        // The parts are emptied, so nobody downloads them again.
        let notes = try await mac.notes().notes
        XCTAssertEqual(notes.filter { $0.key.hasPrefix("firmware-") && !$0.value.isEmpty }.count, 0)
        XCTAssertLessThan(notes.values.reduce(0) { $0 + $1.count }, 2_000)
    }

    func testTooBigIsRefusedBeforeAnythingIsSent() throws {
        XCTAssertThrowsError(try FirmwareNotes.seal(Data(count: FirmwareNotes.maxBytes + 1), version: "x", name: "x", keys: MailboxKeys(code: code)))
        XCTAssertThrowsError(try FirmwareNotes.seal(Data(), version: "x", name: "x", keys: MailboxKeys(code: code)))
    }

    // MARK: The notes' new fields

    func testOldNotesStillRead() throws {
        let keys = MailboxKeys(code: code)
        // What a phone and a Mac from before these fields wrote.
        struct OldWishes: Codable { var at: Date; var muted: Bool? }
        struct OldReport: Codable { var at: Date; var connected: Bool; var tapMutes: Bool; var onPhone: Int }
        let wishes = try Sealed.read(PendantWishes.self, note: try Sealed.note(OldWishes(at: Date(timeIntervalSince1970: 1_800_000_000), muted: true), keys: keys), keys: keys)
        XCTAssertEqual(wishes.muted, true)
        XCTAssertNil(wishes.firmwareUpdate)
        XCTAssertNil(wishes.clearStorage)
        XCTAssertNil(wishes.autoSync)
        let report = try Sealed.read(PendantReport.self, note: try Sealed.note(OldReport(at: Date(), connected: true, tapMutes: true, onPhone: 2), keys: keys), keys: keys)
        XCTAssertEqual(report.onPhone, 2)
        XCTAssertNil(report.ringUnread)
        XCTAssertNil(report.copiedToday)
    }

    func testNewFieldsGoAndCome() throws {
        let keys = MailboxKeys(code: code)
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        let wishes = PendantWishes(at: asked, firmwareUpdate: "3.0.24", clearStorage: asked, autoSync: false)
        XCTAssertEqual(try Sealed.read(PendantWishes.self, note: try Sealed.note(wishes, keys: keys), keys: keys), wishes)
        let report = PendantReport(at: asked, connected: true, firmware: "3.0.21", ringUnread: 47_440, ringCapacity: 1_500_000,
                                   ringWritten: 4_259_780, ringDropped: 0, model: "Omi CV1", hardwareRevision: "5.0",
                                   serial: nil, copiedToday: CopiedToday(day: "2026-11-30", bytes: 40_939_464, seconds: 8_400),
                                   latestFirmware: "3.0.21", customFirmware: "3.0.24", firmwareStatus: "updating 42%",
                                   autoSync: true, muteOnPhone: true)
        XCTAssertEqual(try Sealed.read(PendantReport.self, note: try Sealed.note(report, keys: keys), keys: keys), report)
    }

    // MARK: Copied today

    func testTheTallySurvivesARelaunchAndStartsAgainEachDay() throws {
        let url = folder.appendingPathComponent("copied.json")
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        // 23:59:30 and 00:00:30, Pacific, 2026-11-29/30.
        let lateNight = Date(timeIntervalSince1970: 1_796_025_570)
        let morning = lateNight.addingTimeInterval(60)
        let tally = CopiedTally(url: url, timeZone: zone)
        XCTAssertEqual(tally.day(lateNight), "2026-11-29")
        XCTAssertEqual(tally.day(morning), "2026-11-30")
        tally.add(records: 21_600, at: lateNight)
        tally.add(records: 100, at: morning)
        tally.save()

        // The app is closed and opened again: nothing is lost.
        let again = CopiedTally(url: url, timeZone: zone)
        XCTAssertEqual(again.today(at: lateNight).bytes, 21_600 * 444)
        XCTAssertEqual(again.today(at: lateNight).seconds, 1_967, accuracy: 0.01)
        XCTAssertEqual(again.today(at: morning).bytes, 100 * 444)
        // A new day starts at nothing.
        XCTAssertEqual(again.today(at: morning.addingTimeInterval(86_400)).bytes, 0)
    }

    func testTheTallyWritesAtMostEveryTenSecondsButLosesNothingOnSave() throws {
        let url = folder.appendingPathComponent("copied.json")
        let tally = CopiedTally(url: url)
        let now = Date()
        tally.add(bytes: 1, seconds: 1, at: now)          // first add: written
        tally.add(bytes: 1, seconds: 1, at: now.addingTimeInterval(1)) // too soon: memory only
        XCTAssertEqual(CopiedTally(url: url).today(at: now).bytes, 1)
        tally.save()
        XCTAssertEqual(CopiedTally(url: url).today(at: now).bytes, 2)
    }
}
