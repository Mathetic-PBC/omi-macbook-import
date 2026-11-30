import Foundation

/// Recording in, transcript with speakers out.
///
/// ```swift
/// let pipeline = SpeechPipeline(configuration: .init())
/// let transcript = try await pipeline.transcribe(try openAudioFile(url))
/// for utterance in transcript.utterances { ... }
/// let matches = VoiceprintMatcher().match(transcript.speakers, to: storedVoiceprints)
/// ```
///
/// Meant to run in a short-lived helper process: models are loaded when a
/// call needs them and let go when it returns.
public struct SpeechPipeline: Sendable {

    /// Length of `RecordingSpeaker.embedding` and `Voiceprint.embedding`.
    public static let embeddingDimension = 256

    /// The model the embeddings come from: the embedding network of
    /// pyannote's community-1 pipeline as converted by FluidInference, at
    /// the revision FluidAudio 0.18.5 pins. Stored with every voiceprint;
    /// change it if the diarizer model ever changes, because distances
    /// between embeddings of different models mean nothing.
    public static let embeddingModel = "FluidInference/speaker-diarization-coreml@df2625ac/Embedding"

    public enum RecognitionModel: String, Sendable, CaseIterable, Codable {
        /// Parakeet TDT 0.6B v2, English.
        case parakeetV2 = "v2"
        /// Parakeet TDT 0.6B v3, 25 European languages.
        case parakeetV3 = "v3"
        /// A further-trained v3; same languages.
        case parakeetUltra = "ultra"
        /// v3 re-trained with 2-bit weights; the small download.
        case parakeetRedux = "redux"
        /// Quantisation-aware re-training of v3, English.
        case phonon2 = "phonon2"
        /// Multilingual v3-family model whose encoder runs on CPU/GPU.
        case phonon25 = "phonon25"
        /// Post-training of v3, English, verbatim.
        case bark3 = "bark3"
        /// As bark3 with fillers and false starts dropped.
        case bark3Clean = "bark3-clean"
        /// Parakeet TDT-CTC 110M: the small model.
        case parakeet110m = "110m"
    }

    public enum ComputeUnits: String, Sendable, CaseIterable, Codable {
        case cpuOnly = "cpu"
        case cpuAndGPU = "gpu"
        case cpuAndNeuralEngine = "ane"
        case all
    }

    public enum Loading: String, Sendable, Codable {
        /// Diarizer first, then let it go and load the recogniser: the two
        /// are never in memory together. Slightly slower.
        case oneAtATime = "sequential"
        /// Both loaded for the whole call.
        case together
    }

    public struct Configuration: Sendable {
        public var recognitionModel: RecognitionModel = .parakeetV3
        /// Compute units for the recogniser; nil is FluidAudio's own choice
        /// (Neural Engine, with the front end on the CPU).
        public var recognitionComputeUnits: ComputeUnits?
        /// Compute units for the recogniser's encoder alone; nil follows
        /// `recognitionComputeUnits`.
        public var recognitionEncoderComputeUnits: ComputeUnits?
        /// 15 s windows decoded at once inside a piece. Measured on an hour:
        /// 1 takes 40 s, 2 takes 29 s, 4 takes 21 s, at the same memory.
        public var recognitionConcurrency = 4
        /// Compute units for the diarizer. The Neural Engine is both the
        /// fastest and the smallest here: with the GPU allowed (FluidAudio's
        /// own default, `.all`), loading alone reaches about 650 MB.
        public var diarizerComputeUnits: ComputeUnits? = .cpuAndNeuralEngine
        /// 10 s windows per diarizer model call (1...32). Sets its peak
        /// memory, not its output or (on the Neural Engine) its speed:
        /// an hour peaks at 251 MB with 1, 309 MB with 8, 623 MB with 32.
        public var diarizerBatchSize = 1
        /// Step between diarizer windows as a fraction of their 10 s.
        public var diarizerStepRatio = 0.2
        /// Where to cut the clustering tree: larger merges more voices.
        public var clusteringThreshold = 0.6
        public var speakerCount: Int?
        public var minimumSpeakers: Int?
        public var maximumSpeakers: Int?
        /// One speaker at a time in the turns (overlaps trimmed).
        public var exclusiveTurns = true
        /// Turn diarization off: every word gets speaker -1.
        public var diarize = true
        public var loading: Loading = .oneAtATime
        /// Length of the pieces a long recording is transcribed in. Pieces
        /// are cut in silences, and only one piece of audio is in memory at
        /// a time (19 MB for 300 s). Word error rate did not move between
        /// one piece for the hour and 60 s pieces (16.4-16.7 %).
        public var pieceSeconds: Double = 300
        /// Recordings longer than this are diarized in pieces of this
        /// length whose speakers are then linked by voice; shorter ones
        /// are clustered whole, which labels words a little better. The
        /// memory of clustering whole grows with length: 243 MB for one
        /// hour, 565 MB for two, 857 MB for three, against 231 MB for
        /// three hours in one-hour pieces (8.6 % of words with the wrong
        /// speaker instead of 7.4 %). Nil always clusters whole.
        public var diarizationPieceSeconds: Double? = 3_600
        /// Root folder for model files. Nil is FluidAudio's default,
        /// `~/Library/Application Support/FluidAudio/Models`.
        public var modelsDirectory: URL?
        /// Never download: fail if a model is not already on disk.
        public var offline = false
        /// A pause this long ends an utterance.
        public var utterancePause: Double = 1.5
        /// Bring each recording's speech to a standard level before the
        /// models hear it (see `SpeechLevel`). Costs one extra decode of
        /// the recording, about two seconds per hour. Measured: a
        /// recording 20 dB too quiet went from 47.6 % of words wrong to
        /// 27.8 %; one at an ordinary level did not change (16.7 to 16.3 %).
        public var normalizeLevel = true
        /// Custom words the recogniser should prefer (names, terms). Empty
        /// loads nothing more; otherwise a second model of about 100 MB
        /// listens for them (see `Recognizer`).
        public var vocabulary: [String] = []
        /// How much a custom word is favoured over what the recogniser heard
        /// (FluidAudio's context-biasing weight; its default is 4.5).
        public var vocabularyBoost = 3.0
        /// How alike in spelling a heard word and a custom word must be
        /// before one may replace the other, 0...1.
        public var vocabularySimilarity = 0.5
        /// And how well the custom word has to fit the sound, boost
        /// included, before it goes in. With six custom words, on 34
        /// minutes of the pendant's recordings, the boost and similarity
        /// above put in "Mathetic" for "methodic" (score 0.8), "Anthropic"
        /// for a misheard "anthropics" (-0.1), and 18 wrong ones
        /// ("Hamming" for "having", "coming", "talking"; "Claude" for
        /// "sure", "else"), all at -1.6 or lower. Over 2.3 hours a floor of
        /// -1.0 still let "Claude" in for a correct "club" (-0.9). At a
        /// boost of 0, FluidAudio's setting for dictation, nothing went in,
        /// not even "Mathetic". One clearly right one is thin evidence.
        public var vocabularyLeastScore = -0.5
        /// A language code ("en", "ru", …). Parakeet v3 is then kept to that
        /// language's alphabet; it has no way to be held to one language.
        public var language: String?
        /// Transcribe the words; off finds only who spoke when.
        public var transcribeWords = true

        public init() {}
    }

    public var configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Where a run has got to, for a progress bar.
    public struct Progress: Sendable {
        public enum Stage: Sendable { case findingSpeakers, transcribing }
        public var stage: Stage
        /// Which recording of the queue, from 0.
        public var recording: Int
        /// How far through that recording this stage is, 0...1.
        public var fraction: Double
    }

    /// Transcribes one recording.
    public func transcribe(
        _ source: any SampleSource, progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> Transcript {
        try await transcribe([source], progress: progress)[0]
    }

    /// Transcribes a queue of recordings, loading each model once: first
    /// the speakers of every recording, then the words of every recording.
    /// Cancelling the task stops it between pieces.
    public func transcribe(
        _ sources: [any SampleSource], progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> [Transcript] {
        for source in sources where source.sampleRate != 16_000 {
            throw SpeechPipelineError.wrongSampleRate(source.sampleRate)
        }
        let raw = sources
        var sources = sources
        if configuration.normalizeLevel {
            sources = try sources.map { GainSource(base: $0, gain: try SpeechLevel.gain(for: $0)) }
        }
        FluidSetup.apply(offline: configuration.offline)
        let clock = ContinuousClock()
        let began = clock.now
        var statistics = sources.map { source -> RunStatistics in
            var one = RunStatistics()
            one.audioSeconds = source.duration
            return one
        }
        var diarized = [Diarizer.Output?](repeating: nil, count: sources.count)
        var words = [[Word]](repeating: [], count: sources.count)

        var diarizer: Diarizer?
        var recognizer: Recognizer?
        var diarizerLoad = 0.0
        var recognizerLoad = 0.0
        var trace: [RunStatistics.MemoryPoint] = []
        func mark(_ step: String) {
            let memory = ProcessMemory.current()
            trace.append(.init(step: step, footprintBytes: memory.footprint, peakBytes: memory.peakFootprint))
        }
        mark("start")

        func loadDiarizer() async throws {
            guard configuration.diarize, diarizer == nil else { return }
            let start = clock.now
            diarizer = try await Diarizer(configuration: configuration)
            diarizerLoad = seconds(clock.now - start)
            mark("diarizer loaded")
        }
        func loadRecognizer() async throws {
            guard recognizer == nil else { return }
            let start = clock.now
            recognizer = try await Recognizer(configuration: configuration)
            recognizerLoad = seconds(clock.now - start)
            mark("recogniser loaded")
        }

        if configuration.loading == .together {
            try await loadDiarizer()
            try await loadRecognizer()
        }

        // Stage 1: who spoke when.
        if configuration.diarize {
            try await loadDiarizer()
            for (index, source) in sources.enumerated() {
                try Task.checkCancellation()
                let start = clock.now
                diarized[index] = try await diarize(source, with: diarizer!) { fraction in
                    progress?(Progress(stage: .findingSpeakers, recording: index, fraction: fraction))
                }
                statistics[index].diarizeSeconds = seconds(clock.now - start)
                statistics[index].footprintAfterDiarizerBytes = ProcessMemory.current().footprint
                mark("diarized")
            }
            if configuration.loading == .oneAtATime {
                diarizer?.unload()
                diarizer = nil
                mark("diarizer released")
            }
        }

        // Stage 2: the words.
        if configuration.transcribeWords { try await loadRecognizer() }
        for (index, source) in sources.enumerated() where configuration.transcribeWords {
            let start = clock.now
            let cuts = try PiecePlanner.cuts(
                duration: source.duration, pieceSeconds: configuration.pieceSeconds,
                turns: diarized[index]?.turns ?? [], source: source)
            let bounds = [0.0] + cuts + [source.duration]
            for piece in 0..<(bounds.count - 1) {
                let first = Int(bounds[piece] * 16_000)
                let end = piece == bounds.count - 2 ? source.sampleCount : Int(bounds[piece + 1] * 16_000)
                try Task.checkCancellation()
                let samples = try source.samples(first..<end)
                words[index] += try await recognizer!.transcribe(samples, offset: Double(first) / 16_000)
                progress?(
                    Progress(stage: .transcribing, recording: index, fraction: Double(end) / Double(max(1, source.sampleCount))))
            }
            statistics[index].pieces = bounds.count - 1
            statistics[index].transcribeSeconds = seconds(clock.now - start)
            statistics[index].footprintAfterASRBytes = ProcessMemory.current().footprint
            mark("transcribed")
        }
        await recognizer?.unload()
        recognizer = nil
        diarizer?.unload()
        diarizer = nil
        mark("all released")

        // Stage 3: put them together.
        let total = seconds(clock.now - began)
        let peak = ProcessMemory.current().peakFootprint
        return try sources.indices.map { index in
            var output = diarized[index] ?? Diarizer.Output(turns: [], speakers: [])
            let speakers = TranscriptBuilder.speakers(of: words[index], turns: output.turns)
            var labelled = words[index]
            for position in labelled.indices { labelled[position].speaker = speakers[position] }
            let sound = try SoundMeasure.traits(of: raw[index], turns: output.turns, words: labelled, speakers: &output.speakers)
            var one = statistics[index]
            one.diarizerLoadSeconds = diarizerLoad
            one.asrLoadSeconds = recognizerLoad
            one.totalSeconds = sources.count == 1 ? total : one.diarizeSeconds + one.transcribeSeconds
            one.peakFootprintBytes = peak
            one.memory = trace
            return Transcript(
                duration: sources[index].duration,
                utterances: TranscriptBuilder.utterances(
                    words: labelled, speakers: speakers, maxPause: configuration.utterancePause),
                speakers: output.speakers, words: labelled, turns: output.turns, sound: sound, statistics: one)
        }
    }

    /// The voice of given stretches of a recording, one unit-length
    /// embedding per span: for naming a speaker from a stretch the user
    /// picked, or re-checking a turn. Loads only the diarizer's models.
    public func embeddings(of source: any SampleSource, spans: [Range<Double>]) async throws -> [[Float]] {
        FluidSetup.apply(offline: configuration.offline)
        let diarizer = try await Diarizer(configuration: configuration)
        defer { diarizer.unload() }
        return try await diarizer.embed(source, spans: spans)
    }

    // MARK: - Diarization, whole or in pieces

    private func diarize(
        _ source: any SampleSource, with diarizer: Diarizer, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Diarizer.Output {
        guard let pieceSeconds = configuration.diarizationPieceSeconds, source.duration > pieceSeconds * 1.05 else {
            return try await diarizer.diarize(source, progress: progress)
        }
        // Pieces cut at quiet moments, each diarized alone, then their
        // speakers linked by voice.
        let cuts = try PiecePlanner.cuts(duration: source.duration, pieceSeconds: pieceSeconds, turns: [], source: source)
        let bounds = [0.0] + cuts + [source.duration]
        var linker = SpeakerLinker(matcher: VoiceprintMatcher())
        var turns: [SpeakerTurn] = []
        for piece in 0..<(bounds.count - 1) {
            let first = Int(bounds[piece] * 16_000)
            let end = piece == bounds.count - 2 ? source.sampleCount : Int(bounds[piece + 1] * 16_000)
            try Task.checkCancellation()
            let window = WindowSource(base: source, first: first, sampleCount: end - first)
            let total = Double(max(1, source.sampleCount))
            let output = try await diarizer.diarize(window) { fraction in
                progress((Double(first) + fraction * Double(end - first)) / total)
            }
            let global = linker.link(output.speakers)
            let offset = Double(first) / 16_000
            for turn in output.turns {
                turns.append(SpeakerTurn(speaker: global[turn.speaker], start: turn.start + offset, end: turn.end + offset))
            }
        }
        return Diarizer.Output(turns: turns, speakers: linker.speakers)
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

extension SampleSource {
    /// The stretch `from ..< to` (seconds) of this source as a source of its
    /// own, whose time starts at 0. Nothing is copied.
    public func window(from: Double, to: Double) throws -> any SampleSource {
        let first = max(0, Int(from * Double(sampleRate)))
        let end = min(sampleCount, Int(to * Double(sampleRate)))
        guard end > first else { throw SpeechPipelineError.unreadableAudio("the stretch \(from)-\(to) s is empty") }
        return WindowSource(base: self, first: first, sampleCount: end - first)
    }
}

/// A stretch of another source, seen as a source of its own.
struct WindowSource: SampleSource {
    let base: any SampleSource
    let first: Int
    let sampleCount: Int
    var sampleRate: Int { base.sampleRate }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        let lower = max(0, offset)
        let upper = min(sampleCount, offset + count)
        guard upper > lower else { return }
        try base.copySamples(into: destination + (lower - offset), offset: first + lower, count: upper - lower)
    }
}

/// Gives the speakers of successive pieces of one recording a common
/// numbering, by matching each piece's voices to the ones heard so far.
struct SpeakerLinker {
    let matcher: VoiceprintMatcher
    private(set) var speakers: [RecordingSpeaker] = []
    private var prints: [Voiceprint] = []

    init(matcher: VoiceprintMatcher) {
        self.matcher = matcher
    }

    /// Returns, for each speaker of the piece, its index in the recording.
    mutating func link(_ piece: [RecordingSpeaker]) -> [Int] {
        // Inside one recording the room and the microphone are the same,
        // so a looser rule than for stored voiceprints does well: no
        // minimum of speech and no margin.
        var loose = matcher
        loose.minimumSpeechSeconds = 0
        loose.margin = 0
        loose.acceptDistance = 0.50
        let matches = loose.match(piece, to: prints)
        var result: [Int] = []
        for (speaker, match) in zip(piece, matches) {
            if let identifier = match.voiceprintID, let index = Int(identifier) {
                prints[index] = matcher.updated(prints[index], with: speaker)
                speakers[index].speechSeconds += speaker.speechSeconds
                speakers[index].embedding = prints[index].embedding
                result.append(index)
            } else {
                let index = speakers.count
                speakers.append(
                    RecordingSpeaker(index: index, speechSeconds: speaker.speechSeconds, embedding: speaker.embedding))
                prints.append(
                    Voiceprint(id: String(index), embedding: speaker.embedding, speechSeconds: speaker.speechSeconds))
                result.append(index)
            }
        }
        return result
    }
}
