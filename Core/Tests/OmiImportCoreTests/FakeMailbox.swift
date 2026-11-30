import CryptoKit
import Foundation
@testable import OmiImportCore

/// A mailbox that lives in the test process: the same requests and answers
/// as `supabase/functions/mailbox`, written from that file, with storage in
/// memory. Reached through a URLSession that routes `mailbox.test` here.
final class FakeMailbox: URLProtocol {
    struct Item {
        var bytes: Int
        var parts: Int
        var state = "sending"
    }

    static let address = URL(string: "https://mailbox.test/functions/v1/mailbox")!
    private static let lock = NSLock()
    private static var tokenHash: String?
    private static var items: [(id: String, item: Item)] = []
    private static var objects: [String: Data] = [:]
    private static var notes: [String: String] = [:]
    /// Called with every stored object's path before it is handed out, to
    /// let a test spoil it.
    static var spoil: ((String, Data) -> Data)?

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        tokenHash = nil
        items = []
        objects = [:]
        notes = [:]
        spoil = nil
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeMailbox.self]
        return URLSession(configuration: configuration)
    }

    static var storedObjects: Int {
        lock.lock()
        defer { lock.unlock() }
        return objects.count
    }

    static var storedBytes: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return Array(objects.values)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mailbox.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private func answer(_ status: Int, _ data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer(_ status: Int, json: [String: Any]) {
        answer(status, try! JSONSerialization.data(withJSONObject: json))
    }

    override func startLoading() {
        let path = request.url!.path
        if path.hasPrefix("/storage/") {
            let key = String(path.dropFirst("/storage/".count))
            Self.lock.lock()
            defer { Self.lock.unlock() }
            if request.httpMethod == "PUT" {
                Self.objects[key] = body()
                answer(200, json: ["Key": key])
            } else if let data = Self.objects[key] {
                answer(200, Self.spoil?(key, data) ?? data)
            } else {
                answer(404, json: ["error": "not found"])
            }
            return
        }
        let presented = request.value(forHTTPHeaderField: "x-mailbox-token") ?? ""
        let hash = SHA256.hash(data: Data(presented.utf8)).hex
        guard let json = try? JSONSerialization.jsonObject(with: body()) as? [String: Any], let action = json["do"] as? String else {
            return answer(400, json: ["error": "not JSON"])
        }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if action == "open" {
            if Self.tokenHash == nil || Self.tokenHash == hash {
                Self.tokenHash = hash
            } else if let replaces = json["replaces"] as? String, SHA256.hash(data: Data(replaces.utf8)).hex == Self.tokenHash {
                Self.tokenHash = hash
            } else {
                return answer(403, json: ["error": "This project already has a mailbox, opened with another code."])
            }
            return answer(200, json: ["mailbox": "m"])
        }
        guard hash == Self.tokenHash else { return answer(401, json: ["error": "No mailbox for this code."]) }
        let id = json["id"] as? String ?? ""
        let index = Self.items.firstIndex { $0.id == id }
        func keys(_ id: String, _ parts: Int) -> [String] { (0..<parts).map { "\(id)/\($0)" } }
        switch action {
        case "put":
            let bytes = json["bytes"] as? Int ?? 0, parts = json["parts"] as? Int ?? 0
            if let index, Self.items[index].item.state != "sending" { return answer(200, json: ["have": true]) }
            if let index {
                keys(id, Self.items[index].item.parts).forEach { Self.objects[$0] = nil }
                Self.items[index].item = Item(bytes: bytes, parts: parts)
            } else {
                Self.items.append((id, Item(bytes: bytes, parts: parts)))
            }
            answer(200, json: ["have": false, "urls": keys(id, parts).map { "https://mailbox.test/storage/\($0)?token=t" }])
        case "sent":
            guard let index else { return answer(404, json: ["error": "no such item"]) }
            let item = Self.items[index].item
            let total = keys(id, item.parts).reduce(0) { $0 + (Self.objects[$1]?.count ?? 0) }
            guard keys(id, item.parts).allSatisfy({ Self.objects[$0] != nil }), total == item.bytes else {
                return answer(409, json: ["error": "Not all of it arrived: \(total) of \(item.bytes) bytes."])
            }
            Self.items[index].item.state = "ready"
            answer(200, json: ["ready": true])
        case "list":
            let states = (json["kept"] as? Bool ?? false) ? ["ready", "taken"] : ["ready"]
            answer(200, json: ["items": Self.items.filter { states.contains($0.item.state) }.map {
                ["id": $0.id, "bytes": $0.item.bytes, "parts": $0.item.parts, "state": $0.item.state]
            }])
        case "get":
            guard let index, Self.items[index].item.state != "sending" else { return answer(404, json: ["error": "no such item"]) }
            answer(200, json: ["bytes": Self.items[index].item.bytes,
                               "urls": keys(id, Self.items[index].item.parts).map { "https://mailbox.test/storage/\($0)?token=t" }])
        case "took":
            guard let index else { return answer(200, json: ["gone": true]) }
            if json["keep"] as? Bool ?? false {
                Self.items[index].item.state = "taken"
                return answer(200, json: ["gone": false])
            }
            keys(id, Self.items[index].item.parts).forEach { Self.objects[$0] = nil }
            Self.items.remove(at: index)
            answer(200, json: ["gone": true])
        case "clear":
            let taken = Self.items.filter { $0.item.state == "taken" }
            taken.forEach { row in keys(row.id, row.item.parts).forEach { Self.objects[$0] = nil } }
            Self.items.removeAll { $0.item.state == "taken" }
            answer(200, json: ["cleared": taken.count])
        case "count":
            func sum(_ state: String) -> [String: Int] {
                let rows = Self.items.filter { $0.item.state == state }
                return ["items": rows.count, "bytes": rows.reduce(0) { $0 + $1.item.bytes }]
            }
            answer(200, json: ["waiting": sum("ready"), "kept": sum("taken"), "sending": sum("sending")])
        case "sync":
            func sum(_ state: String) -> [String: Int] {
                let rows = Self.items.filter { $0.item.state == state }
                return ["items": rows.count, "bytes": rows.reduce(0) { $0 + $1.item.bytes }]
            }
            answer(200, json: [
                "items": Self.items.filter { $0.item.state == "ready" }.map {
                    ["id": $0.id, "bytes": $0.item.bytes, "parts": $0.item.parts, "state": $0.item.state]
                },
                "count": ["waiting": sum("ready"), "kept": sum("taken"), "sending": sum("sending")],
                "notes": Self.notes.map { ["name": $0.key, "body": $0.value, "updated_at": "now"] },
                "now": "now",
            ])
        case "close":
            Self.tokenHash = nil
            Self.items = []
            Self.objects = [:]
            Self.notes = [:]
            answer(200, json: ["closed": true])
        case "note":
            // The table's own checks (supabase/migrations): the name's shape and at most 65,536 characters.
            let name = json["name"] as? String ?? "", text = json["body"] as? String ?? ""
            guard name.range(of: "^[a-z][a-z0-9-]{0,31}$", options: .regularExpression) != nil, text.count <= 65_536 else {
                return answer(500, json: ["error": "violates check constraint"])
            }
            Self.notes[name] = text
            answer(200, json: ["saved": true])
        case "notes":
            answer(200, json: ["notes": Self.notes.map { ["name": $0.key, "body": $0.value, "updated_at": "now"] }, "now": "now"])
        default:
            answer(400, json: ["error": "unknown request"])
        }
    }
}
