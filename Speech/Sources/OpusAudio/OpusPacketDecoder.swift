import AudioToolbox
import Foundation

/// Decodes raw Opus packets to Float32 PCM with the system's own Opus
/// decoder (`AudioConverter`, `kAudioFormatOpus`). No library is bundled.
///
/// The decoder is asked for the output rate directly: Opus decodes natively
/// at 8, 12, 16, 24 or 48 kHz, so 16 kHz comes out without a resampling step.
///
/// One thing to know about the system decoder (measured on macOS 27): after
/// it is created or reset it withholds the first 2.5 ms it decodes, the
/// stretch in which an Opus decoder is still fading in from nothing. Those
/// frames are not delayed, they are dropped, so `decode` reports fewer
/// frames than the packets hold for that one batch and the caller puts
/// silence in their place to keep the time line.
final class OpusPacketDecoder {
    let sampleRate: Int
    let channels: Int
    private let converter: AudioConverterRef

    /// What the input callback returns when it has handed over every packet
    /// of the current batch: the converter stops and keeps its state.
    fileprivate static let batchDrained: OSStatus = 0x6F_70_75_73  // 'opus'

    init(sampleRate: Int, channels: Int) throws {
        guard [8_000, 12_000, 16_000, 24_000, 48_000].contains(sampleRate) else {
            throw OpusFileError.unsupported("output rate \(sampleRate) Hz (Opus decodes at 8, 12, 16, 24 or 48 kHz)")
        }
        guard (1...2).contains(channels) else {
            throw OpusFileError.unsupported("\(channels) channels")
        }
        self.sampleRate = sampleRate
        self.channels = channels
        var input = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var made: AudioConverterRef?
        let status = AudioConverterNew(&input, &output, &made)
        guard status == noErr, let made else {
            throw OpusFileError.decoder(status: status, doing: "creating the decoder")
        }
        converter = made
    }

    deinit { AudioConverterDispose(converter) }

    /// Forgets everything decoded so far, for a jump to another place.
    func reset() { AudioConverterReset(converter) }

    /// One batch of packets laid end to end.
    struct Batch {
        var bytes: [UInt8] = []
        var descriptions: [AudioStreamPacketDescription] = []
        /// Frames the batch decodes to, at the output rate.
        var frames = 0

        mutating func removeAll() {
            bytes.removeAll(keepingCapacity: true)
            descriptions.removeAll(keepingCapacity: true)
            frames = 0
        }

        mutating func append(_ packet: UnsafeRawBufferPointer, frames packetFrames: Int) {
            descriptions.append(
                AudioStreamPacketDescription(
                    mStartOffset: Int64(bytes.count), mVariableFramesInPacket: UInt32(packetFrames),
                    mDataByteSize: UInt32(packet.count)))
            bytes.append(contentsOf: packet)
            frames += packetFrames
        }
    }

    /// Decodes a batch and appends its samples, mixed down to one channel, to `output`.
    /// Returns the number of frames appended.
    @discardableResult
    func decode(_ batch: inout Batch, appendingTo output: inout [Float]) throws -> Int {
        guard !batch.descriptions.isEmpty, batch.frames > 0 else { return 0 }
        let channels = self.channels
        var interleaved = [Float](repeating: 0, count: batch.frames * channels)
        var produced: UInt32 = 0
        var status: OSStatus = noErr

        let packetCount = UInt32(batch.descriptions.count)
        let byteCount = UInt32(batch.bytes.count)
        batch.bytes.withUnsafeMutableBytes { bytes in
            batch.descriptions.withUnsafeMutableBufferPointer { descriptions in
                var feed = Feed(
                    data: bytes.baseAddress, dataSize: byteCount, descriptions: descriptions.baseAddress,
                    packetCount: packetCount, channels: UInt32(channels), handedOver: false)
                interleaved.withUnsafeMutableBytes { out in
                    var frames = UInt32(batch.frames)
                    var list = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: UInt32(channels), mDataByteSize: UInt32(out.count),
                            mData: out.baseAddress))
                    status = withUnsafeMutablePointer(to: &feed) { feed in
                        AudioConverterFillComplexBuffer(converter, opusInputProc, feed, &frames, &list, nil)
                    }
                    produced = frames
                }
            }
        }
        guard status == noErr || status == Self.batchDrained else {
            throw OpusFileError.decoder(status: status, doing: "decoding packets")
        }
        let frames = Int(produced)
        if channels == 1 {
            output.append(contentsOf: interleaved[0..<frames])
        } else {
            output.reserveCapacity(output.count + frames)
            for frame in 0..<frames {
                output.append((interleaved[frame * 2] + interleaved[frame * 2 + 1]) * 0.5)
            }
        }
        return frames
    }
}

private struct Feed {
    var data: UnsafeMutableRawPointer?
    var dataSize: UInt32
    var descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    var packetCount: UInt32
    var channels: UInt32
    var handedOver: Bool
}

/// Gives the converter the whole batch on its first call and "no more for
/// now" on the next, so one batch goes in and its frames come out.
private let opusInputProc: AudioConverterComplexInputDataProc = { _, packetCount, bufferList, descriptions, userData in
    guard let userData else {
        packetCount.pointee = 0
        return OpusPacketDecoder.batchDrained
    }
    let feed = userData.assumingMemoryBound(to: Feed.self)
    if feed.pointee.handedOver {
        packetCount.pointee = 0
        return OpusPacketDecoder.batchDrained
    }
    feed.pointee.handedOver = true
    bufferList.pointee.mNumberBuffers = 1
    bufferList.pointee.mBuffers.mNumberChannels = feed.pointee.channels
    bufferList.pointee.mBuffers.mDataByteSize = feed.pointee.dataSize
    bufferList.pointee.mBuffers.mData = feed.pointee.data
    packetCount.pointee = feed.pointee.packetCount
    descriptions?.pointee = feed.pointee.descriptions
    return noErr
}
