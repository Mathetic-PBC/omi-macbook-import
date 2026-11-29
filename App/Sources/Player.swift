import AVFoundation
import Foundation
import OpusAudio

/// Plays a recording, or one stretch of it, through the Mac's speakers.
///
/// The audio is the pendant's own Ogg Opus, which macOS doesn't play by
/// itself, so it is decoded here a few seconds at a time and handed to the
/// audio engine as it goes. Nothing is decoded ahead of what is about to be
/// heard, so an hour-long recording costs no more memory than a short one.
@MainActor
final class Player: ObservableObject {
    static let shared = Player()

    struct Key: Equatable {
        var file: String
        var start: Double
    }

    /// What is playing now, by the recording and where it was started from.
    @Published private(set) var now: Key?

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var feeding: Task<Void, Never>?
    private var generation = 0

    private init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    /// The whole recording is playing.
    func isPlaying(_ file: String) -> Bool { now == Key(file: file, start: 0) }
    func isPlaying(_ file: String, at start: Double) -> Bool { now == Key(file: file, start: start) }

    /// Plays from `start` to `end` (or to the end of the file); pressed
    /// again on what is playing, stops it.
    func toggle(_ url: URL, file: String, from start: Double, to end: Double?) {
        let key = Key(file: file, start: start)
        let wasPlaying = now == key
        stop()
        guard !wasPlaying else { return }
        generation += 1
        let mine = generation
        now = key
        let node = node, format = format
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            Log.write("player: \(error)")
            now = nil
            return
        }
        node.play()
        feeding = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let opus = try OpusFile(url: url, sampleRate: 16_000)
                let last = min(end ?? opus.info.duration, opus.info.duration)
                var position = max(0, start)
                while position < last, !Task.isCancelled {
                    let until = min(last, position + 5)
                    let samples = try opus.read(seconds: position..<until)
                    guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { break }
                    buffer.frameLength = AVAudioFrameCount(samples.count)
                    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
                    // Waits until this stretch has been heard before decoding the next.
                    await node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack)
                    position = until
                }
            } catch {
                Log.write("player: \(error)")
            }
            await self?.finished(mine)
        }
    }

    func stop() {
        feeding?.cancel()
        feeding = nil
        node.stop()
        now = nil
    }

    private func finished(_ mine: Int) {
        guard mine == generation else { return }
        now = nil
    }
}
