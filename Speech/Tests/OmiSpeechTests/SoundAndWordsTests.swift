import FluidAudio
import XCTest

@testable import OmiSpeech

/// Custom words put into the recogniser's words, and what the sound of a
/// recording says about its speakers. No models needed.
final class SoundAndWordsTests: XCTestCase {

    func token(_ text: String, _ start: Double, confidence: Float = 0.9) -> TokenTiming {
        TokenTiming(token: text, tokenId: 0, startTime: start, endTime: start + 0.2, confidence: confidence)
    }

    // "my me|tho|dic essay." in five pieces.
    lazy var tokens = [
        token("▁my", 0), token("▁me", 0.3, confidence: 0.4), token("tho", 0.5), token("dic", 0.7),
        token("▁essay.", 1.0),
    ]

    func testPiecesMakeWordsAndRememberWhereTheyCameFrom() {
        let words = Recognizer.wordsWithTokens(from: tokens, offset: 10)
        XCTAssertEqual(words.map(\.word.text), ["my", "methodic", "essay."])
        XCTAssertEqual(words.map(\.tokens), [0..<1, 1..<4, 4..<5])
        XCTAssertEqual(words[1].word.start, 10.3, accuracy: 1e-9)
        XCTAssertEqual(words[1].word.end, 10.9, accuracy: 1e-9)
        XCTAssertEqual(words[1].word.confidence, 0.4)
    }

    func testACustomWordReplacesTheWordsItWasHeardIn() {
        let words = Recognizer.words(from: tokens, offset: 0)
        let one = Recognizer.respell(words, tokens: tokens, changes: [(tokens: 2..<4, text: "Mathetic")])
        XCTAssertEqual(one.map(\.text), ["my", "Mathetic", "essay."])
        XCTAssertEqual(one[1].start, 0.3, accuracy: 1e-9)
        // Two words heard as one name keep the punctuation of the last.
        let two = Recognizer.respell(words, tokens: tokens, changes: [(tokens: 1..<5, text: "Engelbart")])
        XCTAssertEqual(two.map(\.text), ["my", "Engelbart."])
        XCTAssertEqual(two[1].end, 1.2, accuracy: 1e-9)
        // Changes that overlap: the one further on is taken, the other dropped.
        let both = Recognizer.respell(words, tokens: tokens, changes: [(1..<2, "A"), (2..<5, "B")])
        XCTAssertEqual(both.map(\.text), ["my", "B."])
        XCTAssertEqual(Recognizer.respell(words, tokens: tokens, changes: []), words)
    }

    // MARK: - Sound

    func testTheLoudestSpeakerByAMarginIsTheWearer() {
        let turns = [
            SpeakerTurn(speaker: 0, start: 0, end: 4), SpeakerTurn(speaker: 1, start: 4, end: 20),
            SpeakerTurn(speaker: 0, start: 20, end: 22),
        ]
        var speakers = [0, 1].map { RecordingSpeaker(index: $0, speechSeconds: 10, embedding: []) }
        SoundMeasure.mark(&speakers, turns: turns, levels: [-20, -32, -22])
        XCTAssertEqual(speakers.map(\.wearer), [true, false])
        XCTAssertEqual(speakers[0].decibels, -20)
        XCTAssertEqual(speakers[0].sample, 0...4)
        XCTAssertEqual(speakers[1].sample, 7...17, "ten seconds from the middle of the longest turn")

        // Too close to call, or too quiet to be worn: nobody.
        SoundMeasure.mark(&speakers, turns: turns, levels: [-20, -22, -21])
        XCTAssertEqual(speakers.map(\.wearer), [false, false])
        SoundMeasure.mark(&speakers, turns: turns, levels: [-40, -50, -40])
        XCTAssertEqual(speakers.map(\.wearer), [false, false])
        // Alone and loud.
        var one = [RecordingSpeaker(index: 0, speechSeconds: 6, embedding: [])]
        SoundMeasure.mark(&one, turns: [turns[0]], levels: [-18])
        XCTAssertTrue(one[0].wearer)
    }

    func testDenseFarDialogueIsMedia() throws {
        // A minute of steady sound at -30 dBFS (RMS of a sine of amplitude a is a/√2).
        let amplitude = Float(pow(10, -30.0 / 20) * 2.0.squareRoot())
        let samples = (0..<(16_000 * 90)).map { amplitude * Float(sin(Double($0) * 0.2)) }
        let source = ArraySampleSource(samples: samples)
        var speakers = [RecordingSpeaker(index: 0, speechSeconds: 80, embedding: [])]
        let turns = [SpeakerTurn(speaker: 0, start: 1, end: 89)]
        // 150 words a minute covering two thirds of the time.
        let words = (0..<225).map { Word(text: "w", start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.27, confidence: 1) }
        let film = try SoundMeasure.traits(of: source, turns: turns, words: words, speakers: &speakers)
        XCTAssertEqual(film.turnDecibels[0], -30, accuracy: 0.1)
        XCTAssertEqual(film.wordsPerMinute, 150, accuracy: 1)
        XCTAssertEqual(film.nearShare, 0)
        XCTAssertTrue(film.media)
        XCTAssertFalse(speakers[0].wearer)

        // The same, spoken by someone wearing it: not media.
        let loud = ArraySampleSource(samples: samples.map { $0 * 10 })
        XCTAssertFalse(try SoundMeasure.traits(of: loud, turns: turns, words: words, speakers: &speakers).media)
        // People talking with pauses: not media.
        let sparse = Array(words.prefix(90))
        XCTAssertFalse(try SoundMeasure.traits(of: source, turns: turns, words: sparse, speakers: &speakers).media)
        // Too short to tell.
        XCTAssertFalse(SoundTraits.isMedia(seconds: 50, wordShare: 0.7, wordsPerMinute: 150, nearShare: 0))
    }
}
