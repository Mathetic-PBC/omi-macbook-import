import Foundation

/// An Ogg Opus file read as mono Float32 samples, a bounded piece at a time.
///
/// The file is memory-mapped (an hour of the pendant's audio is about
/// 14 MB) and indexed once on opening; samples are decoded only when asked
/// for, so an hour-long recording never sits in memory decoded. Any span
/// can be read directly: the decoder starts a second before it and throws
/// that lead-in away.
///
/// Reads are serialised, so one instance can be shared between tasks. A few
/// readers at different places in the file (a diarizer reads overlapping
/// windows from two tasks at once) each keep their own place, and the last
/// half minute each has decoded stays in memory, so audio is not decoded
/// again when a reader steps back a few seconds. That is about 2 MB per
/// reader, at most `readers` of them.
public final class OpusFile: @unchecked Sendable {

    public struct Info: Sendable {
        /// Channels in the stream (1 or 2). Output is always mono.
        public let channels: Int
        /// Encoder delay to drop from the start, in 48 kHz samples.
        public let preSkip: Int
        /// The rate of the audio before encoding, as the header records it.
        public let inputSampleRate: Int
        /// Gain the header asks players to apply, in dB. Applied by `read`.
        public let outputGainDB: Double
        public let vendor: String
        public let tags: [String: String]
        public let packetCount: Int
        public let pageCount: Int
        /// Pages left out because their checksum or framing was wrong.
        public let damagedPages: Int
        /// The file has no end-of-stream page: still being written, or cut short.
        public let truncated: Bool
        public let duration: TimeInterval
    }

    public let url: URL
    /// Rate of the samples handed out: 8, 12, 16, 24 or 48 kHz.
    public let sampleRate: Int
    public let info: Info
    /// Samples in the whole file at `sampleRate`.
    public let sampleCount: Int

    private let base: UnsafeMutableRawPointer
    private let length: Int
    private var file: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: base, count: length) }
    private let pages: [OggAudioPage]
    private let channels: Int
    private let preSkipFrames: Int
    private let gain: Float

    /// One place in the file being decoded, with the audio just behind it.
    /// Frame indices count every decoded frame from the first audio packet,
    /// pre-skip included.
    private final class Reader {
        let decoder: OpusPacketDecoder
        var walker: OggPacketWalker?
        /// Decoded frames `bufferStart ..< bufferStart + buffer.count`.
        var buffer: [Float] = []
        var bufferStart = 0
        var batch = OpusPacketDecoder.Batch()
        /// The decoder was just created or reset and has decoded nothing since.
        var fresh = true
        var lastUsed: UInt64 = 0

        init(decoder: OpusPacketDecoder) {
            self.decoder = decoder
        }
    }

    private let lock = NSLock()
    private var readers: [Reader] = []  // guarded by `lock`
    private var uses: UInt64 = 0
    private let maximumReaders: Int
    /// Decoded audio kept behind a reader's position, in frames.
    private let historyFrames: Int

    /// Lead-in decoded and dropped before a span that does not start the
    /// file. RFC 7845 asks for at least 80 ms; a full second costs under a
    /// millisecond and makes a span decoded on its own come out the same,
    /// sample for sample, as when the file is decoded from the start
    /// (with 80 ms the two differ by about -58 dB for a moment).
    private static let prerollSamples48k: Int64 = 48_000

    /// - Parameters:
    ///   - sampleRate: 8000, 12000, 16000, 24000 or 48000.
    ///   - verifyChecksums: Check every page's CRC and leave out pages that
    ///     fail. About 40 ms per hour of audio.
    ///   - readers: How many places in the file can be read at once without
    ///     decoding again (see the type's description).
    public init(url: URL, sampleRate: Int = 16_000, verifyChecksums: Bool = true, readers: Int = 3) throws {
        self.url = url
        self.sampleRate = sampleRate
        maximumReaders = max(1, readers)
        historyFrames = 30 * sampleRate

        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw OpusFileError.io(String(cString: strerror(errno))) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw OpusFileError.io(String(cString: strerror(errno))) }
        let size = Int(status.st_size)
        guard size > 0 else { throw OpusFileError.notOggOpus("the file is empty") }
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, descriptor, 0), mapped != MAP_FAILED else {
            throw OpusFileError.io(String(cString: strerror(errno)))
        }
        base = mapped
        length = size

        let index: OggOpusIndex
        do {
            index = try OggOpusIndex.build(
                UnsafeRawBufferPointer(start: mapped, count: size), verifyChecksums: verifyChecksums)
            guard index.head.mappingFamily == 0 else {
                throw OpusFileError.unsupported("channel mapping family \(index.head.mappingFamily)")
            }
            // Made here so that a rate or channel count the decoder refuses fails the open.
            self.readers = [
                Reader(decoder: try OpusPacketDecoder(sampleRate: sampleRate, channels: index.head.channels))
            ]
        } catch {
            munmap(mapped, size)
            throw error
        }
        pages = index.pages
        channels = index.head.channels
        preSkipFrames = Int((Double(index.head.preSkip48k) * Double(sampleRate) / 48_000).rounded())
        sampleCount = Int(index.validSamples48k * Int64(sampleRate) / 48_000)
        let gainDB = Double(index.head.outputGainQ8) / 256
        gain = Float(pow(10, gainDB / 20))
        info = Info(
            channels: index.head.channels, preSkip: index.head.preSkip48k,
            inputSampleRate: index.head.inputSampleRate, outputGainDB: gainDB, vendor: index.vendor,
            tags: index.tags, packetCount: index.packetCount, pageCount: index.pages.count,
            damagedPages: index.damagedPages, truncated: index.truncated,
            duration: Double(sampleCount) / Double(sampleRate))
    }

    deinit { munmap(base, length) }

    /// Decodes `count` samples starting at sample `start`. The span is cut
    /// to the file, so the result is shorter (or empty) past the end.
    public func read(from start: Int, count: Int) throws -> [Float] {
        let first = max(0, start)
        let end = min(sampleCount, start + count)
        guard end > first else { return [] }
        var result = [Float](repeating: 0, count: end - first)
        try result.withUnsafeMutableBufferPointer { buffer in
            try copySamples(into: buffer.baseAddress!, offset: first, count: end - first)
        }
        return result
    }

    /// Decodes only the span `t0 ..< t1`, in seconds: one utterance, say.
    public func read(seconds span: Range<TimeInterval>) throws -> [Float] {
        let start = Int((span.lowerBound * Double(sampleRate)).rounded())
        let end = Int((span.upperBound * Double(sampleRate)).rounded())
        return try read(from: start, count: end - start)
    }

    /// Decodes into memory the caller owns. Samples asked for outside the
    /// file come back as silence, so `count` samples are always written.
    public func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        let first = max(0, offset)
        let end = min(sampleCount, offset + count)
        guard end > first else { return }
        let rawFirst = first + preSkipFrames
        let rawEnd = end + preSkipFrames
        let out = destination + (first - offset)

        lock.lock()
        defer { lock.unlock() }
        let reader = try self.reader(for: rawFirst)

        // Copy what is already decoded, decode a second more, and so on:
        // the reader never holds more than its history and one batch.
        var cursor = rawFirst
        while cursor < rawEnd {
            let decodedEnd = reader.bufferStart + reader.buffer.count
            if cursor < decodedEnd {
                let take = min(decodedEnd, rawEnd) - cursor
                reader.buffer.withUnsafeBufferPointer { source in
                    (out + (cursor - rawFirst)).update(
                        from: source.baseAddress! + (cursor - reader.bufferStart), count: take)
                }
                cursor += take
                trim(reader, keepingFrom: cursor - historyFrames)
                continue
            }
            guard try decodeNextBatch(reader) else { break }  // end of the file
            // After a jump the first batches lie before the span: only history.
            trim(reader, keepingFrom: min(cursor, reader.bufferStart + reader.buffer.count) - historyFrames)
        }
        if gain != 1 {
            for index in 0..<(cursor - rawFirst) { out[index] *= gain }
        }
    }

    /// Reads the file from the start in pieces of `seconds`, handing each to
    /// `body` with the index of its first sample. Only one piece is in
    /// memory at a time.
    public func forEachChunk(seconds: Double, _ body: (_ start: Int, _ samples: [Float]) throws -> Void) throws {
        let size = max(1, Int(seconds * Double(sampleRate)))
        var position = 0
        while position < sampleCount {
            let samples = try read(from: position, count: size)
            guard !samples.isEmpty else { break }
            try body(position, samples)
            position += samples.count
        }
    }

    // MARK: - Readers (call with `lock` held)

    /// A reader whose buffer holds `rawFrame`, or ends at most a second
    /// before it; failing that, a spare or the least recently used one,
    /// moved there.
    private func reader(for rawFrame: Int) throws -> Reader {
        uses += 1
        for reader in readers where reader.walker != nil {
            let end = reader.bufferStart + reader.buffer.count
            if rawFrame >= reader.bufferStart, rawFrame <= end + sampleRate {
                reader.lastUsed = uses
                return reader
            }
        }
        let reader: Reader
        if let idle = readers.first(where: { $0.walker == nil }) {
            reader = idle
        } else if readers.count < maximumReaders {
            reader = Reader(decoder: try OpusPacketDecoder(sampleRate: sampleRate, channels: channels))
            readers.append(reader)
        } else {
            reader = readers.min { $0.lastUsed < $1.lastUsed }!
        }
        reader.lastUsed = uses
        seek(reader, toRawFrame: rawFrame)
        return reader
    }

    private func seek(_ reader: Reader, toRawFrame rawFrame: Int) {
        let target48k = Int64(rawFrame) * 48_000 / Int64(sampleRate) - Self.prerollSamples48k
        // The last page that starts at or before the lead-in.
        var low = 0
        var high = pages.count
        while low < high {
            let middle = (low + high) / 2
            if pages[middle].startSample48k <= target48k { low = middle + 1 } else { high = middle }
        }
        let page = max(0, low - 1)
        reader.walker = OggPacketWalker(file: file, pages: pages, startingAt: page)
        reader.decoder.reset()
        reader.fresh = true
        reader.buffer.removeAll(keepingCapacity: true)
        reader.bufferStart = pages.isEmpty ? 0 : Int(pages[page].startSample48k * Int64(sampleRate) / 48_000)
    }

    /// Drops buffered frames before `frame`.
    private func trim(_ reader: Reader, keepingFrom frame: Int) {
        let drop = min(frame - reader.bufferStart, reader.buffer.count)
        // Not on every call: only once a few seconds have built up.
        guard drop > 4 * sampleRate else { return }
        reader.buffer.removeFirst(drop)
        reader.bufferStart += drop
    }

    /// Decodes about a second more audio onto the end of the reader's buffer.
    private func decodeNextBatch(_ reader: Reader) throws -> Bool {
        guard reader.walker != nil else { return false }
        reader.batch.removeAll()
        let rate = sampleRate
        var packets = 0
        while packets < 50 {
            var appended = false
            let more = reader.walker!.next { packet in
                guard let samples = opusPacketSamples48k(packet), samples > 0 else { return }
                reader.batch.append(packet, frames: samples * rate / 48_000)
                appended = true
            }
            guard more else { break }
            if appended { packets += 1 }
        }
        guard packets > 0 else { return false }
        let expected = reader.batch.frames
        let before = reader.buffer.count
        let produced = try reader.decoder.decode(&reader.batch, appendingTo: &reader.buffer)
        if produced < expected {
            // Keep the time line whole when the decoder gives fewer frames
            // than the packets hold. A fresh decoder drops its first 2.5 ms,
            // so there the silence goes in front; anywhere else, behind.
            let missing = repeatElement(Float(0), count: expected - produced)
            if reader.fresh {
                reader.buffer.insert(contentsOf: missing, at: before)
            } else {
                reader.buffer.append(contentsOf: missing)
            }
        }
        reader.fresh = false
        return true
    }
}
