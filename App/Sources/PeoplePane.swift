import AppKit
import OmiImportCore
import SwiftUI

/// "Who's this?" first: the voices waiting for a name. Then everyone named.
struct PeoplePane: View {
    static let who = "?who"

    @EnvironmentObject private var controller: ImportController
    @Binding var selection: String?
    /// Opens a conversation in Recordings.
    var open: (String) -> Void

    private var named: [Person] {
        controller.people.persons.filter { $0.name != nil }
            .sorted { ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending }
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    Button { selection = Self.who } label: {
                        HStack {
                            Text("Who's this?")
                            Spacer()
                            if !controller.unnamed.isEmpty {
                                Text("\(controller.unnamed.count)").font(.small).foregroundStyle(Palette.blue)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .row(selected: selection == Self.who)
                    }
                    .buttonStyle(.plain)
                    if !named.isEmpty {
                        Text("People")
                            .font(.small)
                            .foregroundStyle(Palette.grey)
                            .padding(.horizontal, 10)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                    }
                    ForEach(named) { person in
                        Button { selection = person.id } label: {
                            HStack {
                                Text(person.label)
                                Spacer()
                                Text(RecordingLayout.length(controller.heard(person.id).seconds)).font(.small).foregroundStyle(Palette.grey)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 34)
                            .row(selected: selection == person.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 30)
                .padding(.bottom, 12)
            }
            .frame(width: 260)
            Rectangle().fill(Palette.edge).frame(width: 1)
            SwiftUI.Group {
                if selection == Self.who || selection == nil {
                    WhoIsThis(open: open)
                } else if let person = controller.people[selection ?? ""] {
                    PersonDetail(person: person, open: open) { selection = $0 }.id(person.id)
                } else {
                    WhoIsThis(open: open)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if selection == nil { selection = Self.who } }
        .onChange(of: selection) { _, _ in Player.shared.stop() }
    }
}

/// Every voice waiting for a name, each with a stretch of it alone to
/// listen to and a field for the name. Naming one names it everywhere it
/// was heard, and in every recording that sounds like it.
private struct WhoIsThis: View {
    @EnvironmentObject private var controller: ImportController
    var open: (String) -> Void
    /// The date shown, applied by Relearn.
    @State private var from = Settings.defaultLearnFrom
    @State private var confirmingRelearn = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Who's this?").font(.heading)
                HStack(spacing: 8) {
                    Text("Learn voices from")
                    DatePicker("", selection: $from, displayedComponents: [.date])
                        .labelsHidden()
                        .datePickerStyle(.field)
                        .fixedSize()
                    Button("Relearn…") { confirmingRelearn = true }.buttonStyle(QuietButton())
                }
                if controller.unnamed.isEmpty {
                    Text("Nobody waiting").foregroundStyle(Palette.grey)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(controller.unnamed) { item in
                            UnnamedRow(item: item, open: open)
                        }
                    }
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 34)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { from = controller.settings.learnFrom }
        .confirmationDialog("Relearn voices from \(from.formatted(date: .abbreviated, time: .omitted))?",
                            isPresented: $confirmingRelearn) {
            Button("Relearn") { controller.relearn(from: Calendar.current.startOfDay(for: from)) }
        } message: {
            Text("Names stay. Nameless voices heard only before then, or on TV, are forgotten.")
        }
    }
}

private struct UnnamedRow: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var item: Unnamed
    var open: (String) -> Void
    @State private var name = ""

    private var owner: String { "sample:\(item.id)" }

    var body: some View {
        let said = controller.sampleLine(item)
        HStack(alignment: .center, spacing: 12) {
            Button {
                if player.owner == owner { player.stop() } else if let sample = controller.sample(item), let audio = controller.audioURL(sample.file) {
                    player.play([.init(url: audio, file: sample.file, from: sample.start, to: sample.end)], owner: owner)
                }
            } label: {
                Image(systemName: player.owner == owner ? "stop.fill" : "play.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Palette.tint))
            }
            .buttonStyle(.plain)
            .disabled(controller.sample(item).flatMap { controller.audioURL($0.file) } == nil)

            VStack(alignment: .leading, spacing: 2) {
                if !said.text.isEmpty { Text(said.text).lineLimit(2).textSelection(.enabled) }
                Button {
                    if let file = controller.sample(item)?.file ?? item.members.first?.file { open(file) }
                } label: {
                    Text(([controller.label(item), RecordingLayout.length(item.seconds),
                           item.recordings > 1 ? "\(item.recordings) recordings" : nil, said.at?.stamp] as [String?])
                        .compactMap { $0 }.joined(separator: " · "))
                }
                .buttonStyle(.plain)
                .font(.small)
                .foregroundStyle(Palette.grey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            TextField("", text: $name)
                .placeholder("Name", when: name.isEmpty)
                .filled()
                .frame(width: 150)
                .onSubmit {
                    let typed = name.trimmingCharacters(in: .whitespaces)
                    guard !typed.isEmpty else { return }
                    player.stop(owner: owner)
                    controller.name(item, typed)
                    name = ""
                }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .row()
    }
}

private struct PersonDetail: View {
    @EnvironmentObject private var controller: ImportController
    @ObservedObject private var player = Player.shared
    var person: Person
    var open: (String) -> Void
    /// Tells the list who is left after a merge.
    var select: (String?) -> Void
    @State private var name = ""
    @State private var confirmingForget = false

    private struct Sample: Identifiable {
        var id: String { "\(file)#\(line.start)" }
        var file: String
        var start: Date
        var line: Transcript.Line
    }

    /// The longest things they said, two from each of the latest four recordings.
    private var samples: [Sample] {
        controller.heard(person.id).recordings.prefix(4).flatMap { file -> [Sample] in
            guard let transcript = controller.transcripts[file], let recording = controller.recordings[file] else { return [] }
            let voices = Set(transcript.voices.indices.filter { transcript.voices[$0].person == person.id })
            return transcript.lines.filter { voices.contains($0.voice) }
                .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                .prefix(2)
                .map { Sample(file: file, start: recording.start, line: $0) }
        }
    }

    var body: some View {
        let heard = controller.heard(person.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("", text: $name)
                            .placeholder(person.label, when: name.isEmpty)
                            .filled()
                            .font(.heading)
                            .frame(maxWidth: 300)
                            .onSubmit(save)
                        Button("Save", action: save)
                            .buttonStyle(InkButton())
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == person.name)
                    }
                    Text("\(RecordingLayout.length(heard.seconds)) in \(heard.recordings.count) recording\(heard.recordings.count == 1 ? "" : "s")")
                        .foregroundStyle(Palette.grey)
                }

                if !samples.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(samples) { sample in
                            let owner = "sample:\(sample.id)"
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Button {
                                    if player.owner == owner { player.stop() } else if let audio = controller.audioURL(sample.file) {
                                        player.play([.init(url: audio, file: sample.file, from: sample.line.start, to: sample.line.end + 0.3)], owner: owner)
                                    }
                                } label: {
                                    Image(systemName: player.owner == owner ? "stop.fill" : "play.fill")
                                        .font(.system(size: 10))
                                        .frame(width: 26, height: 26)
                                        .background(Circle().fill(Palette.tint))
                                }
                                .buttonStyle(.plain)
                                .disabled(controller.audioURL(sample.file) == nil)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sample.line.text).lineLimit(3).textSelection(.enabled)
                                    Button(sample.start.addingTimeInterval(sample.line.start).stamp) {
                                        open(sample.file)
                                    }
                                    .buttonStyle(.plain)
                                    .font(.small)
                                    .foregroundStyle(Palette.blue)
                                }
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    let others = controller.people.persons.filter { $0.id != person.id && $0.name != nil }
                    if !others.isEmpty {
                        Menu("Same Person As…") {
                            ForEach(others.sorted { ($0.name ?? "") < ($1.name ?? "") }) { other in
                                Button(other.label) {
                                    controller.merge(person: person.id, into: other.id)
                                    select(other.id)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Palette.tint))
                    }
                    Button("Forget…") { confirmingForget = true }
                        .buttonStyle(QuietButton(tone: Palette.red))
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 34)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { name = person.name ?? "" }
        .confirmationDialog("Forget \(person.label)?", isPresented: $confirmingForget) {
            Button("Forget", role: .destructive) {
                controller.forget(person: person.id)
                select(nil)
            }
        } message: {
            Text("What they said becomes Unknown.")
        }
    }

    private func save() {
        let typed = name.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return }
        let existing = controller.people.persons.first { $0.id != person.id && $0.name?.caseInsensitiveCompare(typed) == .orderedSame }
        controller.rename(person: person.id, to: typed)
        // Someone already had the name: the two are now that one person.
        if let existing { select(existing.id) }
    }
}
