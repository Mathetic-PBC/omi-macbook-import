import CryptoKit
import Foundation

/// What both devices derive from the pairing code: one value to show the
/// mailbox, one to encrypt with. Knowing the first doesn't give the second.
public struct MailboxKeys: Equatable {
    /// Shown to the mailbox to be let in. The mailbox keeps only its hash.
    public let token: String
    /// Never leaves the device: what recordings and notes are encrypted with.
    let content: SymmetricKey

    public init(code: String) {
        let material = SymmetricKey(data: Data(code.utf8))
        let salt = Data("omi-import mailbox v1".utf8)
        let token = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: Data("token".utf8), outputByteCount: 32)
        self.token = token.withUnsafeBytes { Data($0) }.base64URL
        content = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: Data("content".utf8), outputByteCount: 32)
    }

    public static func == (a: MailboxKeys, b: MailboxKeys) -> Bool { a.token == b.token }
}

public enum SealedError: Error, Equatable {
    /// It was encrypted with another pairing code.
    case wrongCode
    /// Cut short, reordered or altered.
    case damaged
}

/// A recording made unreadable to anyone without the pairing code, as a run
/// of files small enough to upload one by one.
///
///     "OMIB" 0x01, a 16-byte salt, then frames:
///     [length u32 BE][ChaCha20-Poly1305 ciphertext and tag]
///
/// The first frame is the offer as JSON; the rest are the audio, a megabyte
/// at a time. Each item has a key of its own, from the content key and the
/// salt. A frame's nonce is its number and its kind (offer, audio, last
/// audio), so frames can't be dropped, reordered or cut off the end without
/// the next one failing to open. The frames run across the part files as if
/// they were one.
public enum Sealed {
    static let magic = Data([0x4F, 0x4D, 0x49, 0x42, 0x01])
    static let chunk = 1 << 20
    /// A part is at most this big: under the 50 MB a Supabase project takes
    /// in one upload unless told otherwise.
    public static let partBytes = 32 << 20

    private enum Kind: UInt8 { case offer = 0, audio = 1, last = 2 }

    private static func itemKey(_ keys: MailboxKeys, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: keys.content, salt: salt, info: Data("item".utf8), outputByteCount: 32)
    }

    private static func nonce(_ number: UInt64, _ kind: Kind) -> ChaChaPoly.Nonce {
        var bytes = Data()
        bytes.appendBE(number)
        bytes.append(contentsOf: [kind.rawValue, 0, 0, 0])
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// Encrypts a recording into `folder` as files named 0, 1, 2…, and gives
    /// them back in order.
    public static func seal(_ offer: HandoffOffer, audio: URL, keys: MailboxKeys, into folder: URL,
                            partBytes: Int = partBytes) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        var writer = PartWriter(folder: folder, limit: partBytes)
        var salt = Data(count: 16)
        salt.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let key = itemKey(keys, salt: salt)
        try writer.write(magic + salt)

        var number: UInt64 = 0
        func frame(_ plain: Data, _ kind: Kind) throws {
            let box = try ChaChaPoly.seal(plain, using: key, nonce: nonce(number, kind))
            var out = Data()
            out.appendBE(UInt32(box.ciphertext.count + box.tag.count))
            out.append(box.ciphertext)
            out.append(box.tag)
            try writer.write(out)
            number += 1
        }

        try frame(try encoder.encode(offer), .offer)
        var left = offer.bytes
        while left > chunk {
            guard let plain = try input.read(upToCount: chunk), plain.count == chunk else { throw SealedError.damaged }
            try frame(plain, .audio)
            left -= chunk
        }
        let tail = left > 0 ? (try input.read(upToCount: left) ?? Data()) : Data()
        guard tail.count == left else { throw SealedError.damaged }
        try frame(tail, .last)
        return try writer.finish()
    }

    public struct Opened: Equatable {
        public var offer: HandoffOffer
        /// The SHA-256 of the audio as it came out.
        public var digest: String
    }

    /// Decrypts the parts, in order, writing the audio to `destination`.
    /// Throws when the code is wrong or anything is missing or changed; what
    /// comes back has not yet been compared with the offer (`HandoffStore`
    /// does that).
    public static func open(_ parts: [URL], keys: MailboxKeys, audio destination: URL) throws -> Opened {
        var reader = try PartReader(parts)
        guard try reader.read(magic.count) == magic else { throw SealedError.damaged }
        let key = itemKey(keys, salt: try reader.read(16))

        var number: UInt64 = 0
        func frame(_ kind: Kind) throws -> Data? {
            let length = Int([UInt8](try reader.read(4)).be32(0))
            guard length >= 16, length <= chunk + 16 + 65536 else { throw SealedError.damaged }
            let body = try reader.read(length)
            guard let box = try? ChaChaPoly.SealedBox(nonce: nonce(number, kind), ciphertext: body.dropLast(16), tag: body.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: key) else { return nil }
            number += 1
            return plain
        }

        // The first frame opening or not is what tells a wrong code from damage.
        guard let header = try frame(.offer) else { throw SealedError.wrongCode }
        guard let offer = try? decoder.decode(HandoffOffer.self, from: header) else { throw SealedError.damaged }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var hasher = SHA256()
        while true {
            // A frame is either a middle one or the last; which is in its nonce.
            let mark = reader.mark
            if let plain = try frame(.audio) {
                try output.write(contentsOf: plain)
                hasher.update(data: plain)
                continue
            }
            reader.mark = mark
            guard let plain = try frame(.last) else { throw SealedError.damaged }
            try output.write(contentsOf: plain)
            hasher.update(data: plain)
            break
        }
        guard reader.atEnd else { throw SealedError.damaged }
        try output.synchronize()
        return Opened(offer: offer, digest: hasher.finalize().hex)
    }

    // MARK: Notes

    private static func noteKey(_ keys: MailboxKeys) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: keys.content, info: Data("note".utf8), outputByteCount: 32)
    }

    /// A small value for the other device, encrypted, as text.
    public static func note<Value: Encodable>(_ value: Value, keys: MailboxKeys) throws -> String {
        try ChaChaPoly.seal(try encoder.encode(value), using: noteKey(keys)).combined.base64EncodedString()
    }

    public static func read<Value: Decodable>(_ type: Value.Type, note: String, keys: MailboxKeys) throws -> Value {
        guard let data = Data(base64Encoded: note), let box = try? ChaChaPoly.SealedBox(combined: data),
              let plain = try? ChaChaPoly.open(box, using: noteKey(keys)) else { throw SealedError.wrongCode }
        guard let value = try? decoder.decode(type, from: plain) else { throw SealedError.damaged }
        return value
    }
}

/// Writes one run of bytes across files of a limited size.
private struct PartWriter {
    let folder: URL
    let limit: Int
    private var urls: [URL] = []
    private var handle: FileHandle?
    private var room = 0

    init(folder: URL, limit: Int) {
        self.folder = folder
        self.limit = limit
    }

    mutating func write(_ data: Data) throws {
        var rest = data[...]
        while !rest.isEmpty {
            if room == 0 {
                try handle?.synchronize()
                try handle?.close()
                let url = folder.appendingPathComponent("\(urls.count)")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                handle = try FileHandle(forWritingTo: url)
                urls.append(url)
                room = limit
            }
            let piece = rest.prefix(room)
            try handle?.write(contentsOf: piece)
            room -= piece.count
            rest = rest.dropFirst(piece.count)
        }
    }

    mutating func finish() throws -> [URL] {
        try handle?.synchronize()
        try handle?.close()
        handle = nil
        return urls
    }
}

/// Reads files one after another as one run of bytes.
private struct PartReader {
    struct Mark { var part: Int; var offset: UInt64 }

    private let urls: [URL]
    private var handle: FileHandle?
    private var part = -1
    private var offset: UInt64 = 0

    init(_ urls: [URL]) throws {
        self.urls = urls
        try advance()
    }

    private mutating func advance() throws {
        try handle?.close()
        part += 1
        offset = 0
        handle = part < urls.count ? try FileHandle(forReadingFrom: urls[part]) : nil
    }

    var mark: Mark {
        get { Mark(part: part, offset: offset) }
        set {
            if newValue.part != part {
                try? handle?.close()
                part = newValue.part
                handle = part < urls.count ? try? FileHandle(forReadingFrom: urls[part]) : nil
            }
            offset = newValue.offset
            try? handle?.seek(toOffset: offset)
        }
    }

    mutating func read(_ count: Int) throws -> Data {
        var out = Data()
        while out.count < count {
            guard let handle else { throw SealedError.damaged }
            let piece = try handle.read(upToCount: count - out.count) ?? Data()
            if piece.isEmpty { try advance(); continue }
            out.append(piece)
            offset += UInt64(piece.count)
        }
        return out
    }

    /// True when nothing is left in any part.
    var atEnd: Bool {
        mutating get {
            while let handle {
                if let more = try? handle.read(upToCount: 1), !more.isEmpty { return false }
                guard (try? advance()) != nil else { return false }
            }
            return true
        }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
