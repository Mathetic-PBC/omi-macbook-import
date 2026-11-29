import Accelerate
import Foundation

/// A source played louder or quieter by a fixed factor, kept within -1...1.
struct GainSource: SampleSource {
    let base: any SampleSource
    let gain: Float
    var sampleRate: Int { base.sampleRate }
    var sampleCount: Int { base.sampleCount }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        try base.copySamples(into: destination, offset: offset, count: count)
        guard count > 0, gain != 1 else { return }
        var factor = gain
        vDSP_vsmul(destination, 1, &factor, destination, 1, vDSP_Length(count))
        var low: Float = -1
        var high: Float = 1
        vDSP_vclip(destination, 1, &low, &high, destination, 1, vDSP_Length(count))
    }
}

/// How loud the speech in a recording is, and the gain that brings it to
/// the level the models were trained around.
public enum SpeechLevel {
    /// Level aimed for: the loud half-seconds of the recording at -23 dB
    /// relative to full scale.
    public static let targetDecibels = -23.0

    /// Level, in dB relative to full scale, of the loudest twentieth of the
    /// recording's half-second blocks (their RMS): roughly the level of its
    /// speech, whatever share of the recording is silence. Reads the whole
    /// source once, half a minute at a time.
    public static func measure(_ source: any SampleSource) throws -> (speechDecibels: Double, peak: Float) {
        let block = source.sampleRate / 2
        var levels: [Float] = []
        var peak: Float = 0
        var position = 0
        while position < source.sampleCount {
            let samples = try source.samples(position..<min(source.sampleCount, position + 60 * block))
            guard !samples.isEmpty else { break }
            var start = 0
            while start + block <= samples.count {
                var rms: Float = 0
                var top: Float = 0
                samples.withUnsafeBufferPointer { buffer in
                    vDSP_rmsqv(buffer.baseAddress! + start, 1, &rms, vDSP_Length(block))
                    vDSP_maxmgv(buffer.baseAddress! + start, 1, &top, vDSP_Length(block))
                }
                levels.append(rms)
                peak = max(peak, top)
                start += block
            }
            position += samples.count
        }
        guard !levels.isEmpty else { return (-120, peak) }
        levels.sort()
        let loud = levels[min(levels.count - 1, Int(Double(levels.count) * 0.95))]
        return (20 * log10(Double(max(loud, 1e-6))), peak)
    }

    /// The factor that brings the recording's speech to `targetDecibels`,
    /// never more than 40 dB up and never so much that many samples clip.
    public static func gain(for source: any SampleSource) throws -> Float {
        let (speech, peak) = try measure(source)
        guard speech > -100 else { return 1 }
        var decibels = min(40, targetDecibels - speech)
        if peak > 0 {
            // Allow the very loudest moments 6 dB over full scale (they are clipped).
            decibels = min(decibels, 20 * log10(Double(2 / peak)))
        }
        return Float(pow(10, decibels / 20))
    }
}
