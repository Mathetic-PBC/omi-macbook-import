import Foundation
import OmiImportCore

/// Turns recordings into text, off to one side.
///
/// The speech models take a few hundred megabytes while they work, so they
/// are never loaded into the app itself. The app starts a second copy of its
/// own program (`OmiImport --transcribe`), hands it recordings one at a time
/// over a pipe, and closes the pipe when there are no more; the helper then
/// exits and the memory goes back. Between jobs nothing is held.
///
///     app → helper   {"file": "2026-11-18/….opus", "audio": "/full/path.opus",
///                     "options": {"vocabulary": ["Engelbart"], "language": "en"}}
///     helper → app   {"status": "Getting the speech models"}
///                    {"file": "…", "result": {…}}   or   {"file": "…", "error": "…"}
@MainActor
final class SpeechQueue {
    private weak var controller: ImportController?
    private var waiting: [String] = []
    private var current: String?
    private var done = 0
    private var failures: [String: Int] = [:]
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    /// Custom words and language, sent with every recording from now on.
    /// A recording already transcribed keeps what it had until it is
    /// transcribed again.
    var options = SpeechOptions()

    init(controller: ImportController) {
        self.controller = controller
    }

    struct Job: Codable {
        var file: String
        var audio: String
        var options: SpeechOptions?
    }

    struct Reply: Codable {
        var status: String?
        var file: String?
        var result: SpeechResult?
        var error: String?
    }

    var isIdle: Bool { current == nil && waiting.isEmpty }

    /// Queues a recording. `first` puts it ahead of the rest.
    func add(_ file: String, first: Bool = false) {
        guard controller?.settings.transcribe == true, current != file else { return }
        waiting.removeAll { $0 == file }
        if first { waiting.insert(file, at: 0) } else { waiting.append(file) }
        pump()
    }

    /// Everything imported that has audio and no transcript yet, oldest last
    /// so that today's come first.
    func addBacklog() {
        guard let controller, controller.settings.transcribe, let folder = controller.settings.destinationURL else { return }
        let layout = RecordingLayout(folder: folder)
        let missing = Ledger.load(from: layout.ledgerURL).recordings
            .sorted { $0.start > $1.start }
            .filter { !FileManager.default.fileExists(atPath: layout.transcriptURL(for: $0.file).path)
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) }
            .map(\.file)
        for file in missing where !waiting.contains(file) && current != file { waiting.append(file) }
        pump()
    }

    /// The folder changed, or transcribing was turned off.
    func stop() {
        waiting = []
        current = nil
        done = 0
        process?.terminate()
        finish()
        controller?.setSpeechStatus(nil)
    }

    private func pump() {
        guard let controller, current == nil else { return }
        guard let folder = controller.settings.destinationURL, !waiting.isEmpty else {
            if waiting.isEmpty { finish(); done = 0; controller.setSpeechStatus(nil) }
            return
        }
        let file = waiting.removeFirst()
        do {
            try startHelperIfNeeded()
            current = file
            controller.setSpeechStatus(waiting.isEmpty && done == 0 ? "Transcribing" : "Transcribing \(done + 1) of \(done + 1 + waiting.count)")
            controller.setTranscribing(file)
            var line = try JSONEncoder().encode(Job(file: file, audio: folder.appendingPathComponent(file).path, options: options))
            line.append(0x0A)
            try input?.write(contentsOf: line)
        } catch {
            Log.write("speech: couldn't start the helper: \(error)")
            controller.setSpeechStatus("Couldn't start transcribing: \(error.localizedDescription)", problem: true)
            waiting = []
        }
    }

    private func startHelperIfNeeded() throws {
        guard process == nil, let program = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = program
        process.arguments = ["--transcribe"]
        process.qualityOfService = .utility
        let toHelper = Pipe(), fromHelper = Pipe()
        process.standardInput = toHelper
        process.standardOutput = fromHelper
        fromHelper.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.received(data) }
        }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.helperEnded(ended) }
        }
        try process.run()
        self.process = process
        input = toHelper.fileHandleForWriting
        buffer = Data()
        Log.write("speech: helper started")
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<end]
            buffer = Data(buffer[buffer.index(after: end)...])
            guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { continue }
            handle(reply)
        }
    }

    private func handle(_ reply: Reply) {
        guard let controller else { return }
        if let status = reply.status {
            controller.setSpeechStatus(status)
            return
        }
        guard let file = reply.file, file == current else { return }
        current = nil
        done += 1
        if let result = reply.result {
            Log.write("speech: \(file): \(result.lines.count) lines, \(result.voices.count) voices")
            controller.didTranscribe(file, result)
        } else {
            Log.write("speech: \(file): \(reply.error ?? "failed")")
            controller.setTranscribing(nil)
        }
        pump()
    }

    private func helperEnded(_ ended: Process) {
        guard ended === process else { return }
        process = nil
        input = nil
        // It went mid-recording: try that one once more, then leave it.
        if let file = current {
            current = nil
            failures[file, default: 0] += 1
            Log.write("speech: helper ended while on \(file) (status \(ended.terminationStatus))")
            if failures[file, default: 0] < 2 { waiting.insert(file, at: 0) }
            controller?.setTranscribing(nil)
            pump()
        }
    }

    /// No more work: closing the pipe is what tells the helper to go.
    private func finish() {
        try? input?.close()
        input = nil
        process = nil
    }
}

/// What turns one audio file into words and voices. The real one is
/// `FluidSpeech`; a debug build can be told to use a canned one.
protocol SpeechEngine {
    var name: String { get }
    func prepare(status: (String) -> Void) async throws
    func transcribe(_ audio: URL, options: SpeechOptions) async throws -> SpeechResult
}

/// The helper: reads jobs from standard input until it closes, then exits.
enum SpeechWorker {
    static var isWanted: Bool { CommandLine.arguments.contains("--transcribe") }

    static func run() -> Never {
        let output = FileHandle.standardOutput
        func say(_ reply: SpeechQueue.Reply) {
            guard var line = try? JSONEncoder().encode(reply) else { return }
            line.append(0x0A)
            try? output.write(contentsOf: line)
        }
        Task.detached(priority: .utility) {
            let engine = makeEngine()
            var ready = false
            while let line = readLine(strippingNewline: true) {
                guard let job = try? JSONDecoder().decode(SpeechQueue.Job.self, from: Data(line.utf8)) else { continue }
                do {
                    if !ready {
                        try await engine.prepare { say(.init(status: $0)) }
                        ready = true
                    }
                    let result = try await engine.transcribe(URL(fileURLWithPath: job.audio), options: job.options ?? SpeechOptions())
                    say(.init(file: job.file, result: result))
                } catch {
                    say(.init(file: job.file, error: "\(error)"))
                }
            }
            exit(0)
        }
        dispatchMain()
    }

    private static func makeEngine() -> SpeechEngine {
        #if DEBUG
        if ProcessInfo.processInfo.environment["OMI_IMPORT_SPEECH"] == "fake" { return CannedSpeech() }
        #endif
        return FluidSpeech()
    }
}

#if DEBUG
/// For test runs: says the same thing about every recording, at once, with
/// no models.
struct CannedSpeech: SpeechEngine {
    let name = "canned speech (test)"
    func prepare(status: (String) -> Void) async throws {}
    func transcribe(_ audio: URL, options: SpeechOptions) async throws -> SpeechResult {
        var a = [Float](repeating: 0, count: 8), b = a
        a[0] = 1
        b[1] = 1
        return SpeechResult(engine: name, voices: [.init(print: a, seconds: 20), .init(print: b, seconds: 12)], lines: [
            .init(voice: 0, start: 0.4, end: 6.1, text: "Where did we land on the study design?"),
            .init(voice: 1, start: 6.8, end: 12.0, text: "Two arms, sixty people, the testing condition against the control."),
            .init(voice: 0, start: 12.6, end: 18.9, text: "And the pilot ran last month, so the instruments are settled."),
        ])
    }
}
#endif
