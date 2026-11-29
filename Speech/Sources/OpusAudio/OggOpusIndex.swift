import Foundation

/// What can go wrong reading an Ogg Opus file.
public enum OpusFileError: Error, CustomStringConvertible, Sendable {
    case notOggOpus(String)
    case unsupported(String)
    case decoder(status: Int32, doing: String)
    case io(String)

    public var description: String {
        switch self {
        case .notOggOpus(let why): return "Not an Ogg Opus file: \(why)"
        case .unsupported(let what): return "Unsupported Ogg Opus stream: \(what)"
        case .decoder(let status, let doing): return "Opus decoder failed (\(status)) while \(doing)"
        case .io(let why): return "Could not read the file: \(why)"
        }
    }
}

/// Length of an Opus packet in 48 kHz samples, read off its first bytes
/// (the TOC byte, RFC 6716 section 3.1). Nil for a packet too short to say.
func opusPacketSamples48k(_ bytes: UnsafeRawBufferPointer) -> Int? {
    guard let toc = bytes.first else { return nil }
    let config = Int(toc >> 3)
    let frame: Int
    switch config {
    case 0...11: frame = [480, 960, 1920, 2880][config & 3]  // SILK
    case 12...15: frame = config & 1 == 0 ? 480 : 960  // hybrid
    default: frame = [120, 240, 480, 960][config & 3]  // CELT
    }
    switch toc & 3 {
    case 0: return frame
    case 1, 2: return frame * 2
    default:
        guard bytes.count >= 2 else { return nil }
        let count = Int(bytes[1] & 0x3F)
        return count == 0 ? nil : frame * count
    }
}

/// The CRC Ogg pages carry: polynomial 0x04C11DB7, no reflection, start 0.
enum OggCRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var r = UInt32(index) << 24
        for _ in 0..<8 { r = r & 0x8000_0000 != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    /// CRC of a whole page, reading its own checksum field (bytes 22..<26) as zero.
    static func pageChecksum(_ page: UnsafeRawBufferPointer) -> UInt32 {
        table.withUnsafeBufferPointer { table in
            var crc: UInt32 = 0
            for index in 0..<page.count {
                let byte: UInt8 = (22..<26).contains(index) ? 0 : page[index]
                crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(byte))]
            }
            return crc
        }
    }
}

/// One audio page: where its packets are and where they sit in time.
struct OggAudioPage {
    /// File offset of the page's segment table.
    var lacingOffset: Int
    var segmentCount: Int
    /// File offset of the page body.
    var bodyOffset: Int
    /// The page's place in the stream, to notice a missing page.
    var sequence: UInt32
    /// The page begins with the rest of a packet from the page before.
    var continued: Bool
    /// 48 kHz samples decoded before the first packet that starts on this page.
    var startSample48k: Int64
}

/// The fields of the OpusHead packet (RFC 7845 section 5.1).
struct OpusHead {
    var channels: Int
    var preSkip48k: Int
    var inputSampleRate: Int
    var outputGainQ8: Int16
    var mappingFamily: Int
}

/// Hands out the packets of a run of pages one at a time, joining a packet
/// that is split across pages and dropping one whose other half is missing.
struct OggPacketWalker {
    let file: UnsafeRawBufferPointer
    let pages: [OggAudioPage]
    private(set) var page: Int
    private var segment = 0
    private var cursor = 0
    private var enteredPage = false
    private var assembly: [UInt8] = []
    /// The page on which the packet last handed out began.
    private(set) var packetStartPage = 0
    private var assemblyStartPage = 0

    /// Starts at `page`, skipping the tail of a packet that began before it.
    init(file: UnsafeRawBufferPointer, pages: [OggAudioPage], startingAt page: Int = 0) {
        self.file = file
        self.pages = pages
        self.page = page
    }

    /// Calls `body` with the next packet's bytes. False when there are none left.
    mutating func next(_ body: (UnsafeRawBufferPointer) -> Void) -> Bool {
        while page < pages.count {
            let entry = pages[page]
            if !enteredPage {
                enteredPage = true
                segment = 0
                cursor = entry.bodyOffset
                let follows = page > 0 && pages[page - 1].sequence &+ 1 == entry.sequence
                if !assembly.isEmpty, !(entry.continued && follows) {
                    assembly.removeAll(keepingCapacity: true)  // the rest of that packet is gone
                }
                if entry.continued, assembly.isEmpty {
                    // The start of this packet is not here: skip to its end.
                    while segment < entry.segmentCount {
                        let length = Int(file[entry.lacingOffset + segment])
                        cursor += length
                        segment += 1
                        if length < 255 { break }
                    }
                }
            }
            let start = cursor
            var length = 0
            while segment < entry.segmentCount {
                let lacing = Int(file[entry.lacingOffset + segment])
                length += lacing
                cursor += lacing
                segment += 1
                guard lacing < 255 else { continue }
                let part = UnsafeRawBufferPointer(rebasing: file[start..<cursor])
                if assembly.isEmpty {
                    packetStartPage = page
                    body(part)
                } else {
                    assembly.append(contentsOf: part)
                    packetStartPage = assemblyStartPage
                    assembly.withUnsafeBytes { body($0) }
                    assembly.removeAll(keepingCapacity: true)
                }
                return true
            }
            if length > 0 {
                if assembly.isEmpty { assemblyStartPage = page }
                assembly.append(contentsOf: file[start..<cursor])
            }
            page += 1
            enteredPage = false
        }
        return false
    }
}

/// Everything found by one pass over the file: the header, the comment
/// tags, and a page table for seeking.
struct OggOpusIndex {
    var head: OpusHead
    var vendor: String
    var tags: [String: String]
    var pages: [OggAudioPage]
    /// 48 kHz samples in all audio packets (pre-skip and end padding included).
    var decodedSamples48k: Int64
    /// The last granule position seen, which says where the audio really ends.
    var lastGranule: Int64
    var packetCount: Int
    /// Pages dropped for a bad checksum or lost framing.
    var damagedPages: Int
    /// True when the file ended without an end-of-stream page (still being
    /// written, or cut short).
    var truncated: Bool

    /// 48 kHz samples to hand out: what the granule position says, less pre-skip.
    var validSamples48k: Int64 {
        let end = lastGranule > 0 && lastGranule <= decodedSamples48k ? lastGranule : decodedSamples48k
        return max(0, end - Int64(head.preSkip48k))
    }

    static func build(_ file: UnsafeRawBufferPointer, verifyChecksums: Bool) throws -> OggOpusIndex {
        var offset = 0
        var serial: UInt32?
        var head: OpusHead?
        var vendor = ""
        var tags: [String: String] = [:]
        var tagsDone = false
        var headerPacket = [UInt8]()
        var pages: [OggAudioPage] = []
        var lastGranule: Int64 = 0
        var damaged = 0
        var sawEnd = false

        func isCapture(_ at: Int) -> Bool {
            file[at] == 0x4F && file[at + 1] == 0x67 && file[at + 2] == 0x67 && file[at + 3] == 0x53
        }
        /// The next place after `from` where a page could start, or the end of the file.
        func nextCapture(after from: Int) -> Int {
            var next = from + 1
            while next + 4 <= file.count, !isCapture(next) { next += 1 }
            return next + 4 <= file.count ? next : file.count
        }

        // Pass 1: find the pages.
        while offset + 27 <= file.count {
            guard isCapture(offset) else {
                damaged += 1
                offset = nextCapture(after: offset)
                continue
            }
            let flags = file[offset + 5]
            let granule = Int64(littleEndian: file.loadUnaligned(fromByteOffset: offset + 6, as: Int64.self))
            let pageSerial = UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset + 14, as: UInt32.self))
            let sequence = UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset + 18, as: UInt32.self))
            let storedCRC = UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset + 22, as: UInt32.self))
            let segmentCount = Int(file[offset + 26])
            let lacingOffset = offset + 27
            guard lacingOffset + segmentCount <= file.count else { break }
            var bodySize = 0
            for index in 0..<segmentCount { bodySize += Int(file[lacingOffset + index]) }
            let bodyOffset = lacingOffset + segmentCount
            let pageEnd = bodyOffset + bodySize
            guard pageEnd <= file.count else { break }  // the last page is cut off

            if verifyChecksums {
                let page = UnsafeRawBufferPointer(rebasing: file[offset..<pageEnd])
                if OggCRC32.pageChecksum(page) != storedCRC {
                    damaged += 1
                    offset = nextCapture(after: offset)
                    continue
                }
            }
            offset = pageEnd

            if serial == nil { serial = pageSerial }
            guard pageSerial == serial else { continue }  // another logical stream

            if head == nil || !tagsDone {
                // OpusHead on its own page, then OpusTags, which may take several.
                var cursor = bodyOffset
                for index in 0..<segmentCount {
                    let length = Int(file[lacingOffset + index])
                    headerPacket.append(contentsOf: file[cursor..<cursor + length])
                    cursor += length
                    guard length < 255 else { continue }
                    if head == nil {
                        head = try parseHead(headerPacket)
                    } else {
                        (vendor, tags) = parseTags(headerPacket)
                        tagsDone = true
                    }
                    headerPacket.removeAll(keepingCapacity: true)
                }
                continue
            }

            pages.append(
                OggAudioPage(
                    lacingOffset: lacingOffset, segmentCount: segmentCount, bodyOffset: bodyOffset,
                    sequence: sequence, continued: flags & 0x01 != 0, startSample48k: -1))
            if granule >= 0 { lastGranule = granule }
            if flags & 0x04 != 0 { sawEnd = true }
        }
        guard let head else { throw OpusFileError.notOggOpus("no OpusHead packet") }

        // Pass 2: walk the packets to put each page on the time line.
        var decoded: Int64 = 0
        var packets = 0
        var walker = OggPacketWalker(file: file, pages: pages)
        var starts = [Int64](repeating: -1, count: pages.count)
        while true {
            var samples = 0
            guard walker.next({ samples = opusPacketSamples48k($0) ?? 0 }) else { break }
            if starts[walker.packetStartPage] < 0 { starts[walker.packetStartPage] = decoded }
            decoded += Int64(samples)
            packets += 1
        }
        // A page on which no packet starts takes the position of the next one.
        var following = decoded
        for index in stride(from: pages.count - 1, through: 0, by: -1) {
            if starts[index] < 0 { starts[index] = following }
            following = starts[index]
            pages[index].startSample48k = starts[index]
        }

        return OggOpusIndex(
            head: head, vendor: vendor, tags: tags, pages: pages, decodedSamples48k: decoded,
            lastGranule: lastGranule, packetCount: packets, damagedPages: damaged, truncated: !sawEnd)
    }

    private static func parseHead(_ packet: [UInt8]) throws -> OpusHead {
        guard packet.count >= 19, String(decoding: packet[0..<8], as: UTF8.self) == "OpusHead" else {
            throw OpusFileError.notOggOpus("first packet is not OpusHead")
        }
        guard packet[8] & 0xF0 == 0 else {
            throw OpusFileError.unsupported("OpusHead version \(packet[8])")
        }
        func le16(_ at: Int) -> UInt16 { UInt16(packet[at]) | UInt16(packet[at + 1]) << 8 }
        let rate = Int(packet[12]) | Int(packet[13]) << 8 | Int(packet[14]) << 16 | Int(packet[15]) << 24
        return OpusHead(
            channels: Int(packet[9]), preSkip48k: Int(le16(10)), inputSampleRate: rate,
            outputGainQ8: Int16(bitPattern: le16(16)), mappingFamily: Int(packet[18]))
    }

    private static func parseTags(_ packet: [UInt8]) -> (String, [String: String]) {
        guard packet.count >= 16, String(decoding: packet[0..<8], as: UTF8.self) == "OpusTags" else { return ("", [:]) }
        var cursor = 8
        func le32() -> Int? {
            guard cursor + 4 <= packet.count else { return nil }
            defer { cursor += 4 }
            return Int(packet[cursor]) | Int(packet[cursor + 1]) << 8 | Int(packet[cursor + 2]) << 16
                | Int(packet[cursor + 3]) << 24
        }
        func string() -> String? {
            guard let length = le32(), cursor + length <= packet.count else { return nil }
            defer { cursor += length }
            return String(decoding: packet[cursor..<cursor + length], as: UTF8.self)
        }
        guard let vendor = string(), let count = le32() else { return ("", [:]) }
        var tags: [String: String] = [:]
        for _ in 0..<min(count, 10_000) {
            guard let pair = string() else { break }
            guard let equals = pair.firstIndex(of: "=") else { continue }
            tags[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
        }
        return (vendor, tags)
    }
}
