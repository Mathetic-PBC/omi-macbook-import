import XCTest

@testable import OpusAudio

/// The reference decodes in Fixtures were made with
/// `ffmpeg -i <file>.opus -f f32le -ac 1 -ar 16000 <file>.ffmpeg-16k.f32`,
/// so these tests need no ffmpeg. `pendant-6s.opus` is six seconds of the
/// AMI meeting corpus (CC BY 4.0) encoded the way the pendant encodes:
/// 16 kHz mono, 20 ms frames, 32 kbit/s, CELT only.
final class OpusFileTests: XCTestCase {

    func fixture(_ name: String) -> URL {
        Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)!
    }

    func floats(_ name: String) throws -> [Float] {
        let data = try Data(contentsOf: fixture(name))
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func correlation(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        var dot = 0.0, aa = 0.0, bb = 0.0
        for index in 0..<n {
            dot += Double(a[index]) * Double(b[index])
            aa += Double(a[index]) * Double(a[index])
            bb += Double(b[index]) * Double(b[index])
        }
        return dot / (aa * bb).squareRoot()
    }

    func maxDifference(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }

    // MARK: - Against ffmpeg

    func testSampleCountsAndContentMatchFfmpeg() throws {
        // (file, samples, lowest acceptable correlation). The voice file
        // starts with SILK frames, where decoders differ by a fraction of a
        // sample in timing; the pendant never sends those.
        for (name, count, floor) in [("sine-10ms", 32_000, 0.99999), ("voice-20ms", 24_000, 0.999), ("pendant-6s", 96_000, 0.99999)] {
            let file = try OpusFile(url: fixture("\(name).opus"))
            let mine = try file.read(from: 0, count: file.sampleCount)
            let reference = try floats("\(name).ffmpeg-16k.f32")
            XCTAssertEqual(file.sampleCount, count, name)
            XCTAssertEqual(mine.count, reference.count, name)
            XCTAssertGreaterThan(correlation(mine, reference), floor, name)
            XCTAssertFalse(file.info.truncated)
            XCTAssertEqual(file.info.damagedPages, 0)
        }
    }

    func testHeaderFields() throws {
        let file = try OpusFile(url: fixture("voice-20ms.opus"))
        XCTAssertEqual(file.info.channels, 1)
        XCTAssertEqual(file.info.preSkip, 312)
        XCTAssertEqual(file.info.inputSampleRate, 16_000)
        XCTAssertEqual(file.info.packetCount, 76)
        XCTAssertEqual(file.info.duration, 1.5, accuracy: 1e-9)
        XCTAssertEqual(file.info.tags["encoder"], "Lavc62.28.101 libopus")
    }

    func testNativeRates() throws {
        for rate in [8_000, 12_000, 16_000, 24_000, 48_000] {
            let file = try OpusFile(url: fixture("pendant-6s.opus"), sampleRate: rate)
            XCTAssertEqual(file.sampleCount, 6 * rate)
            XCTAssertEqual(try file.read(from: 0, count: file.sampleCount).count, 6 * rate)
        }
        XCTAssertThrowsError(try OpusFile(url: fixture("pendant-6s.opus"), sampleRate: 44_100))
    }

    // MARK: - Bounded reads and seeking

    func testChunkedReadEqualsOneRead() throws {
        let file = try OpusFile(url: fixture("pendant-6s.opus"))
        let whole = try file.read(from: 0, count: file.sampleCount)
        var pieces: [Float] = []
        var starts: [Int] = []
        try OpusFile(url: fixture("pendant-6s.opus")).forEachChunk(seconds: 0.7) { start, samples in
            starts.append(start)
            XCTAssertLessThanOrEqual(samples.count, 11_200)
            pieces += samples
        }
        XCTAssertEqual(pieces, whole)
        XCTAssertEqual(starts.first, 0)
        XCTAssertEqual(starts.count, 9)
    }

    func testSpansEqualTheSameSpanOfAFullDecode() throws {
        let file = try OpusFile(url: fixture("pendant-6s.opus"))
        let whole = try OpusFile(url: fixture("pendant-6s.opus")).read(from: 0, count: file.sampleCount)
        // Backwards, forwards, overlapping, across the end.
        for (start, count) in [(80_000, 16_000), (0, 100), (33_333, 7), (16_000, 48_000), (95_000, 5_000), (1, 95_999)] {
            let span = try file.read(from: start, count: count)
            let expected = Array(whole[start..<min(whole.count, start + count)])
            XCTAssertEqual(span.count, expected.count)
            // A span that starts within a second of the file's start is decoded
            // from the start and is identical; later ones begin with a one
            // second lead-in and agree to far below anything audible.
            XCTAssertLessThan(maxDifference(span, expected), 1e-3, "span at \(start)")
            XCTAssertGreaterThan(correlation(span, expected), 0.999999, "span at \(start)")
        }
        let seconds = try file.read(seconds: 2.5..<3.25)
        XCTAssertEqual(seconds.count, 12_000)
        XCTAssertLessThan(maxDifference(seconds, Array(whole[40_000..<52_000])), 1e-3)
    }

    func testReadsPastTheEndAreCutAndCopiesArePaddedWithSilence() throws {
        let file = try OpusFile(url: fixture("sine-10ms.opus"))
        XCTAssertEqual(try file.read(from: 31_000, count: 5_000).count, 1_000)
        XCTAssertEqual(try file.read(from: 40_000, count: 10).count, 0)
        XCTAssertEqual(try file.read(from: -500, count: 600).count, 100)
        var buffer = [Float](repeating: 9, count: 2_000)
        try buffer.withUnsafeMutableBufferPointer {
            try file.copySamples(into: $0.baseAddress!, offset: 31_000, count: 2_000)
        }
        XCTAssertTrue(buffer[1_000...].allSatisfy { $0 == 0 })
        XCTAssertFalse(buffer[..<1_000].allSatisfy { $0 == 0 })
    }

    func testConcurrentReadsAreSerialised() async throws {
        let file = try OpusFile(url: fixture("pendant-6s.opus"))
        let whole = try OpusFile(url: fixture("pendant-6s.opus")).read(from: 0, count: file.sampleCount)
        try await withThrowingTaskGroup(of: (Int, [Float]).self) { group in
            for index in 0..<24 {
                group.addTask { (index, try file.read(from: index * 3_500, count: 8_000)) }
            }
            for try await (index, samples) in group {
                let expected = Array(whole[index * 3_500..<min(whole.count, index * 3_500 + 8_000)])
                XCTAssertEqual(samples.count, expected.count)
                XCTAssertLessThan(self.maxDifference(samples, expected), 1e-3)
            }
        }
    }

    // MARK: - The app's own writer

    /// Packets taken out of an ffmpeg-made file and written again with the
    /// app's `OggOpusWriter` (pre-skip 0, one-second pages) decode to the
    /// same audio, 2.5 ms later: the pre-skip the writer does not record.
    func testFilesFromOurOwnWriterDecode() throws {
        let original = try OpusFile(url: fixture("pendant-6s.opus"))
        let source = try Data(contentsOf: fixture("pendant-6s.opus"))
        var packets: [Data] = []
        try source.withUnsafeBytes { bytes in
            let index = try OggOpusIndex.build(bytes, verifyChecksums: true)
            var walker = OggPacketWalker(file: bytes, pages: index.pages)
            while walker.next({ packets.append(Data($0)) }) {}
        }
        XCTAssertEqual(packets.count, 301)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opusaudio-\(UUID().uuidString).opus")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try OggOpusWriter(url: url, inputSampleRate: 16_000, tags: ["device": "test"])
        for packet in packets { try writer.append(packet) }
        try writer.finish()

        let rewritten = try OpusFile(url: url)
        XCTAssertEqual(rewritten.info.preSkip, 0)
        XCTAssertEqual(rewritten.info.vendor, "omi-macbook-import")
        XCTAssertEqual(rewritten.info.tags["device"], "test")
        XCTAssertEqual(rewritten.info.packetCount, 301)
        XCTAssertEqual(rewritten.sampleCount, 301 * 320)
        XCTAssertFalse(rewritten.info.truncated)
        let mine = try rewritten.read(from: 0, count: rewritten.sampleCount)
        let reference = try original.read(from: 0, count: original.sampleCount)
        let preSkip = original.info.preSkip / 3  // 120 samples at 48 kHz = 40 at 16 kHz
        XCTAssertEqual(Array(mine[preSkip..<preSkip + reference.count]), reference)
    }

    // MARK: - Damaged files

    func testAFileCutShortStillDecodes() throws {
        let data = try Data(contentsOf: fixture("pendant-6s.opus"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opusaudio-\(UUID().uuidString).opus")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.prefix(data.count * 2 / 3).write(to: url)  // ends in the middle of a page
        let file = try OpusFile(url: url)
        XCTAssertTrue(file.info.truncated)
        XCTAssertGreaterThan(file.info.duration, 3)
        XCTAssertLessThan(file.info.duration, 4.5)
        let whole = try OpusFile(url: fixture("pendant-6s.opus")).read(from: 0, count: file.sampleCount)
        XCTAssertEqual(try file.read(from: 0, count: file.sampleCount), whole)
    }

    func testADamagedPageIsLeftOut() throws {
        var data = try Data(contentsOf: fixture("pendant-6s.opus"))
        data[data.count / 2] ^= 0xFF
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opusaudio-\(UUID().uuidString).opus")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let file = try OpusFile(url: url)
        XCTAssertEqual(file.info.damagedPages, 1)
        XCTAssertEqual(file.info.duration, 5, accuracy: 0.05)  // one page of about a second is gone
        XCTAssertEqual(try file.read(from: 0, count: file.sampleCount).count, file.sampleCount)
    }

    func testNotOggOpus() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opusaudio-\(UUID().uuidString).opus")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("RIFF....WAVEfmt ".utf8).write(to: url)
        XCTAssertThrowsError(try OpusFile(url: url))
        try Data().write(to: url)
        XCTAssertThrowsError(try OpusFile(url: url))
    }
}
