import Foundation

// The whole boundary of the library is in this file and in
// `SpeechPipeline.swift` and `Voiceprints.swift`: plain structs in, plain
// structs out. Nothing here names a FluidAudio type.

/// One word of the transcript and when it was said, in seconds from the
/// start of the recording.
public struct Word: Sendable, Codable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double
    /// The recogniser's own confidence, 0...1 (lowest of the word's pieces).
    public var confidence: Float
    /// Index into `Transcript.speakers`, or -1 when the recording was not
    /// diarized. Filled in when words and turns are put together.
    public var speaker: Int

    public init(text: String, start: Double, end: Double, confidence: Float, speaker: Int = -1) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
        self.speaker = speaker
    }
}

/// One stretch in which one speaker is talking.
public struct SpeakerTurn: Sendable, Codable, Equatable {
    /// Index into `Transcript.speakers`. Only meaningful inside one recording.
    public var speaker: Int
    public var start: Double
    public var end: Double

    public init(speaker: Int, start: Double, end: Double) {
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// One speaker of one recording: how much they said and what their voice
/// looks like as a vector, for matching against stored voiceprints.
public struct RecordingSpeaker: Sendable, Codable, Equatable {
    public var index: Int
    /// Seconds of this speaker's turns.
    public var speechSeconds: Double
    /// Voice embedding, length `SpeechPipeline.embeddingDimension`, scaled to
    /// unit length. Empty when the recording had too little of this voice.
    public var embedding: [Float]
    /// Median level of this speaker's turns, dB relative to full scale,
    /// as the pendant recorded it.
    public var decibels: Double?
    /// The middle of this speaker's longest turn, at most ten seconds: where
    /// to hear them alone.
    public var sample: ClosedRange<Double>?
    /// Much louder than anyone else: the pendant's wearer (see `SoundTraits`).
    public var wearer = false

    public init(index: Int, speechSeconds: Double, embedding: [Float]) {
        self.index = index
        self.speechSeconds = speechSeconds
        self.embedding = embedding
    }
}

/// A run of words by one speaker: the unit the app shows and plays.
public struct Utterance: Sendable, Codable, Equatable {
    /// Index into `Transcript.speakers`, or -1 when no turn covers the words.
    public var speaker: Int
    public var start: Double
    public var end: Double
    public var text: String

    public init(speaker: Int, start: Double, end: Double, text: String) {
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
    }
}

/// How long each stage took and how much memory the process reached.
public struct RunStatistics: Sendable, Codable {
    public var audioSeconds: Double = 0
    public var decodeSeconds: Double = 0
    public var diarizerLoadSeconds: Double = 0
    public var diarizeSeconds: Double = 0
    public var asrLoadSeconds: Double = 0
    public var transcribeSeconds: Double = 0
    public var totalSeconds: Double = 0
    /// Pieces the recording was cut into for transcription.
    public var pieces: Int = 0
    /// Highest memory footprint of the process so far, in bytes (what
    /// Activity Monitor calls Memory and `/usr/bin/time -l` calls peak
    /// memory footprint).
    public var peakFootprintBytes: UInt64 = 0
    /// Footprint after each stage, for seeing which stage sets the peak.
    public var footprintAfterDiarizerBytes: UInt64 = 0
    public var footprintAfterASRBytes: UInt64 = 0
    /// Footprint, and the peak up to then, at each step of the run.
    public var memory: [MemoryPoint] = []

    public struct MemoryPoint: Sendable, Codable {
        public var step: String
        public var footprintBytes: UInt64
        public var peakBytes: UInt64
    }

    public init() {}

    /// Seconds of audio processed per second of wall time, loading included.
    public var speed: Double { totalSeconds > 0 ? audioSeconds / totalSeconds : 0 }
}

/// Everything the pipeline says about one recording.
public struct Transcript: Sendable, Codable {
    public var duration: Double
    public var utterances: [Utterance]
    public var speakers: [RecordingSpeaker]
    public var words: [Word]
    public var turns: [SpeakerTurn]
    /// Levels, the wearer, and whether it is likely TV or film.
    public var sound: SoundTraits
    public var statistics: RunStatistics

    public init(
        duration: Double, utterances: [Utterance], speakers: [RecordingSpeaker], words: [Word],
        turns: [SpeakerTurn], sound: SoundTraits = SoundTraits(), statistics: RunStatistics
    ) {
        self.duration = duration
        self.utterances = utterances
        self.speakers = speakers
        self.words = words
        self.turns = turns
        self.sound = sound
        self.statistics = statistics
    }
}

/// Anything that can hand out 16 kHz mono samples a piece at a time.
/// `OpusFile` and `AudioFileSource` conform; so can an array.
public protocol SampleSource: Sendable {
    /// Samples per second. The pipeline needs 16 000.
    var sampleRate: Int { get }
    var sampleCount: Int { get }
    /// Writes `count` samples starting at `offset`; silence past the end.
    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws
}

extension SampleSource {
    public var duration: Double { Double(sampleCount) / Double(sampleRate) }

    /// The samples of `range`, cut to the source.
    public func samples(_ range: Range<Int>) throws -> [Float] {
        let lower = max(0, range.lowerBound)
        let upper = min(sampleCount, range.upperBound)
        guard upper > lower else { return [] }
        var result = [Float](repeating: 0, count: upper - lower)
        try result.withUnsafeMutableBufferPointer { buffer in
            try copySamples(into: buffer.baseAddress!, offset: lower, count: upper - lower)
        }
        return result
    }
}

/// Samples already in memory.
public struct ArraySampleSource: SampleSource {
    public let sampleRate: Int
    public let samples: [Float]

    public init(samples: [Float], sampleRate: Int = 16_000) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var sampleCount: Int { samples.count }

    public func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        let lower = max(0, offset)
        let upper = min(samples.count, offset + count)
        guard upper > lower else { return }
        samples.withUnsafeBufferPointer { source in
            (destination + (lower - offset)).update(from: source.baseAddress! + lower, count: upper - lower)
        }
    }
}

public enum SpeechPipelineError: Error, CustomStringConvertible, Sendable {
    case wrongSampleRate(Int)
    case unreadableAudio(String)
    case modelsUnavailable(String)

    public var description: String {
        switch self {
        case .wrongSampleRate(let rate): return "The pipeline needs 16 kHz audio, got \(rate) Hz"
        case .unreadableAudio(let why): return "Could not read the audio: \(why)"
        case .modelsUnavailable(let why): return "Models are not available: \(why)"
        }
    }
}
