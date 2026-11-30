import AppKit
import OmiImportCore
import SwiftUI

/// Conversations under their days, newest first, from the pendant or from
/// Omi's cloud; the one selected on the right, with what was said and who
/// said it.
struct RecordingsPane: View {
    enum Source: String, CaseIterable {
        case pendant, cloud
        var title: String { self == .pendant ? "Pendant" : "Omi's cloud" }
    }

    @EnvironmentObject private var controller: ImportController
    @Binding var selection: String?
    @Binding var source: Source
    @State private var search = ""
    @State private var expanded: Set<String> = []
    /// A part clicked in the list: the transcript scrolls to it.
    @State private var jump: String?

    private var ofSource: [ConversationRow] {
        controller.conversations.filter { $0.fromCloud == (source == .cloud) }
    }

    private var shown: [ConversationRow] {
        let words = search.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return ofSource }
        return ofSource.filter { row in
            let names = row.speakers.map { controller.people.label($0) }.joined(separator: " ")
            let said = row.parts.compactMap { controller.transcripts[$0.file] }.flatMap(\.lines).map(\.text).joined(separator: " ")
            let hay = "\(names) \(said) \(row.preview) \(row.start.dayHeading)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    private var days: [(day: Date, rows: [ConversationRow])] {
        let calendar = Calendar.current
        return Dictionary(grouping: shown) { calendar.startOfDay(for: $0.start) }
            .map { (day: $0.key, rows: $0.value.sorted { $0.start > $1.start }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        HStack(spacing: 0) {
            list
            Rectangle().fill(Palette.edge).frame(width: 1)
            SwiftUI.Group {
                if let row = shown.first(where: { $0.id == selection }) {
                    ConversationDetail(row: row, jump: $jump).id(row.id)
                } else {
                    Text(ofSource.isEmpty ? empty : "")
                        .foregroundStyle(Palette.grey)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            keepSelection()
            #if DEBUG
            // OMI_IMPORT_EXPAND=1: a snapshot shows the selected conversation's parts.
            if ProcessInfo.processInfo.environment["OMI_IMPORT_EXPAND"] == "1" {
                DispatchQueue.main.async { if let selection { expanded.insert(selection) } }
            }
            #endif
        }
        .onChange(of: shown.map(\.id)) { _, _ in keepSelection() }
        .onChange(of: selection) { _, _ in Player.shared.stop() }
    }

    /// The selection stays while its conversation is in the list; otherwise
    /// the newest one shown is selected.
    private func keepSelection() {
        if selection == nil || !shown.contains(where: { $0.id == selection }) { selection = shown.first?.id }
    }

    private var empty: String {
        if controller.settings.destination == nil { return "Choose a folder in Setup" }
        if source == .cloud { return controller.cloudConnected ? "Nothing copied yet" : "No developer key in Setup" }
        if controller.settings.mailbox == nil { return "Pair your phone in Setup" }
        return "Nothing yet"
    }

    private var list: some View {
        VStack(spacing: 8) {
            Segmented(selection: $source, options: Source.allCases.map { ($0, $0.title) })
                .padding(.top, 30)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Palette.grey)
                TextField("", text: $search).textFieldStyle(.plain).placeholder("Search", when: search.isEmpty)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.tint))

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
                            Button { selection = row.id } label: {
                                ConversationRowView(row: row, open: expanded.contains(row.id)) {
                                    if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                                }
                            }
                            .buttonStyle(.plain)
                            .row(selected: selection == row.id)
                            if expanded.contains(row.id) {
                                ForEach(row.parts) { part in
                                    Button {
                                        selection = row.id
                                        jump = part.file
                                    } label: {
                                        HStack(spacing: 8) {
                                            Text(part.start.clockSeconds).monospacedDigit()
                                            Spacer()
                                            Text(RecordingLayout.length(part.seconds))
                                        }
                                        .font(.small)
                                        .foregroundStyle(Palette.dim)
                                        .padding(.leading, 30)
                                        .padding(.trailing, 10)
                                        .frame(height: 26)
                                        .row()
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 310)
    }
}

/// Two or three choices side by side, the chosen one filled.
struct Segmented<Value: Hashable>: View {
    @Binding var selection: Value
    var options: [(Value, String)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                Button { selection = value } label: {
                    Text(title)
                        .font(.small.weight(selection == value ? .medium : .regular))
                        .foregroundStyle(selection == value ? Palette.ink : Palette.grey)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selection == value ? Palette.page : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9).fill(Palette.tint))
    }
}

private struct ConversationRowView: View {
    @EnvironmentObject private var controller: ImportController
    var row: ConversationRow
    var open: Bool
    var toggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.fromCloud ? row.start.clock : row.timeRange)
                        .font(.label)
                        .monospacedDigit()
                    if row.seconds > 0 { Text(RecordingLayout.length(row.seconds)).foregroundStyle(Palette.grey) }
                    Spacer(minLength: 4)
                    if row.parts.contains(where: { controller.transcribing == $0.file }) {
                        ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 14, height: 14)
                    } else if !row.inEngelbart {
                        Image(systemName: "eye.slash").font(.system(size: 10)).foregroundStyle(Palette.faint)
                            .help("Not in Engelbart")
                    }
                }
                if !row.speakers.isEmpty {
                    Text(row.speakers.map { controller.people.label($0) }.joined(separator: ", ")).lineLimit(1)
                }
                Text(summary).font(.small).foregroundStyle(Palette.grey).lineLimit(1)
            }
            .opacity(row.inEngelbart ? 1 : 0.6)
            if row.parts.count > 1 {
                Button(action: toggle) {
                    HStack(spacing: 2) {
                        Text("\(row.parts.count)").font(.small)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .foregroundStyle(Palette.grey)
                    .frame(height: 20)
                    .padding(.horizontal, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "Hide parts" : "Show parts")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var summary: String {
        if !row.preview.isEmpty { return row.preview }
        if row.parts.contains(where: { controller.transcribing == $0.file }) { return "Transcribing" }
        if row.parts.allSatisfy(\.transcribed) { return "No speech" }
        return controller.settings.transcribe ? "Waiting" : "Not transcribed"
    }
}

extension ConversationRow {
    /// "10:45–11:17", or one time for something short.
    var timeRange: String {
        guard end.timeIntervalSince(start) >= 60, end.clock != start.clock else { return start.clock }
        return "\(start.clock)–\(end.clock)"
    }
}

// MARK: - One conversation

private struct ConversationDetail: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var row: ConversationRow
    @Binding var jump: String?
    @State private var naming: String?
    @State private var confirmingTrash = false

    /// Every line of every part, in time order, with where it is from.
    private var said: [Said] {
        row.parts.flatMap { part -> [Said] in
            guard let transcript = controller.transcripts[part.file] else { return [] }
            return transcript.lines.enumerated().map { Said(part: part, transcript: transcript, index: $0.offset, line: $0.element) }
        }
        .sorted { $0.at < $1.at }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if row.fromCloud {
                        CloudNote(text: controller.noteText(row))
                    } else if row.parts.contains(where: { controller.transcripts[$0.file] != nil }) {
                        voices
                        lines
                    } else {
                        waiting
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 34)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { scroll(proxy) }
            .onChange(of: jump) { _, _ in scroll(proxy) }
        }
        .confirmationDialog("Move this conversation to the Trash?", isPresented: $confirmingTrash) {
            Button("Move to Trash", role: .destructive) { controller.trash(row) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let jump else { return }
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(jump, anchor: .top) }
        DispatchQueue.main.async { self.jump = nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.fromCloud ? row.preview : row.start.dayHeading).font(.heading).lineLimit(2)
                Text(subtitle).foregroundStyle(Palette.grey).monospacedDigit()
            }
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if !row.fromCloud, row.parts.contains(where: { controller.audioURL($0.file) != nil }) {
                Button { playOrPause() } label: {
                    Label(player.isPlaying(row.id) ? "Pause" : "Play", systemImage: player.isPlaying(row.id) ? "pause.fill" : "play.fill")
                        .frame(minWidth: 64)
                }
                .buttonStyle(QuietButton())
            }
            HStack(spacing: 8) {
                Text("In Engelbart").foregroundStyle(row.edited ? Palette.grey : Palette.ink)
                InkToggle(isOn: Binding(get: { row.inEngelbart }, set: { controller.choose($0, for: row) }))
                    .disabled(row.edited)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.tint))
            .help(row.edited ? "Its note was edited, so it stays where it is" : "")
            Menu {
                if let note = row.note { Button("Show Note in Finder") { controller.reveal(note) } }
                if !row.fromCloud {
                    Button("Show Audio in Finder") { controller.reveal(row.parts[0].file) }
                    Button("Transcribe Again") { controller.transcribeAgain(row.files) }
                }
                if row.verdict == .chosen || row.verdict == .leftOut {
                    Button("Follow the Rule") { controller.choose(nil, for: row) }
                }
                Divider()
                Button("Move to Trash…") { confirmingTrash = true }
            } label: {
                Image(systemName: "ellipsis").frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.tint))
            Spacer()
        }
    }

    private var subtitle: String {
        var parts: [String] = [row.fromCloud ? "\(row.start.dayHeading), \(row.start.clock)" : row.timeRange]
        if row.seconds > 0 { parts.append(RecordingLayout.length(row.seconds)) }
        if row.parts.count > 1 { parts.append("\(row.parts.count) parts") }
        if let speech = row.speech, !row.fromCloud, controller.settings.transcribe { parts.append("\(RecordingLayout.length(speech)) speech") }
        if row.media { parts.append("TV") }
        if row.fromCloud { parts.append("Omi's cloud") }
        return parts.joined(separator: " · ")
    }

    private func playOrPause() {
        if player.owner == row.id {
            player.pause(!player.paused)
        } else {
            play(from: row.parts[0].file, at: 0)
        }
    }

    /// Plays from a point in one part to the end of the conversation.
    private func play(from file: String, at seconds: Double) {
        guard let first = row.parts.firstIndex(where: { $0.file == file }) else { return }
        let stretches = row.parts[first...].enumerated().compactMap { offset, part -> Player.Stretch? in
            controller.audioURL(part.file).map { Player.Stretch(url: $0, file: part.file, from: offset == 0 ? seconds : 0, to: nil) }
        }
        player.play(stretches, owner: row.id)
    }

    private var waiting: some View {
        HStack(spacing: 10) {
            if row.parts.contains(where: { controller.transcribing == $0.file }) {
                ProgressView().controlSize(.small)
                Text("Transcribing").foregroundStyle(Palette.grey)
            } else if row.parts.allSatisfy({ controller.audioURL($0.file) == nil }) {
                Text("Audio gone from the folder").foregroundStyle(Palette.grey)
            } else if controller.settings.transcribe {
                Text("Waiting to be transcribed").foregroundStyle(Palette.grey)
            } else {
                Button("Transcribe") {
                    controller.setTranscribe(true)
                    controller.transcribeAgain(row.files)
                }
                .buttonStyle(QuietButton())
            }
        }
    }

    private struct Chip: Identifiable {
        /// The person, or "" for everyone not matched to anybody.
        var id: String
        var seconds: Double
    }

    /// One chip a person heard here, most heard first, then one for all the
    /// voices nobody was matched to. Those are named from their lines.
    private var chips: [Chip] {
        var seconds: [String: Double] = [:]
        for part in row.parts {
            for voice in controller.transcripts[part.file]?.voices ?? [] { seconds[voice.person, default: 0] += voice.seconds }
        }
        let unknown = seconds.removeValue(forKey: "") ?? 0
        let people = seconds.map { Chip(id: $0.key, seconds: $0.value) }.sorted { $0.seconds > $1.seconds }
        return unknown >= 1 ? people + [Chip(id: "", seconds: unknown)] : people
    }

    private var voices: some View {
        FlowLayout(spacing: 6) {
            ForEach(chips) { chip in
                let named = controller.people[chip.id]?.name != nil
                Button { naming = chip.id } label: {
                    HStack(spacing: 5) {
                        Text(controller.people.label(chip.id)).foregroundStyle(named || chip.id.isEmpty ? Palette.ink : Palette.blue)
                        Text(RecordingLayout.length(chip.seconds)).foregroundStyle(Palette.grey)
                    }
                    .font(.small)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(named || chip.id.isEmpty ? Palette.tint : Palette.blueWash))
                }
                .buttonStyle(.plain)
                .disabled(chip.id.isEmpty)
                .help(chip.id.isEmpty ? "Click a line's name to say who it is" : "")
                .popover(isPresented: Binding(get: { naming == chip.id && !chip.id.isEmpty }, set: { if !$0 { naming = nil } }),
                         arrowEdge: .bottom) {
                    NamePicker(current: controller.people[chip.id]?.name ?? "") { name in
                        naming = nil
                        controller.rename(person: chip.id, to: name)
                    }
                    .environmentObject(controller)
                }
            }
        }
    }

    private var lines: some View {
        let all = said
        return LazyVStack(alignment: .leading, spacing: 2) {
            if all.isEmpty { Text("No speech").foregroundStyle(Palette.grey) }
            ForEach(Array(all.enumerated()), id: \.element.id) { offset, item in
                let firstOfPart = offset == 0 || all[offset - 1].part.file != item.part.file
                TranscriptLine(item: item, playing: isHeard(item)) {
                    if isHeard(item) {
                        player.pause(!player.paused)
                    } else {
                        play(from: item.part.file, at: item.line.start)
                    }
                }
                .padding(.top, firstOfPart && offset > 0 ? 14 : 0)
                .id(firstOfPart ? item.part.file : item.id)
            }
        }
        .frame(maxWidth: 680, alignment: .leading)
    }

    private func isHeard(_ item: Said) -> Bool {
        player.owner == row.id && player.file == item.part.file
            && player.seconds >= item.line.start && player.seconds < max(item.line.end, item.line.start + 0.5)
    }
}

/// A note copied from Omi's cloud, without what the header above already
/// says: the title and the list of facts under it. Headings and bold names
/// are drawn, not shown as marks.
private struct CloudNote: View {
    var text: String

    private var blocks: [String] {
        var lines = text.components(separatedBy: "\n")
        if lines.first?.hasPrefix("# ") == true { lines.removeFirst() }
        while let first = lines.first, first.isEmpty || first.hasPrefix("- ") { lines.removeFirst() }
        return lines.joined(separator: "\n").components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if block.hasPrefix("## ") {
                    Text(block.dropFirst(3)).font(.label).foregroundStyle(Palette.grey).padding(.top, 6)
                } else {
                    Text((try? AttributedString(markdown: block, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                         ?? AttributedString(block))
                        .lineSpacing(3)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: 640, alignment: .leading)
    }
}

/// One line said, with the part it is from.
struct Said: Identifiable {
    var part: ConversationRow.Part
    var transcript: Transcript
    var index: Int
    var line: Transcript.Line
    var id: String { "\(part.file)#\(index)" }
    var at: Date { part.start.addingTimeInterval(line.start) }
}

private struct TranscriptLine: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var item: Said
    var playing: Bool
    var press: () -> Void
    @State private var hovering = false
    @State private var naming = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(action: press) {
                HStack(spacing: 4) {
                    Image(systemName: playing && !player.paused ? "pause.fill" : "play.fill")
                        .font(.system(size: 8))
                        .opacity(hovering || playing ? 1 : 0)
                    Text(item.at.clockSeconds)
                        .font(.system(size: 12, design: .monospaced))
                }
                .foregroundStyle(playing ? Palette.blue : Palette.grey)
                .frame(width: 76, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .disabled(controller.audioURL(item.part.file) == nil)

            // The name says who; clicking it says someone else.
            Button { naming = true } label: {
                Text(name)
                    .font(.label)
                    .foregroundStyle(known ? Palette.ink : person.isEmpty ? Palette.grey : Palette.blue)
                    .lineLimit(1)
                    .frame(width: 92, alignment: .leading)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $naming, arrowEdge: .bottom) {
                NamePicker(current: currentName) { typed in
                    naming = false
                    controller.assign(voice: item.line.voice, in: item.part.file, to: typed)
                }
                .environmentObject(controller)
            }

            Text(item.line.text)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(playing ? Palette.blueWash : hovering ? Palette.hover : Color.clear))
        .onHover { hovering = $0 }
        .contextMenu {
            // A line the model gave to the wrong voice.
            ForEach(Array(item.transcript.voices.enumerated()), id: \.offset) { voice, entry in
                Button("Said by \(controller.people.label(entry.person))") {
                    controller.setVoice(ofLine: item.index, in: item.part.file, to: voice)
                }
                .disabled(voice == item.line.voice)
            }
        }
    }

    private var person: String {
        let voices = item.transcript.voices
        return voices.indices.contains(item.line.voice) ? voices[item.line.voice].person : ""
    }

    private var name: String { controller.people.label(person) }
    private var currentName: String { controller.people[person]?.name ?? "" }
    private var known: Bool { controller.people[person]?.name != nil }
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
            TextField("", text: $name)
                .placeholder("Who's this?", when: name.isEmpty)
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
        .preferredColorScheme(controller.settings.theme.scheme)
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
