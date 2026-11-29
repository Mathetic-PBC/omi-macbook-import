import Foundation

/// Puts words and speaker turns together into utterances.
public enum TranscriptBuilder {

    /// The speaker of each word: the turn that covers most of it. A word no
    /// turn touches takes the nearest turn, however far (the diarizer misses
    /// quiet speech more often than it mistakes the speaker, so the nearest
    /// turn is the better guess: measured, 9.7 % of words wrong against
    /// 11.7 % when words over a second from any turn were left unlabelled).
    /// Words get -1 only when there are no turns at all.
    ///
    /// Where two turns cover a word equally (overlapping speech), the word
    /// stays with the speaker of the word before it: the recogniser writes
    /// down one voice at a time, and it is usually the one already talking.
    public static func speakers(of words: [Word], turns: [SpeakerTurn]) -> [Int] {
        let turns = turns.sorted { $0.start < $1.start }
        guard !turns.isEmpty else { return Array(repeating: -1, count: words.count) }
        let longest = turns.map { $0.end - $0.start }.max() ?? 0
        let reach = 30.0  // how far to look before falling back to a full search
        var result: [Int] = []
        result.reserveCapacity(words.count)
        var firstCandidate = 0
        var previous = -1

        for word in words {
            // Turns that could reach this word start no earlier than this.
            let earliest = word.start - longest - reach
            while firstCandidate < turns.count, turns[firstCandidate].start < earliest { firstCandidate += 1 }

            var bestOverlap = 0.0
            var bestSpeaker = -1
            var nearestGap = Double.infinity
            var nearestSpeaker = -1
            var index = firstCandidate
            while index < turns.count, turns[index].start <= word.end + reach {
                let turn = turns[index]
                index += 1
                let overlap = min(word.end, turn.end) - max(word.start, turn.start)
                if overlap > 0 {
                    if overlap > bestOverlap + 1e-6 {
                        bestOverlap = overlap
                        bestSpeaker = turn.speaker
                    } else if abs(overlap - bestOverlap) <= 1e-6, turn.speaker == previous {
                        bestSpeaker = previous
                    }
                } else {
                    let gap = max(turn.start - word.end, word.start - turn.end)
                    if gap < nearestGap {
                        nearestGap = gap
                        nearestSpeaker = turn.speaker
                    }
                }
            }
            var speaker = bestSpeaker >= 0 ? bestSpeaker : nearestSpeaker
            if speaker < 0 {
                // Nothing within reach: the nearest turn anywhere.
                var gap = Double.infinity
                for turn in turns {
                    let distance = max(turn.start - word.end, word.start - turn.end)
                    if distance < gap {
                        gap = distance
                        speaker = turn.speaker
                    }
                }
            }
            result.append(speaker)
            previous = speaker
        }
        return result
    }

    /// Runs of words by one speaker. A run ends when the speaker changes,
    /// when there is a pause longer than `maxPause`, or at the end of a
    /// sentence once the run is longer than `maxSeconds`.
    public static func utterances(
        words: [Word], speakers: [Int], maxPause: Double = 1.5, maxSeconds: Double = 30
    ) -> [Utterance] {
        precondition(words.count == speakers.count)
        var result: [Utterance] = []
        var current: Utterance?
        var endsSentence = false

        for (word, speaker) in zip(words, speakers) {
            if var open = current {
                let pause = word.start - open.end
                let tooLong = open.end - open.start >= maxSeconds && endsSentence
                if speaker == open.speaker, pause <= maxPause, !tooLong {
                    open.text += " " + word.text
                    open.end = max(open.end, word.end)
                    current = open
                } else {
                    result.append(open)
                    current = Utterance(speaker: speaker, start: word.start, end: word.end, text: word.text)
                }
            } else {
                current = Utterance(speaker: speaker, start: word.start, end: word.end, text: word.text)
            }
            endsSentence = word.text.last.map { ".?!".contains($0) } ?? false
        }
        if let current { result.append(current) }
        return result
    }
}

/// Chooses where to cut a long recording into pieces for transcription.
public enum PiecePlanner {

    /// Cut points in seconds (not including 0 and the end), each placed in
    /// a silence so that no word is split.
    ///
    /// A cut is looked for in the last `searchFraction` of each piece: the
    /// middle of the longest gap between speaker turns there, or, where the
    /// turns leave no gap, the quietest 0.3 s of the audio itself.
    public static func cuts(
        duration: Double, pieceSeconds: Double, turns: [SpeakerTurn], source: (any SampleSource)?,
        searchFraction: Double = 0.2
    ) throws -> [Double] {
        guard pieceSeconds > 0, duration > pieceSeconds * 1.05 else { return [] }
        let sorted = turns.sorted { $0.start < $1.start }
        var cuts: [Double] = []
        var start = 0.0
        while duration - start > pieceSeconds * 1.05 {
            let windowEnd = start + pieceSeconds
            let windowStart = windowEnd - pieceSeconds * searchFraction
            var cut: Double?
            if !sorted.isEmpty {
                cut = longestGap(in: windowStart..<windowEnd, turns: sorted, minimum: 0.3)
            }
            if cut == nil, let source {
                cut = try quietestMoment(in: windowStart..<windowEnd, source: source)
            }
            let chosen = cut ?? windowEnd
            cuts.append(chosen)
            start = chosen
        }
        return cuts
    }

    /// Middle of the longest stretch in `window` that no turn covers.
    static func longestGap(in window: Range<Double>, turns: [SpeakerTurn], minimum: Double) -> Double? {
        var best: (length: Double, middle: Double)?
        var cursor = window.lowerBound
        // Speech that began before the window may still be running in it.
        for turn in turns where turn.end > window.lowerBound && turn.start < window.upperBound {
            if turn.start > cursor {
                let length = turn.start - cursor
                if length >= minimum, length > (best?.length ?? 0) { best = (length, cursor + length / 2) }
            }
            cursor = max(cursor, turn.end)
        }
        if window.upperBound > cursor {
            let length = window.upperBound - cursor
            if length >= minimum, length > (best?.length ?? 0) { best = (length, cursor + length / 2) }
        }
        return best?.middle
    }

    /// Middle of the 0.3 s of `window` with the least energy.
    static func quietestMoment(in window: Range<Double>, source: any SampleSource) throws -> Double? {
        let rate = Double(source.sampleRate)
        let first = Int(window.lowerBound * rate)
        let samples = try source.samples(first..<Int(window.upperBound * rate))
        let frame = Int(0.02 * rate)
        let span = 15  // 0.3 s of 20 ms frames
        guard samples.count >= frame * span else { return nil }
        var energies: [Float] = []
        energies.reserveCapacity(samples.count / frame)
        var index = 0
        while index + frame <= samples.count {
            var sum: Float = 0
            for sample in samples[index..<index + frame] { sum += sample * sample }
            energies.append(sum)
            index += frame
        }
        var running = energies[0..<span].reduce(0, +)
        var best = running
        var bestStart = 0
        for start in 1...(energies.count - span) {
            running += energies[start + span - 1] - energies[start - 1]
            if running < best {
                best = running
                bestStart = start
            }
        }
        return (Double(first) + (Double(bestStart) + Double(span) / 2) * Double(frame)) / rate
    }
}
