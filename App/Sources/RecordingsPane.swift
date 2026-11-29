import AppKit
import OmiImportCore
import SwiftUI

/// Every recording, newest first, and the one that is open: what was said,
/// who said it, and a way to say who a voice is.
struct RecordingsPane: View {
    @EnvironmentObject private var controller: ImportController
    @Binding var selection: String?
    @State private var search = ""

    private var shown: [ImportController.Row] {
        let words = search.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return controller.rows }
        return controller.rows.filter { row in
            let names = row.speakers.map { controller.people.label($0) }.joined(separator: " ")
            let said = controller.transcripts[row.file]?.lines.map(\.text).joined(separator: " ") ?? row.preview
            let hay = "\(names) \(said) \(row.start.dayHeading)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    private var days: [(day: Date, rows: [ImportController.Row])] {
        let calendar = Calendar.current
        return Dictionary(grouping: shown) { calendar.startOfDay(for: $0.start) }
            .map { (day: $0.key, rows: $0.value.sorted { $0.start > $1.start }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        HStack(spacing: 0) {
            list
            Rectangle().fill(Palette.active).frame(width: 1)
            SwiftUI.Group {
                if let row = controller.rows.first(where: { $0.file == selection }) {
                    RecordingDetail(row: row).id(row.file)
                } else {
                    Text(controller.rows.isEmpty ? empty : "Choose a recording.")
                        .foregroundStyle(Palette.grey)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if selection == nil { selection = controller.rows.first?.file } }
        .onChange(of: controller.rows.first?.file) { _, newest in
            if selection == nil { selection = newest }
        }
    }

    private var empty: String {
        if controller.settings.destination == nil { return "Choose a folder in Setup first." }
        if controller.settings.mailbox == nil { return "Add the mailbox in Setup, then pair your phone." }
        return "Nothing yet. Recordings arrive here by themselves."
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Palette.grey)
                TextField("Search what was said", text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.tint))
            .padding(.horizontal, 12)
            .padding(.top, 30)
            .padding(.bottom, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(days, id: \.day) { day in
                        Text(day.day.dayHeading)
                            .font(.small)
                            .foregroundStyle(Palette.grey)
                            .padding(.horizontal, 10)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                        ForEach(day.rows) { row in
                            Button { selection = row.file } label: { RecordingRow(row: row) }
                                .buttonStyle(.plain)
                                .row(selected: selection == row.file)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
        .frame(width: 300)
    }
}

private struct RecordingRow: View {
    @EnvironmentObject private var controller: ImportController
    var row: ImportController.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(row.start.formatted(date: .omitted, time: .shortened)).font(.label)
                if row.seconds > 0 { Text(RecordingLayout.length(row.seconds)).foregroundStyle(Palette.grey) }
                Spacer()
                if controller.transcribing == row.file {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                } else if row.fromCloud {
                    Image(systemName: "cloud").font(.system(size: 11)).foregroundStyle(Palette.grey)
                }
            }
            if !row.speakers.isEmpty {
                Text(row.speakers.map { controller.people.label($0) }.joined(separator: ", "))
                    .lineLimit(1)
            }
            Text(summary).font(.small).foregroundStyle(Palette.grey).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var summary: String {
        if !row.preview.isEmpty { return row.preview }
        if controller.transcribing == row.file { return "Transcribing" }
        return row.transcribed ? "No speech" : "Not transcribed yet"
    }
}

// MARK: - One recording

private struct RecordingDetail: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var row: ImportController.Row
    @State private var naming: Int?
    @State private var cloudNote = ""

    private var transcript: Transcript? { controller.transcripts[row.file] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if row.fromCloud {
                    Text(cloudNote).textSelection(.enabled).frame(maxWidth: 640, alignment: .leading)
                } else if let transcript {
                    if !transcript.voices.isEmpty { voices(transcript) }
                    if transcript.lines.isEmpty {
                        Text("No speech found.").foregroundStyle(Palette.grey)
                    } else {
                        lines(transcript)
                    }
                } else {
                    waiting
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 34)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear(perform: loadCloudNote)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.start.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()))
                    .font(.heading)
                Text(subtitle).foregroundStyle(Palette.grey)
            }
            Spacer()
            if let audio = controller.audioURL(row.file) {
                Button {
                    player.toggle(audio, file: row.file, from: 0, to: nil)
                } label: {
                    Label(player.isPlaying(row.file) ? "Stop" : "Play", systemImage: player.isPlaying(row.file) ? "stop.fill" : "play.fill")
                }
                .buttonStyle(QuietButton())
            }
            Menu {
                Button("Show in Finder") { controller.reveal(row.file) }
                if !row.fromCloud, controller.audioURL(row.file) != nil {
                    Button("Transcribe Again") { controller.transcribeAgain(row.file) }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.tint))
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if row.seconds > 0 { parts.append(RecordingLayout.length(row.seconds)) }
        parts.append(row.fromCloud ? "from Omi's cloud" : "from the pendant")
        return parts.joined(separator: " · ")
    }

    private var waiting: some View {
        HStack(spacing: 10) {
            if controller.transcribing == row.file {
                ProgressView().controlSize(.small)
                Text(controller.speechStatus ?? "Transcribing").foregroundStyle(Palette.grey)
            } else if controller.audioURL(row.file) == nil {
                Text("The audio is no longer in the folder.").foregroundStyle(Palette.grey)
            } else if controller.settings.transcribe {
                Text("Waiting to be transcribed.").foregroundStyle(Palette.grey)
            } else {
                Text("Transcribing is off.").foregroundStyle(Palette.grey)
                Button("Transcribe This One") {
                    controller.setTranscribe(true)
                    controller.transcribeAgain(row.file)
                }
                .buttonStyle(QuietButton())
            }
        }
    }

    /// The voices in the recording, each a chip that takes a name.
    private func voices(_ transcript: Transcript) -> some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(transcript.voices.enumerated()), id: \.offset) { index, voice in
                let person = controller.people[voice.person]
                Button { naming = index } label: {
                    HStack(spacing: 5) {
                        Text(controller.people.label(voice.person))
                            .foregroundStyle(person?.name == nil ? Palette.dim : Palette.ink)
                        Text(RecordingLayout.length(voice.seconds)).foregroundStyle(Palette.grey)
                    }
                    .font(.small)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(person?.name == nil ? Palette.blueWash : Palette.tint))
                }
                .buttonStyle(.plain)
                .popover(isPresented: Binding(get: { naming == index }, set: { if !$0 { naming = nil } }), arrowEdge: .bottom) {
                    NamePicker(current: person?.name ?? "") { name in
                        naming = nil
                        controller.assign(voice: index, in: row.file, to: name)
                    }
                    .environmentObject(controller)
                }
            }
        }
    }

    private func lines(_ transcript: Transcript) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array(transcript.lines.enumerated()), id: \.offset) { index, line in
                TranscriptLine(row: row, transcript: transcript, index: index, line: line)
            }
        }
        .frame(maxWidth: 680, alignment: .leading)
    }

    private func loadCloudNote() {
        guard row.fromCloud, let folder = controller.settings.destinationURL else { return }
        cloudNote = (try? String(contentsOf: folder.appendingPathComponent(row.file), encoding: .utf8)) ?? ""
    }
}

private struct TranscriptLine: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var row: ImportController.Row
    var transcript: Transcript
    var index: Int
    var line: Transcript.Line
    @State private var hovering = false

    private var playing: Bool { player.isPlaying(row.file, at: line.start) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button {
                guard let audio = controller.audioURL(row.file) else { return }
                player.toggle(audio, file: row.file, from: line.start, to: line.end + 0.3)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: playing ? "stop.fill" : "play.fill")
                        .font(.system(size: 8))
                        .opacity(hovering || playing ? 1 : 0)
                    Text(Self.clock.string(from: row.start.addingTimeInterval(line.start)))
                        .font(.system(size: 12, design: .monospaced))
                }
                .foregroundStyle(playing ? Palette.blue : Palette.grey)
                .frame(width: 76, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .disabled(controller.audioURL(row.file) == nil)

            (Text(name).font(.label) + Text("  ") + Text(line.text))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? Palette.hover : Color.clear))
        .onHover { hovering = $0 }
        .contextMenu {
            // A line the model gave to the wrong voice.
            ForEach(Array(transcript.voices.enumerated()), id: \.offset) { voice, entry in
                Button("This Line Is \(controller.people.label(entry.person))") {
                    controller.setVoice(ofLine: index, in: row.file, to: voice)
                }
                .disabled(voice == line.voice)
            }
        }
    }

    private var name: String {
        transcript.voices.indices.contains(line.voice) ? controller.people.label(transcript.voices[line.voice].person) : "Unknown"
    }

    /// The time of day as the notes write it.
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// Says who a voice is: type a name, or pick someone already known.
struct NamePicker: View {
    @EnvironmentObject private var controller: ImportController
    var current: String
    var choose: (String) -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    private var matches: [Person] {
        let typed = name.trimmingCharacters(in: .whitespaces).lowercased()
        return controller.people.persons
            .filter { $0.name != nil && (typed.isEmpty || $0.name!.lowercased().contains(typed)) && $0.name != current }
            .sorted { $0.seconds > $1.seconds }
            .prefix(6)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Who is this?", text: $name)
                .filled()
                .focused($focused)
                .onSubmit { if !name.trimmingCharacters(in: .whitespaces).isEmpty { choose(name) } }
            ForEach(matches) { person in
                Button { choose(person.name ?? "") } label: {
                    Text(person.name ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .row()
                }
                .buttonStyle(.plain)
            }
        }
        .font(.text)
        .foregroundStyle(Palette.ink)
        .padding(10)
        .frame(width: 230)
        .preferredColorScheme(.light)
        .onAppear {
            name = current
            focused = true
        }
    }
}

/// Lays chips out left to right, wrapping.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, point) in zip(subviews, arrange(bounds.width, subviews).points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), points)
    }
}
