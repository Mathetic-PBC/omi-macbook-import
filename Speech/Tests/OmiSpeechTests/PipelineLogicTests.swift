import XCTest

@testable import OmiSpeech

/// The parts of the pipeline that need no models: words to utterances,
/// where to cut, and voiceprint matching.
final class PipelineLogicTests: XCTestCase {

    func word(_ text: String, _ start: Double, _ end: Double) -> Word {
        Word(text: text, start: start, end: end, confidence: 1)
    }

    // MARK: - Words and turns

    func testWordsTakeTheTurnThatCoversThem() {
        let turns = [SpeakerTurn(speaker: 0, start: 0, end: 2), SpeakerTurn(speaker: 1, start: 2, end: 5)]
        let words = [word("a", 0.1, 0.4), word("b", 1.8, 2.1), word("c", 1.95, 2.5), word("d", 4.0, 4.2)]
        XCTAssertEqual(TranscriptBuilder.speakers(of: words, turns: turns), [0, 0, 1, 1])
    }

    func testAWordOutsideEveryTurnTakesTheNearest() {
        let turns = [SpeakerTurn(speaker: 0, start: 0, end: 2), SpeakerTurn(speaker: 1, start: 10, end: 12)]
        let words = [word("a", 3, 3.2), word("b", 9.5, 9.8), word("c", 400, 401)]
        XCTAssertEqual(TranscriptBuilder.speakers(of: words, turns: turns), [0, 1, 1])
        XCTAssertEqual(TranscriptBuilder.speakers(of: words, turns: []), [-1, -1, -1])
    }

    func testAWordInOverlappingTurnsStaysWithTheCurrentSpeaker() {
        let turns = [SpeakerTurn(speaker: 0, start: 0, end: 10), SpeakerTurn(speaker: 1, start: 4, end: 6)]
        let words = [word("a", 3, 3.5), word("b", 4.5, 5), word("c", 7, 7.5)]
        XCTAssertEqual(TranscriptBuilder.speakers(of: words, turns: turns), [0, 0, 0])
    }

    func testUtterancesBreakOnSpeakerPauseAndLength() {
        let words = [
            word("Hello", 0, 0.4), word("there.", 0.5, 0.9), word("Hi.", 1.0, 1.3), word("So", 5.0, 5.2),
            word("then.", 5.3, 5.6),
        ]
        let utterances = TranscriptBuilder.utterances(words: words, speakers: [0, 0, 1, 1, 1], maxPause: 1.5)
        XCTAssertEqual(utterances.map(\.text), ["Hello there.", "Hi.", "So then."])
        XCTAssertEqual(utterances.map(\.speaker), [0, 1, 1])
        XCTAssertEqual(utterances[0].start, 0)
        XCTAssertEqual(utterances[0].end, 0.9)

        // A long monologue is cut at a sentence end once it passes the limit.
        var long: [Word] = []
        for index in 0..<100 { long.append(word(index % 10 == 9 ? "end." : "w", Double(index), Double(index) + 0.9)) }
        let cut = TranscriptBuilder.utterances(
            words: long, speakers: Array(repeating: 0, count: 100), maxPause: 1.5, maxSeconds: 30)
        XCTAssertEqual(cut.count, 3)
        XCTAssertTrue(cut.dropLast().allSatisfy { $0.text.hasSuffix("end.") })
    }

    // MARK: - Cutting a long recording

    func testCutsFallInTheLongestGapBetweenTurns() throws {
        // Speech everywhere except 95-97 s and a longer gap at 110-116 s.
        let turns = [
            SpeakerTurn(speaker: 0, start: 0, end: 95), SpeakerTurn(speaker: 1, start: 97, end: 110),
            SpeakerTurn(speaker: 0, start: 116, end: 300),
        ]
        let cuts = try PiecePlanner.cuts(duration: 300, pieceSeconds: 120, turns: turns, source: nil)
        XCTAssertEqual(cuts.first!, 113, accuracy: 1e-9)  // middle of the longer gap, inside 96...120
        XCTAssertEqual(cuts.count, 2)
        XCTAssertTrue(try PiecePlanner.cuts(duration: 100, pieceSeconds: 120, turns: turns, source: nil).isEmpty)
    }

    func testCutsFallInTheQuietestMomentWithoutTurns() throws {
        // A tone with a half-second hole at 9.0 s.
        var samples = (0..<(16_000 * 30)).map { Float(sin(Double($0) * 0.05)) * 0.3 }
        for index in (16_000 * 9)..<(16_000 * 9 + 8_000) { samples[index] = 0 }
        let cuts = try PiecePlanner.cuts(
            duration: 30, pieceSeconds: 10, turns: [], source: ArraySampleSource(samples: samples))
        XCTAssertEqual(cuts.first!, 9.25, accuracy: 0.15)
    }

    // MARK: - Voiceprints

    /// A unit vector in the plane of axes 0 and 1, `degrees` from axis 0.
    func voice(_ degrees: Double, tilt: Double = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: SpeechPipeline.embeddingDimension)
        vector[0] = Float(cos(degrees * .pi / 180) * cos(tilt * .pi / 180))
        vector[1] = Float(sin(degrees * .pi / 180) * cos(tilt * .pi / 180))
        vector[2] = Float(sin(tilt * .pi / 180))
        return vector
    }

    func speaker(_ index: Int, _ embedding: [Float], seconds: Double = 60) -> RecordingSpeaker {
        RecordingSpeaker(index: index, speechSeconds: seconds, embedding: embedding)
    }

    func testDistance() {
        XCTAssertEqual(Voiceprint.distance(voice(0), voice(0)), 0, accuracy: 1e-6)
        XCTAssertEqual(Voiceprint.distance(voice(0), voice(90)), 1, accuracy: 1e-6)
        XCTAssertEqual(Voiceprint.distance(voice(0), voice(60)), 0.5, accuracy: 1e-6)
        XCTAssertEqual(Voiceprint.distance(voice(0), []), 2)
    }

    func testKnownAndUnknownVoices() {
        let prints = [
            Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 100),
            Voiceprint(id: "ben", embedding: voice(90), speechSeconds: 100),
        ]
        let matcher = VoiceprintMatcher(acceptDistance: 0.5, updateDistance: 0.3, margin: 0.1)
        let matches = matcher.match([speaker(0, voice(85)), speaker(1, voice(20)), speaker(2, voice(0, tilt: 80))], to: prints)
        XCTAssertEqual(matches.map(\.voiceprintID), ["ben", "ana", nil])
        XCTAssertEqual(matches.map(\.speaker), [0, 1, 2])
        XCTAssertTrue(matches[0].updatesVoiceprint)
        // Too little speech to change a voiceprint, enough to be named.
        XCTAssertFalse(matcher.match([speaker(0, voice(85), seconds: 15)], to: prints)[0].updatesVoiceprint)
        // A provisional voiceprint (little speech behind it) takes any accepted match.
        let weak = [Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 12)]
        XCTAssertTrue(matcher.match([speaker(0, voice(50))], to: weak)[0].updatesVoiceprint)
        XCTAssertFalse(matcher.match([speaker(0, voice(50))], to: [prints[0]])[0].updatesVoiceprint)
        XCTAssertEqual(matches[2].nearestID, "ana")  // still offered as a guess
    }

    func testTooLittleSpeechOrTooCloseACallIsNotNamed() {
        let prints = [
            Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 100),
            Voiceprint(id: "ben", embedding: voice(50), speechSeconds: 100),
        ]
        let matcher = VoiceprintMatcher(acceptDistance: 0.5, updateDistance: 0.3, margin: 0.1, minimumSpeechSeconds: 10)
        XCTAssertNil(matcher.match([speaker(0, voice(2), seconds: 4)], to: prints)[0].voiceprintID)
        XCTAssertNil(matcher.match([speaker(0, voice(25))], to: prints)[0].voiceprintID)  // between the two
        XCTAssertEqual(matcher.match([speaker(0, voice(2))], to: prints)[0].voiceprintID, "ana")
    }

    /// Two clusters nearest the same voiceprint: the closer takes it. The
    /// other shares the name only when it is very close too, and is never
    /// handed to its second-nearest voiceprint.
    func testASplitSpeakerIsNotGivenSomeoneElsesName() {
        let prints = [
            Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 100),
            Voiceprint(id: "ben", embedding: voice(75), speechSeconds: 100),
        ]
        let matcher = VoiceprintMatcher(acceptDistance: 0.5, updateDistance: 0.2, margin: 0.05)
        var matches = matcher.match([speaker(0, voice(5)), speaker(1, voice(32))], to: prints)
        XCTAssertEqual(matches.map(\.voiceprintID), ["ana", "ana"])
        XCTAssertEqual(matches.map(\.sharesVoiceprint), [false, true])
        XCTAssertEqual(matches.map(\.updatesVoiceprint), [true, false])

        matches = matcher.match([speaker(0, voice(5)), speaker(1, voice(37))], to: prints)  // 0.2 < distance to ana < 0.5
        XCTAssertEqual(matches.map(\.voiceprintID), ["ana", nil])
        XCTAssertEqual(matches[1].nearestID, "ana")
    }

    func testVoiceprintsOfAnotherModelAreIgnored() {
        let other = Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 100, model: "some-other-model")
        XCTAssertNil(VoiceprintMatcher().match([speaker(0, voice(0))], to: [other])[0].voiceprintID)
    }

    func testUpdateIsAWeightedAverageWithACap() {
        let matcher = VoiceprintMatcher(weightCapSeconds: 600)
        let fresh = Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 60)
        let updated = matcher.updated(fresh, with: speaker(0, voice(40), seconds: 60))
        XCTAssertEqual(Voiceprint.distance(updated.embedding, voice(20)), 0, accuracy: 1e-5)  // equal weights: half way
        XCTAssertEqual(updated.speechSeconds, 120)
        XCTAssertEqual(updated.recordings, 2)

        // An old voiceprint moves less, but its weight stops growing at the cap.
        let old = Voiceprint(id: "ana", embedding: voice(0), speechSeconds: 6_000)
        let moved = matcher.updated(old, with: speaker(0, voice(40), seconds: 60))
        let angle = acos(Double(1 - Voiceprint.distance(moved.embedding, voice(0)))) * 180 / .pi
        XCTAssertEqual(angle, 3.3, accuracy: 0.3)  // weight 600 against 60, not 6000 against 60
    }

    func testSpeakersOfPiecesAreLinkedByVoice() {
        var linker = SpeakerLinker(matcher: VoiceprintMatcher())
        XCTAssertEqual(linker.link([speaker(0, voice(0)), speaker(1, voice(90))]), [0, 1])
        // Next piece: the same two in the other order, and someone new.
        XCTAssertEqual(linker.link([speaker(0, voice(88)), speaker(1, voice(3)), speaker(2, voice(0, tilt: 85))]), [1, 0, 2])
        XCTAssertEqual(linker.speakers.count, 3)
        XCTAssertEqual(linker.speakers[0].speechSeconds, 120)
    }
}
