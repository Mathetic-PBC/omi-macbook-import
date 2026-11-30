import Accelerate
import Foundation

/// What a recording says apart from its words: how loud each speaker is,
/// where each can be heard alone, whether one of them wears the pendant,
/// and whether it is most likely a television, film or video rather than
/// people in the room.
///
/// The rules and their numbers were measured on the pendant's own
/// recordings (docs/speech.md, "Pendant audio"); they are few and the
/// evidence behind them is thin, so they are written to miss rather than
/// to be wrong. Levels are of the recording as it came off the pendant,
/// before the pipeline evens it out.
public struct SoundTraits: Sendable, Codable, Equatable {
    /// Level of each turn, dB relative to full scale, in `Transcript.turns` order.
    public var turnDecibels: [Double]
    /// Share of the recording covered by recognised words, 0...1. Pauses
    /// between words do not count, so people talking in a room rarely
    /// pass a half; a film's dialogue runs on.
    public var wordShare: Double
    public var wordsPerMinute: Double
    /// Share of the speech in turns at the level of the wearer's own voice.
    public var nearShare: Double
    public var media: Bool

    /// A turn this loud (raw dBFS) is at the level of the wearer's voice,
    /// when the pendant is worn. Off the body it is 15 dB quieter or more,
    /// and nobody is called the wearer.
    public static let nearDecibels = -26.0
    /// A speaker whose median turn is this loud, and louder than every
    /// other speaker of the recording by `wearerLead`, is the wearer.
    public static let wearerDecibels = -27.0
    public static let wearerLead = 4.0
    /// Media: a recording at least this long…
    public static let mediaLeastSeconds = 60.0
    /// …with words covering this much of it, at least this fast…
    public static let mediaWordShare = 0.55
    public static let mediaWordsPerMinute = 90.0
    /// …and little of it at the wearer's level.
    public static let mediaNearShare = 0.2

    public init(turnDecibels: [Double] = [], wordShare: Double = 0, wordsPerMinute: Double = 0,
                nearShare: Double = 0, media: Bool = false) {
        self.turnDecibels = turnDecibels
        self.wordShare = wordShare
        self.wordsPerMinute = wordsPerMinute
        self.nearShare = nearShare
        self.media = media
    }

    /// The rule, on the measures.
    public static func isMedia(seconds: Double, wordShare: Double, wordsPerMinute: Double, nearShare: Double) -> Bool {
        seconds >= mediaLeastSeconds && wordShare >= mediaWordShare
            && wordsPerMinute >= mediaWordsPerMinute && nearShare <= mediaNearShare
    }
}

enum SoundMeasure {
    static func decibels(_ rms: Float) -> Double { 20 * log10(Double(max(rms, 1e-7))) }

    /// RMS level of samples `range` of `source`, dBFS.
    static func level(_ source: any SampleSource, _ range: Range<Int>) throws -> Double {
        let range = max(0, range.lowerBound)..<min(source.sampleCount, max(range.lowerBound, range.upperBound))
        guard !range.isEmpty else { return -140 }
        let samples = try source.samples(range)
        guard !samples.isEmpty else { return -140 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return decibels(rms)
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    /// Measures a recording from its raw source (before any gain), its
    /// turns and its words, and fills in each speaker's level, sample and
    /// wearer flag.
    static func traits(of source: any SampleSource, turns: [SpeakerTurn], words: [Word],
                       speakers: inout [RecordingSpeaker]) throws -> SoundTraits {
        let rate = Double(source.sampleRate)
        let turnLevels = try turns.map { try level(source, Int($0.start * rate)..<Int($0.end * rate)) }
        mark(&speakers, turns: turns, levels: turnLevels)

        let duration = source.duration
        let speech = turns.reduce(0) { $0 + max(0, $1.end - $1.start) }
        let near = zip(turns, turnLevels).reduce(0) { $0 + ($1.1 >= SoundTraits.nearDecibels ? max(0, $1.0.end - $1.0.start) : 0) }
        let spoken = words.reduce(0) { $0 + max(0, $1.end - $1.start) }
        var traits = SoundTraits(
            turnDecibels: turnLevels,
            wordShare: duration > 0 ? min(1, spoken / duration) : 0,
            wordsPerMinute: duration > 0 ? Double(words.count) / (duration / 60) : 0,
            nearShare: speech > 0 ? near / speech : 0)
        traits.media = SoundTraits.isMedia(seconds: duration, wordShare: traits.wordShare,
                                           wordsPerMinute: traits.wordsPerMinute, nearShare: traits.nearShare)
        return traits
    }

    /// Each speaker's level and sample, and which one (if any) is the wearer.
    static func mark(_ speakers: inout [RecordingSpeaker], turns: [SpeakerTurn], levels: [Double]) {
        for index in speakers.indices {
            let mine = turns.indices.filter { turns[$0].speaker == speakers[index].index }
            speakers[index].decibels = median(mine.map { levels[$0] })
            speakers[index].wearer = false
            if let longest = mine.max(by: { turns[$0].end - turns[$0].start < turns[$1].end - turns[$1].start }) {
                // At most ten seconds, from the middle of the longest turn.
                let turn = turns[longest]
                let middle = (turn.start + turn.end) / 2
                let half = min(5, (turn.end - turn.start) / 2)
                speakers[index].sample = (middle - half)...(middle + half)
            }
        }
        let heard = speakers.indices.compactMap { index in speakers[index].decibels.map { (index: index, decibels: $0) } }
        guard let loudest = heard.max(by: { $0.decibels < $1.decibels }),
              loudest.decibels >= SoundTraits.wearerDecibels else { return }
        let next = heard.filter { $0.index != loudest.index }.map(\.decibels).max() ?? -.infinity
        if loudest.decibels - next >= SoundTraits.wearerLead { speakers[loudest.index].wearer = true }
    }
}
