import XCTest
@testable import OmiImportCore

/// Damaged recordings set aside, recordings joined into conversations, and
/// one note a conversation, shown in Engelbart or held back.
final class ConversationTests: XCTestCase {
    var folder: URL!
    var layout: RecordingLayout!
    let t0 = Date(timeIntervalSince1970: 1_795_000_000) // 2026-11-18 11:06:40 UTC
    let now = Date(timeIntervalSince1970: 1_795_100_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("omi-conversations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        layout = RecordingLayout(folder: folder, timeZone: TimeZone(identifier: "UTC")!)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "opus", subdirectory: "Fixtures"))
    }

    /// A recording filed the way the Mac files one: audio, plain note, ledger line.
    @discardableResult
    func file(at start: Date, seconds: Double, audio: String = "voice-20ms") throws -> Recording {
        let day = layout.dayFolder(for: start)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let base = layout.baseName(for: start) { FileManager.default.fileExists(atPath: day.appendingPathComponent("\($0).opus").path) }
        try FileManager.default.copyItem(at: try fixture(audio), to: day.appendingPathComponent("\(base).opus"))
        let recording = Recording(file: "\(day.lastPathComponent)/\(base).opus", start: start, seconds: seconds, bytes: 100,
                                  device: "Omi", firmware: "3.0.21", importedAt: start)
        try layout.write(note: layout.note(for: recording), for: recording, previous: nil)
        var ledger = Ledger.load(from: layout.ledgerURL)
        ledger.recordings.append(recording)
        try ledger.save(to: layout.ledgerURL)
        return recording
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(relative).path)
    }

    func text(_ relative: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: Quarantine

    func testThePendantShapeIsOneMonoTwentyMillisecondFrame() throws {
        let good = try XCTUnwrap(OggPackets.read(try fixture("voice-20ms")))
        XCTAssertTrue(good.dropFirst(2).allSatisfy(Quarantine.isPendantFrame))
        let tenMs = try XCTUnwrap(OggPackets.read(try fixture("sine-10ms")))
        XCTAssertFalse(tenMs.dropFirst(2).allSatisfy(Quarantine.isPendantFrame))
        XCTAssertFalse(Quarantine.isPendantFrame(Data([0x0B, 0, 0]))) // two frames in one packet
        XCTAssertFalse(Quarantine.isPendantFrame(Data([0x7C]))) // stereo bit
        XCTAssertNil(OggPackets.read(Data("not ogg".utf8)))
    }

    /// Packets as Ogg pages, one packet a page (enough for `OggPackets`).
    func ogg(_ packets: [Data]) -> Data {
        var out = Data()
        for packet in packets {
            var lacing = [UInt8](repeating: 255, count: packet.count / 255)
            lacing.append(UInt8(packet.count % 255))
            out += Data("OggS".utf8) + Data(count: 22) + Data([UInt8(lacing.count)]) + Data(lacing) + packet
        }
        return out
    }

    /// One odd packet in a real recording (seen: 1 in 12,994) doesn't make
    /// it damaged; mostly odd packets do.
    func testARecordingIsDamagedOnlyWhenMostPacketsAre() throws {
        let good = try XCTUnwrap(OggPackets.read(try fixture("voice-20ms")))
        XCTAssertGreaterThan(good.count, 6)
        let odd = Data([0x0B, 0, 0])
        var one = good
        one[3] = odd
        let mostly = Array(good.prefix(2)) + good.dropFirst(2).enumerated().map { $0.offset % 4 == 0 ? $0.element : odd }
        let audio = folder.appendingPathComponent("a.opus")
        try ogg(one).write(to: audio)
        XCTAssertNil(Quarantine.reason(start: t0, audio: audio, now: now))
        try ogg(mostly).write(to: audio)
        XCTAssertEqual(Quarantine.reason(start: t0, audio: audio, now: now), .shape)
    }

    func testDamagedRecordingsAreMovedAsideWithTheirNotesAndTranscripts() throws {
        let sound = try file(at: t0, seconds: 30)
        let shape = try file(at: t0.addingTimeInterval(3600), seconds: 0.3, audio: "sine-10ms")
        let old = try file(at: Date(timeIntervalSince1970: 86_400 * 50), seconds: 0.26)
        let future = try file(at: now.addingTimeInterval(5 * 86_400), seconds: 0.26)
        try Transcript(audio: old.file, engine: "test", voices: [], lines: []).save(to: layout.transcriptURL(for: old.file))

        let quarantine = Quarantine(layout: layout)
        let moved = try quarantine.run(now: now)
        XCTAssertEqual(Set(moved.map(\.recording.file)), [shape.file, old.file, future.file])
        XCTAssertEqual(moved.first { $0.recording.file == old.file }?.reason, .date)
        XCTAssertEqual(moved.first { $0.recording.file == shape.file }?.reason, .shape)

        XCTAssertEqual(Ledger.load(from: layout.ledgerURL).recordings.map(\.file), [sound.file])
        XCTAssertEqual(Set(Ledger.load(from: quarantine.ledgerURL).recordings.map(\.file)), [shape.file, old.file, future.file])
        for recording in [shape, old, future] {
            XCTAssertFalse(exists(recording.file))
            XCTAssertTrue(exists(".omi-import/quarantine/" + recording.file))
            XCTAssertTrue(exists(".omi-import/quarantine/" + RecordingLayout.notePath(for: recording.file)))
        }
        XCTAssertTrue(exists(".omi-import/quarantine/transcripts/" + (old.file as NSString).deletingPathExtension + ".json"))
        XCTAssertFalse(exists("1970-02-20"), "an emptied day folder goes")
        XCTAssertTrue(exists(sound.file))

        // Again: nothing more to do.
        XCTAssertTrue(try quarantine.run(now: now).isEmpty)
    }

    // MARK: Grouping

    func testRecordingsLessThanTenMinutesApartAreOneConversation() {
        func recording(_ offset: TimeInterval, _ seconds: Double) -> Recording {
            Recording(file: "\(offset).opus", start: t0.addingTimeInterval(offset), seconds: seconds, bytes: 1, device: "Omi")
        }
        let pieces = [recording(0, 250), recording(250, 250), recording(500, 120), // one, cut at each window
                      recording(620 + 599, 30), // 9 min 59 s later: the same
                      recording(1249 + 600, 10), // 10 min later: another
                      recording(5000, 5)]
        let conversations = Conversation.group(pieces.shuffled())
        XCTAssertEqual(conversations.map(\.parts.count), [4, 1, 1])
        XCTAssertEqual(conversations[0].seconds, 650)
        XCTAssertEqual(conversations[0].id, "0.0.opus")
        XCTAssertEqual(conversations[0].end, t0.addingTimeInterval(1249))
    }

    func testTheRuleForWhatReachesEngelbart() {
        let rule = EngelbartRule.standard
        XCTAssertEqual(rule.verdict(speech: 61, media: false, choice: nil), .shown)
        XCTAssertEqual(rule.verdict(speech: 59, media: false, choice: nil), .short)
        XCTAssertEqual(rule.verdict(speech: 600, media: true, choice: nil), .media)
        XCTAssertEqual(rule.verdict(speech: nil, media: false, choice: nil), .waiting)
        XCTAssertEqual(rule.verdict(speech: 5, media: true, choice: true), .chosen)
        XCTAssertEqual(rule.verdict(speech: 600, media: false, choice: false), .leftOut)

        var state = FolderState()
        state.choose(true, for: ["a", "b"], at: t0)
        state.choose(false, for: ["c"], at: t0.addingTimeInterval(1))
        XCTAssertEqual(state.choice(for: ["a", "c"]), false, "the latest choice holds")
        XCTAssertNil(state.choice(for: ["d"]))
    }

    // MARK: Notes

    func testOneNoteAConversationReplacesTheRecordingsOwnNotes() throws {
        let one = try file(at: t0, seconds: 250)
        let two = try file(at: t0.addingTimeInterval(250), seconds: 250)
        let three = try file(at: t0.addingTimeInterval(520), seconds: 60)
        // The second was transcribed and its note written the old way.
        var people = People()
        var transcripts: [String: Transcript] = [:]
        var transcript = Transcript(SpeechResult(engine: "test engine", voices: [.init(print: [1, 0], seconds: 40)],
                                                 lines: [.init(voice: 0, start: 1, end: 3, text: "Where did we land?")]),
                                    audio: two.file, people: &people, now: t0)
        people.name(transcript.voices[0].person, "Mara")
        transcript.noteDigest = try layout.write(note: layout.note(for: two, transcript: transcript, people: people), for: two, previous: nil)
        transcripts[two.file] = transcript

        var state = FolderState()
        let conversations = Conversation.group(Ledger.load(from: layout.ledgerURL).recordings)
        XCTAssertEqual(conversations.count, 1)
        let arranger = NoteArranger(layout: layout)
        let (placements, summary) = try arranger.arrange(conversations, include: { _ in true }, transcripts: transcripts,
                                                         people: people, state: &state)
        let note = RecordingLayout.notePath(for: one.file)
        XCTAssertEqual(placements[one.file], .shown(note))
        XCTAssertEqual(summary.superseded, 2)
        XCTAssertFalse(exists(RecordingLayout.notePath(for: two.file)))
        XCTAssertTrue(exists(".omi-import/superseded/" + RecordingLayout.notePath(for: two.file)), "moved aside, not deleted")
        let written = try text(note)
        XCTAssertTrue(written.hasPrefix("# Wednesday 18 November 2026, 11:06\n"), written)
        XCTAssertTrue(written.contains("- Length: 9 min 20 s in 3 parts"), written)
        XCTAssertTrue(written.contains("- Audio: [2026-11-18 11-06-40.opus](2026-11-18%2011-06-40.opus), [2026-11-18 11-10-50.opus](2026-11-18%2011-10-50.opus), [2026-11-18 11-15-20.opus](2026-11-18%2011-15-20.opus)"), written)
        XCTAssertTrue(written.contains("- Transcribed: 2026-11-18 11:06, on this Mac, by test engine, 1 of 3 parts so far"), written)
        XCTAssertTrue(written.contains("**Mara** (11:10:51) Where did we land?"), written)
        XCTAssertFalse(written.contains("Omi ·"))
        _ = three

        // Nothing changed: nothing is written. Arranging again is harmless.
        let again = try arranger.arrange(conversations, include: { _ in true }, transcripts: transcripts, people: people, state: &state)
        XCTAssertEqual(again.summary, NoteArranger.Summary())

        // Left out: the note moves to held/, with links that still reach the audio.
        let held = try arranger.arrange(conversations, include: { _ in false }, transcripts: transcripts, people: people, state: &state)
        XCTAssertEqual(held.placements[one.file], .held(".omi-import/held/" + note))
        XCTAssertFalse(exists(note))
        let heldText = try text(".omi-import/held/" + note)
        XCTAssertTrue(heldText.contains("[2026-11-18 11-06-40.opus](../../../2026-11-18/2026-11-18%2011-06-40.opus)"), heldText)
        let link = folder.appendingPathComponent(".omi-import/held/2026-11-18").appendingPathComponent("../../../2026-11-18/2026-11-18 11-06-40.opus")
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.standardizedFileURL.path))

        // And back.
        let back = try arranger.arrange(conversations, include: { _ in true }, transcripts: transcripts, people: people, state: &state)
        XCTAssertEqual(back.placements[one.file], .shown(note))
        XCTAssertEqual(try text(note), written)
        XCTAssertFalse(exists(".omi-import/held/2026-11-18"))
    }

    func testANoteSomeoneEditedIsNeverWrittenOverOrMoved() throws {
        let one = try file(at: t0, seconds: 30)
        let two = try file(at: t0.addingTimeInterval(60), seconds: 30)
        let edited = RecordingLayout.notePath(for: two.file)
        try (try text(edited) + "\nMy own thoughts.\n").write(to: folder.appendingPathComponent(edited), atomically: true, encoding: .utf8)
        var state = FolderState()
        let arranger = NoteArranger(layout: layout)
        let conversations = Conversation.group(Ledger.load(from: layout.ledgerURL).recordings)
        try arranger.arrange(conversations, include: { _ in true }, transcripts: [:], people: People(), state: &state)
        XCTAssertTrue(try text(edited).contains("My own thoughts."), "left where it is")

        // The conversation's own note, edited, stays shown even when left out.
        let note = RecordingLayout.notePath(for: one.file)
        try (try text(note) + "\nMine.\n").write(to: folder.appendingPathComponent(note), atomically: true, encoding: .utf8)
        let result = try arranger.arrange(conversations, include: { _ in false }, transcripts: [:], people: People(), state: &state)
        XCTAssertEqual(result.placements[one.file], .edited(note))
        XCTAssertTrue(try text(note).hasSuffix("Mine.\n"))
    }

    func testAnEarlierRecordingJoiningMovesTheNoteToItsName() throws {
        let later = try file(at: t0.addingTimeInterval(300), seconds: 60)
        var state = FolderState()
        let arranger = NoteArranger(layout: layout)
        try arranger.arrange(Conversation.group(Ledger.load(from: layout.ledgerURL).recordings), include: { _ in true },
                             transcripts: [:], people: People(), state: &state)
        let earlier = try file(at: t0, seconds: 200)
        let result = try arranger.arrange(Conversation.group(Ledger.load(from: layout.ledgerURL).recordings), include: { _ in true },
                                          transcripts: [:], people: People(), state: &state)
        XCTAssertEqual(result.placements[earlier.file], .shown(RecordingLayout.notePath(for: earlier.file)))
        XCTAssertFalse(exists(RecordingLayout.notePath(for: later.file)))
        XCTAssertTrue(try text(RecordingLayout.notePath(for: earlier.file)).contains("in 2 parts"))
        XCTAssertEqual(state.notes.keys.sorted(), [RecordingLayout.notePath(for: earlier.file)])
    }

    func testTheOldPlainNoteStillCountsAsTheApps() throws {
        let one = try file(at: t0, seconds: 30)
        let note = RecordingLayout.notePath(for: one.file)
        let legacy = layout.legacyNote(for: one)
        XCTAssertTrue(legacy.hasPrefix("# Omi · Wednesday 18 November 2026, 11:06\n"))
        try legacy.write(to: folder.appendingPathComponent(note), atomically: true, encoding: .utf8)
        XCTAssertNotNil(try layout.write(note: "new", for: one, previous: nil))
    }

    func testACloudNoteLeftOutMovesToHeldAndBack() throws {
        var item = CloudState.Item(file: "2026-11-18/2026-11-18 11-06-40 Lunch.md", start: t0, seconds: 20, title: "Lunch", digest: "")
        let text = "# Lunch\n"
        item.digest = CloudSync.digest(text)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("2026-11-18"), withIntermediateDirectories: true)
        try text.write(to: folder.appendingPathComponent(item.file), atomically: true, encoding: .utf8)
        var summary = NoteArranger.Summary()
        let arranger = NoteArranger(layout: layout)
        XCTAssertEqual(try arranger.placeCloudNote(item, include: false, summary: &summary), .held(".omi-import/held/" + item.file))
        XCTAssertFalse(exists(item.file))
        XCTAssertEqual(try arranger.placeCloudNote(item, include: true, summary: &summary), .shown(item.file))
        XCTAssertTrue(exists(item.file))
        try (text + "mine\n").write(to: folder.appendingPathComponent(item.file), atomically: true, encoding: .utf8)
        XCTAssertEqual(try arranger.placeCloudNote(item, include: false, summary: &summary), .edited(item.file))
    }
}
