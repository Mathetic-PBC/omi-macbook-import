import Accelerate
import Foundation
import OmiSpeech

// Runs the speech pipeline on recordings and writes what it found as JSON,
// with the measurements the app does not keep: the level of every turn,
// band energies every half second, and (with --turn-prints) a voiceprint
// for every turn. For measuring on real pendant audio; the app never runs it.
//
//     swift run -c release speech-probe --out DIR [--turn-prints]
//         [--threshold 0.6] [--no-words] FILE...

struct Output: Codable {
    struct Speaker: Codable {
        var index: Int
        var seconds: Double
        var embedding: [Float]
        var decibels: Double?
        var sample: ClosedRange<Double>?
        var wearer: Bool
    }
    struct Turn: Codable {
        var speaker: Int
        var start: Double
        var end: Double
        /// RMS of the turn before any gain, dB relative to full scale.
        var decibels: Double
        /// 90th percentile of the turn's 20 ms frame levels, dB.
        var loud: Double
        var embedding: [Float]?
    }
    struct Block: Codable {
        /// Start, seconds; blocks are half a second.
        var start: Double
        var decibels: Double
        /// Log energy in 16 bands of 500 Hz, 0 to 8 kHz.
        var bands: [Float]
        /// Spectral flatness (geometric over arithmetic mean of the power), 0...1.
        var flatness: Float
    }
    var file: String
    var duration: Double
    var speechDecibels: Double
    var gain: Float
    var speakers: [Speaker]
    var turns: [Turn]
    var words: [Word]
    var blocks: [Block]
    var sound: SoundTraits
    var seconds: Double
    var peakFootprintMB: Double
}

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func take(_ flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}
@MainActor func has(_ flag: String) -> Bool {
    guard let index = arguments.firstIndex(of: flag) else { return false }
    arguments.remove(at: index)
    return true
}

let outFolder = URL(fileURLWithPath: take("--out") ?? ".")
let threshold = take("--threshold").flatMap(Double.init)
let turnPrints = has("--turn-prints")
let noWords = has("--no-words")
let vocabulary = take("--vocabulary").map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
let boost = take("--boost").flatMap(Double.init)
let similarity = take("--similarity").flatMap(Double.init)
let language = take("--language")
let leastScore = take("--least-score").flatMap(Double.init)
let online = has("--online")
let files = arguments.map { URL(fileURLWithPath: $0) }
try FileManager.default.createDirectory(at: outFolder, withIntermediateDirectories: true)

func decibels(_ rms: Float) -> Double { 20 * log10(Double(max(rms, 1e-7))) }

/// Level of a stretch, and the 90th percentile of its 20 ms frames.
func level(_ samples: [Float]) -> (Double, Double) {
    guard !samples.isEmpty else { return (-140, -140) }
    var rms: Float = 0
    vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
    var frames: [Double] = []
    var index = 0
    while index + 320 <= samples.count {
        var one: Float = 0
        samples.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + index, 1, &one, 320) }
        frames.append(decibels(one))
        index += 320
    }
    frames.sort()
    let loud = frames.isEmpty ? decibels(rms) : frames[min(frames.count - 1, Int(Double(frames.count) * 0.9))]
    return (decibels(rms), loud)
}

let fftLength = 512
let setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(fftLength), .FORWARD)!
var window = [Float](repeating: 0, count: fftLength)
vDSP_hann_window(&window, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))

/// Power spectrum of 512 samples (257 bins, 31.25 Hz apart).
@MainActor func spectrum(_ frame: ArraySlice<Float>) -> [Float] {
    var input = [Float](frame)
    vDSP_vmul(input, 1, window, 1, &input, 1, vDSP_Length(fftLength))
    var evens = stride(from: 0, to: fftLength, by: 2).map { input[$0] }
    var odds = stride(from: 1, to: fftLength, by: 2).map { input[$0] }
    var realOut = [Float](repeating: 0, count: fftLength / 2)
    var imagOut = [Float](repeating: 0, count: fftLength / 2)
    vDSP_DFT_Execute(setup, &evens, &odds, &realOut, &imagOut)
    var power = [Float](repeating: 0, count: fftLength / 2 + 1)
    power[0] = realOut[0] * realOut[0]
    power[fftLength / 2] = imagOut[0] * imagOut[0]
    for bin in 1..<(fftLength / 2) { power[bin] = realOut[bin] * realOut[bin] + imagOut[bin] * imagOut[bin] }
    return power
}

@MainActor func blocks(of source: any SampleSource) throws -> [Output.Block] {
    var result: [Output.Block] = []
    let block = 8_000
    var start = 0
    while start + block <= source.sampleCount {
        let samples = try source.samples(start..<(start + block))
        let (db, _) = level(samples)
        var bands = [Double](repeating: 0, count: 16)
        var logSum = 0.0, linSum = 0.0, count = 0.0
        var frames = 0
        var offset = 0
        while offset + fftLength <= samples.count {
            let power = spectrum(samples[offset..<(offset + fftLength)])
            for bin in 1..<256 {
                bands[min(15, bin / 16)] += Double(power[bin])
                logSum += log(Double(power[bin]) + 1e-12)
                linSum += Double(power[bin])
                count += 1
            }
            frames += 1
            offset += 256
        }
        let flatness = count > 0 && linSum > 0 ? exp(logSum / count) / (linSum / count) : 0
        result.append(Output.Block(
            start: Double(start) / 16_000, decibels: db,
            bands: bands.map { Float(10 * log10($0 / Double(max(1, frames)) + 1e-12)) }, flatness: Float(flatness)))
        start += block
    }
    return result
}

var configuration = SpeechPipeline.Configuration()
configuration.offline = true
if let threshold { configuration.clusteringThreshold = threshold }
if let vocabulary { configuration.vocabulary = vocabulary }
if noWords { configuration.transcribeWords = false }
if let boost { configuration.vocabularyBoost = boost }
if let similarity { configuration.vocabularySimilarity = similarity }
if let language { configuration.language = language }
if let leastScore { configuration.vocabularyLeastScore = leastScore }
if online { configuration.offline = false }
let pipeline = SpeechPipeline(configuration: configuration)

let sources = try files.map { try openAudioFile($0) }
let began = Date()
let transcripts = try await pipeline.transcribe(sources)
let elapsed = Date().timeIntervalSince(began)

for (index, url) in files.enumerated() {
    let source = sources[index]
    let transcript = transcripts[index]
    let (speech, _) = try SpeechLevel.measure(source)
    var turns: [Output.Turn] = []
    for turn in transcript.turns {
        let samples = try source.samples(Int(turn.start * 16_000)..<Int(turn.end * 16_000))
        let (db, loud) = level(samples)
        turns.append(Output.Turn(speaker: turn.speaker, start: turn.start, end: turn.end, decibels: db, loud: loud))
    }
    if turnPrints {
        let spans = turns.indices.filter { turns[$0].end - turns[$0].start >= 1.0 }
        if !spans.isEmpty {
            let prints = try await pipeline.embeddings(
                of: source, spans: spans.map { turns[$0].start..<turns[$0].end })
            for (position, turn) in spans.enumerated() { turns[turn].embedding = prints[position] }
        }
    }
    let output = Output(
        file: url.lastPathComponent, duration: source.duration, speechDecibels: speech,
        gain: try SpeechLevel.gain(for: source),
        speakers: transcript.speakers.map {
            .init(index: $0.index, seconds: $0.speechSeconds, embedding: $0.embedding, decibels: $0.decibels,
                  sample: $0.sample, wearer: $0.wearer)
        },
        turns: turns, words: transcript.words, blocks: try blocks(of: source), sound: transcript.sound,
        seconds: transcript.statistics.totalSeconds,
        peakFootprintMB: Double(ProcessMemory.current().peakFootprint) / 1_048_576)
    let encoder = JSONEncoder()
    let name = url.deletingPathExtension().lastPathComponent + ".json"
    try encoder.encode(output).write(to: outFolder.appendingPathComponent(name))
    print("\(url.lastPathComponent): \(Int(source.duration)) s, \(transcript.speakers.count) speakers "
        + transcript.speakers.map { "\(Int($0.speechSeconds))" }.joined(separator: "/")
        + ", \(transcript.words.count) words"
        + (transcript.speakers.contains(where: \.wearer) ? ", wearer S\(transcript.speakers.firstIndex(where: \.wearer)!)" : "")
        + (transcript.sound.media ? ", MEDIA" : ""))
}
let memory = ProcessMemory.current()
print(String(format: "%.1f s for %.0f s of audio; peak footprint %.0f MB", elapsed,
             sources.reduce(0) { $0 + $1.duration }, Double(memory.peakFootprint) / 1_048_576))
