import AudioToolbox
import Foundation
import OpusAudio

extension OpusFile: SampleSource {}

/// Any audio file the system can read (wav, m4a, flac, ...) as 16 kHz mono
/// samples, read from disk a piece at a time. Used for `.wav` input; pendant
/// recordings go through `OpusFile`.
public final class AudioFileSource: SampleSource, @unchecked Sendable {
    public let sampleRate: Int
    public let sampleCount: Int

    private let file: ExtAudioFileRef
    private let fileRate: Double
    private let lock = NSLock()
    /// Where the next read would continue, in output samples; -1 after an error.
    private var position = 0

    public init(url: URL, sampleRate: Int = 16_000) throws {
        self.sampleRate = sampleRate
        var opened: ExtAudioFileRef?
        var status = ExtAudioFileOpenURL(url as CFURL, &opened)
        guard status == noErr, let opened else {
            throw SpeechPipelineError.unreadableAudio("\(url.lastPathComponent): cannot open (\(status))")
        }
        file = opened

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &format)
        var frames: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        let lengthStatus = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &frames)
        guard status == noErr, lengthStatus == noErr, format.mSampleRate > 0 else {
            ExtAudioFileDispose(opened)
            throw SpeechPipelineError.unreadableAudio("\(url.lastPathComponent): cannot read its format")
        }
        fileRate = format.mSampleRate
        sampleCount = Int((Double(frames) * Double(sampleRate) / fileRate).rounded(.down))

        var client = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        status = ExtAudioFileSetProperty(
            file, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard status == noErr else {
            ExtAudioFileDispose(opened)
            throw SpeechPipelineError.unreadableAudio("\(url.lastPathComponent): cannot convert to 16 kHz mono")
        }
    }

    deinit { ExtAudioFileDispose(file) }

    public func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        let first = max(0, offset)
        let end = min(sampleCount, offset + count)
        guard end > first else { return }

        lock.lock()
        defer { lock.unlock() }
        if position != first {
            // Seeking is in the file's own frames.
            let frame = Int64((Double(first) * fileRate / Double(sampleRate)).rounded())
            let status = ExtAudioFileSeek(file, frame)
            guard status == noErr else {
                position = -1
                throw SpeechPipelineError.unreadableAudio("seek failed (\(status))")
            }
        }
        var written = 0
        let wanted = end - first
        let out = destination + (first - offset)
        while written < wanted {
            var frames = UInt32(min(wanted - written, 1 << 20))
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: frames * 4, mData: UnsafeMutableRawPointer(out + written)))
            let status = ExtAudioFileRead(file, &frames, &list)
            guard status == noErr else {
                position = -1
                throw SpeechPipelineError.unreadableAudio("read failed (\(status))")
            }
            if frames == 0 { break }  // end of file
            written += Int(frames)
        }
        position = first + written
    }
}

/// Opens a recording by its extension: `.opus`/`.ogg` with the package's own
/// decoder, anything else with the system's audio file reader.
public func openAudioFile(_ url: URL) throws -> any SampleSource {
    switch url.pathExtension.lowercased() {
    case "opus", "ogg", "oga":
        return try OpusFile(url: url, sampleRate: 16_000)
    default:
        return try AudioFileSource(url: url, sampleRate: 16_000)
    }
}
