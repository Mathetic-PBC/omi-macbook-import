import XCTest
@testable import OmiImportCore

/// Recordings made unreadable for the mailbox, and readable again.
final class SealedTests: XCTestCase {
    var folder: URL!
    let keys = MailboxKeys(code: "0123456789ABCDEFGHJK")
    let start = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("omi-sealed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func audio(_ bytes: Int) throws -> (HandoffOffer, URL) {
        let url = folder.appendingPathComponent("audio-\(bytes).opus")
        var data = Data(count: bytes)
        if bytes > 0 { data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) } }
        try data.write(to: url)
        return (HandoffOffer(start: start, seconds: 12.5, bytes: bytes, sha256: try FileDigest.sha256(of: url),
                             device: "Omi", firmware: "3.0.24"), url)
    }

    func roundTrip(_ bytes: Int, partBytes: Int = Sealed.partBytes) throws -> Int {
        let (offer, url) = try audio(bytes)
        let parts = try Sealed.seal(offer, audio: url, keys: keys, into: folder.appendingPathComponent("sealed-\(bytes)-\(partBytes)"),
                                    partBytes: partBytes)
        let out = folder.appendingPathComponent("out-\(bytes)-\(partBytes)")
        let opened = try Sealed.open(parts, keys: keys, audio: out)
        XCTAssertEqual(opened.offer, offer)
        XCTAssertEqual(opened.digest, offer.sha256)
        XCTAssertEqual(try Data(contentsOf: out), try Data(contentsOf: url))
        return parts.count
    }

    func testEverySizeComesBackTheSame() throws {
        // Nothing, a little, exactly one frame, one over, several frames.
        for bytes in [0, 1, 4096, 1 << 20, (1 << 20) + 1, 2_600_000] {
            XCTAssertEqual(try roundTrip(bytes), 1, "\(bytes) bytes")
        }
    }

    func testCutIntoPartsAnywhere() throws {
        // Part boundaries falling inside frames, inside lengths, inside tags.
        XCTAssertEqual(try roundTrip(2_600_000, partBytes: 700_000), 4)
        XCTAssertGreaterThan(try roundTrip(5000, partBytes: 7), 700)
        _ = try roundTrip(1 << 20, partBytes: (1 << 20) + 21)
    }

    func testTheSameRecordingSealsDifferentlyEachTime() throws {
        let (offer, url) = try audio(4096)
        let a = try Sealed.seal(offer, audio: url, keys: keys, into: folder.appendingPathComponent("a"))
        let b = try Sealed.seal(offer, audio: url, keys: keys, into: folder.appendingPathComponent("b"))
        XCTAssertNotEqual(try Data(contentsOf: a[0]), try Data(contentsOf: b[0]))
        XCTAssertEqual(try Data(contentsOf: a[0]).count, try Data(contentsOf: b[0]).count)
    }

    func testAnotherCodeCannotOpenIt() throws {
        let (offer, url) = try audio(4096)
        let parts = try Sealed.seal(offer, audio: url, keys: keys, into: folder.appendingPathComponent("sealed"))
        XCTAssertThrowsError(try Sealed.open(parts, keys: MailboxKeys(code: "ZZZZZZZZZZZZZZZZZZZZ"), audio: folder.appendingPathComponent("out"))) {
            XCTAssertEqual($0 as? SealedError, .wrongCode)
        }
    }

    func testWhatIsMissingOrMovedIsNoticed() throws {
        let (offer, url) = try audio(2_600_000)
        let parts = try Sealed.seal(offer, audio: url, keys: keys, into: folder.appendingPathComponent("sealed"), partBytes: 700_000)
        let out = folder.appendingPathComponent("out")
        func damaged(_ parts: [URL], _ what: String) {
            XCTAssertThrowsError(try Sealed.open(parts, keys: keys, audio: out), what) {
                XCTAssertEqual($0 as? SealedError, .damaged, what)
            }
        }
        damaged(Array(parts.dropLast()), "the last part missing")
        damaged([parts[0], parts[2], parts[1], parts[3]], "two parts swapped")
        damaged(parts + [parts[3]], "a part twice")

        // The end cut off at a frame's edge: the frame that would be last
        // was sealed as a middle one, so it can't pass for the end.
        let whole = try parts.reduce(Data()) { $0 + (try Data(contentsOf: $1)) }
        let cut = folder.appendingPathComponent("cut")
        let header = 5 + 16
        let firstFrame = Int([UInt8](whole[header..<(header + 4)]).be32(0)) + 4
        let secondFrame = Int([UInt8](whole[(header + firstFrame)..<(header + firstFrame + 4)]).be32(0)) + 4
        try whole.prefix(header + firstFrame + secondFrame).write(to: cut)
        damaged([cut], "cut off after a whole frame")

        var flipped = whole
        flipped[whole.count - 20] ^= 0x80
        try flipped.write(to: cut)
        damaged([cut], "one bit changed")
    }

    func testNotes() throws {
        let wishes = PendantWishes(at: start, muted: true, brightness: 20)
        let sealed = try Sealed.note(wishes, keys: keys)
        XCTAssertEqual(try Sealed.read(PendantWishes.self, note: sealed, keys: keys), wishes)
        XCTAssertNotEqual(try Sealed.note(wishes, keys: keys), sealed)
        XCTAssertThrowsError(try Sealed.read(PendantWishes.self, note: sealed, keys: MailboxKeys(code: "ZZZZZZZZZZZZZZZZZZZZ")))
        XCTAssertThrowsError(try Sealed.read(PendantWishes.self, note: "not base64 at all", keys: keys))
    }

    func testTheSameRecordingAlwaysHasTheSameMailboxName() throws {
        let (offer, _) = try audio(4096)
        var later = offer
        later.clockNote = "changed"
        XCTAssertEqual(offer.mailboxID, later.mailboxID)
        XCTAssertNotEqual(offer.mailboxID, try audio(4097).0.mailboxID)
    }
}
