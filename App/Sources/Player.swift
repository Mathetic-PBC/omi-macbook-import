import AVFoundation
import Foundation
import OpusAudio

/// Plays a conversation, or a stretch of one recording, through the Mac's
/// speakers. One thing plays at a time.
///
/// The rule the window follows: what plays belongs to what is selected. It
/// stops when the selection moves, when its conversation leaves the list
/// (moved to the Trash, set aside, filtered out) and when its audio is no
/// longer in the folder. Selecting never starts playback; only Play or a
/// line's time does.
///
/// The audio is the pendant's own Ogg Opus, which macOS doesn't play by
/// itself, so it is decoded here a few seconds at a time and handed to the
/// audio engine as it goes, two pieces ahead at most.
@MainActor
final class Player: ObservableObject {
    static let shared = Player()

    /// One recording, from a point to a point (nil: its end).
    struct Stretch: Equatable {
        var url: URL
        var file: String
        var from: Double
        var to: Double?
    }

    /// What is playing: a conversation's id, or a sample's.
    @Published private(set) var owner: String?
    @Published private(set) var paused = false
    /// The recording being heard and how far into it, four times a second.
    @Published private(set) var file: String?
    @Published private(set) var seconds: Double = 0

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var feeding: Task<Void, Never>?
    private var ticker: Timer?
    private var generation = 0
    private var files: Set<String> = []
    /// Where each scheduled piece starts, in samples since play, and what it is.
    private var marks: [(sample: Int64, file: String, seconds: Double)] = []

    private init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func isPlaying(_ owner: String) -> Bool { self.owner == owner && !paused }

    /// Starts these stretches in order, after stopping whatever was playing.
    func play(_ stretches: [Stretch], owner: String) {
        stop()
        guard !stretches.isEmpty else { return }
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            Log.write("player: \(error)")
            return
        }
        generation += 1
        let mine = generation
        self.owner = owner
        files = Set(stretches.map(\.file))
        file = stretches[0].file
        seconds = stretches[0].from
        node.play()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        let node = node, format = format
        feeding = Task.detached(priority: .userInitiated) { [weak self] in
            let (played, done) = AsyncStream<Void>.makeStream()
            var waiting = played.makeAsyncIterator()
            var inFlight = 0
            var sample: Int64 = 0
            do {
                outer: for stretch in stretches {
                    let opus = try OpusFile(url: stretch.url, sampleRate: 16_000)
                    let last = min(stretch.to ?? opus.info.duration, opus.info.duration)
                    var position = max(0, stretch.from)
                    while position < last {
                        if Task.isCancelled { break outer }
                        let until = min(last, position + 5)
                        let samples = try opus.read(seconds: position..<until)
                        guard !samples.isEmpty,
                              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
                        else { break }
                        buffer.frameLength = AVAudioFrameCount(samples.count)
                        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
                        let mark = (sample, stretch.file, position)
                        await self?.marked(mark, mine)
                        if Task.isCancelled { break outer }
                        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in done.yield() }
                        sample += Int64(samples.count)
                        inFlight += 1
                        if inFlight >= 2 {
                            _ = await waiting.next()
                            inFlight -= 1
                        }
                        position = until
                    }
                }
                while inFlight > 0, !Task.isCancelled {
                    _ = await waiting.next()
                    inFlight -= 1
                }
            } catch {
                Log.write("player: \(error)")
            }
            await self?.finished(mine)
        }
    }

    /// Pauses or carries on.
    func pause(_ pause: Bool) {
        guard owner != nil else { return }
        if pause { node.pause() } else { node.play() }
        paused = pause
    }

    func stop() {
        feeding?.cancel()
        feeding = nil
        ticker?.invalidate()
        ticker = nil
        node.stop()
        owner = nil
        paused = false
        file = nil
        files = []
        marks = []
    }

    func stop(owner: String) {
        if self.owner == owner { stop() }
    }

    /// Stops when any of these recordings is what is playing.
    func stop(ifPlayingAny gone: Set<String>) {
        if !files.isDisjoint(with: gone) { stop() }
    }

    private func marked(_ mark: (Int64, String, Double), _ mine: Int) {
        guard mine == generation else { return }
        marks.append(mark)
    }

    private func tick() {
        guard owner != nil, !paused, let time = node.lastRenderTime, let player = node.playerTime(forNodeTime: time) else { return }
        let heard = player.sampleTime
        guard let mark = marks.last(where: { $0.sample <= heard }) else { return }
        file = mark.file
        seconds = mark.seconds + Double(heard - mark.sample) / 16_000
    }

    private func finished(_ mine: Int) {
        guard mine == generation else { return }
        stop()
    }
}
