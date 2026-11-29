import AppKit
import OmiImportCore
import SwiftUI

/// Everyone whose voice has been heard: named people first, then the voices
/// still waiting for a name, the most heard at the top.
struct PeoplePane: View {
    @EnvironmentObject private var controller: ImportController
    @Binding var selection: String?
    /// Opens a recording in Recordings.
    var open: (String) -> Void

    private var named: [Person] {
        controller.people.persons.filter { $0.name != nil }.sorted { ($0.name ?? "") .localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending }
    }

    private var unnamed: [Person] {
        controller.people.persons.filter { $0.name == nil }.sorted { $0.seconds > $1.seconds }
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    section("Named", named)
                    section("Not named yet", unnamed)
                }
                .padding(.horizontal, 8)
                .padding(.top, 22)
                .padding(.bottom, 12)
            }
            .frame(width: 300)
            Rectangle().fill(Palette.active).frame(width: 1)
            SwiftUI.Group {
                if let person = controller.people[selection ?? ""] {
                    PersonDetail(person: person, open: open) { selection = $0 }.id(person.id)
                } else {
                    Text(controller.people.persons.isEmpty ? "Nobody yet. Voices appear here once a recording is transcribed." : "Choose someone.")
                        .foregroundStyle(Palette.grey)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if selection == nil { selection = (unnamed.first ?? named.first)?.id } }
    }

    @ViewBuilder
    private func section(_ title: String, _ persons: [Person]) -> some View {
        if !persons.isEmpty {
            Text(title)
                .font(.small)
                .foregroundStyle(Palette.grey)
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 4)
            ForEach(persons) { person in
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

    /// The longest things they said, a few from each of the latest recordings.
    private var samples: [Sample] {
        let heard = controller.heard(person.id).recordings.prefix(4)
        return heard.flatMap { file -> [Sample] in
            guard let transcript = controller.transcripts[file], let row = controller.rows.first(where: { $0.file == file }) else { return [] }
            let voices = Set(transcript.voices.indices.filter { transcript.voices[$0].person == person.id })
            return transcript.lines.filter { voices.contains($0.voice) }
                .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                .prefix(2)
                .map { Sample(file: file, start: row.start, line: $0) }
        }
    }

    var body: some View {
        let heard = controller.heard(person.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField(person.label, text: $name)
                            .filled()
                            .font(.heading)
                            .frame(maxWidth: 300)
                            .onSubmit(save)
                        Button("Save", action: save)
                            .buttonStyle(InkButton())
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == person.name)
                    }
                    Text("\(RecordingLayout.length(heard.seconds)) of speech in \(heard.recordings.count) recording\(heard.recordings.count == 1 ? "" : "s")")
                        .foregroundStyle(Palette.grey)
                }

                if !samples.isEmpty {
                    Block(title: "What they sound like") {
                        ForEach(samples) { sample in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Button {
                                    guard let audio = controller.audioURL(sample.file) else { return }
                                    player.toggle(audio, file: sample.file, from: sample.line.start, to: sample.line.end + 0.3)
                                } label: {
                                    Image(systemName: player.isPlaying(sample.file, at: sample.line.start) ? "stop.fill" : "play.fill")
                                        .font(.system(size: 10))
                                        .frame(width: 26, height: 26)
                                        .background(Circle().fill(Palette.tint))
                                }
                                .buttonStyle(.plain)
                                .disabled(controller.audioURL(sample.file) == nil)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sample.line.text).lineLimit(3).textSelection(.enabled)
                                    Button(sample.start.addingTimeInterval(sample.line.start).formatted(date: .abbreviated, time: .shortened)) {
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
                    Button("Forget") { confirmingForget = true }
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
            Text("Their voice is no longer recognised, and what they said is marked Unknown.")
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
