import AppKit
import OmiImportCore
import SwiftUI

/// The window: a rail of four places on the left, the chosen one on the right.
struct MainView: View {
    enum Pane: String, CaseIterable {
        case recordings, people, pendant, setup

        var title: String {
            switch self {
            case .recordings: return "Recordings"
            case .people: return "People"
            case .pendant: return "Pendant"
            case .setup: return "Setup"
            }
        }

        var symbol: String {
            switch self {
            case .recordings: return "waveform"
            case .people: return "person.2"
            case .pendant: return "circle.circle"
            case .setup: return "slider.horizontal.3"
            }
        }
    }

    @EnvironmentObject private var controller: ImportController
    @State private var pane: Pane = .recordings
    /// The conversation open in Recordings, and which source the list shows.
    @State private var conversation: String?
    @State private var source: RecordingsPane.Source = .pendant
    /// The person open in People.
    @State private var person: String?

    var body: some View {
        HStack(spacing: 0) {
            rail
            SwiftUI.Group {
                switch pane {
                case .recordings: RecordingsPane(selection: $conversation, source: $source)
                case .people: PeoplePane(selection: $person) { file in
                    // A recording's conversation, wherever in it the recording is.
                    let row = controller.conversations.first { $0.id == file || $0.files.contains(file) }
                    source = row?.fromCloud == true ? .cloud : .pendant
                    conversation = row?.id
                    pane = .recordings
                }
                case .pendant: PendantPane()
                case .setup: SetupPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.page)
        }
        .font(.text)
        .foregroundStyle(Palette.ink)
        .background(Palette.page)
        .preferredColorScheme(controller.settings.theme.scheme)
        .onAppear {
            if controller.settings.destination == nil { pane = .setup }
            #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            if let wanted = environment["OMI_IMPORT_PANE"].flatMap(Pane.init(rawValue:)) { pane = wanted }
            if environment["OMI_IMPORT_SOURCE"] == "cloud" { source = .cloud }
            if let index = environment["OMI_IMPORT_SELECT"].flatMap(Int.init) {
                let rows = controller.conversations.filter { $0.fromCloud == (source == .cloud) }
                conversation = rows.indices.contains(index) ? rows[index].id : nil
                let named = controller.people.persons.filter { $0.name != nil }.sorted { ($0.name ?? "") < ($1.name ?? "") }
                person = index < 0 ? PeoplePane.who : named.indices.contains(index) ? named[index].id : nil
            }
            #endif
        }
        .alert(controller.engelbartQuestion?.title ?? "", isPresented: Binding(
            get: { controller.engelbartQuestion != nil },
            set: { if !$0 { controller.engelbartQuestion = nil } })
        ) {
            Button("Add to Engelbart") { controller.answerEngelbart(add: true) }
            Button("Not Now", role: .cancel) { controller.answerEngelbart(add: false) }
        } message: {
            Text(controller.engelbartQuestion?.message ?? "")
        }
    }

    private var rail: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Engelbart")
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.top, 34)
                .padding(.bottom, 12)
            ForEach(Pane.allCases, id: \.self) { item in
                Button { pane = item } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.symbol).font(.system(size: 13)).frame(width: 18)
                        Text(item.title)
                        Spacer()
                        if let mark = mark(for: item) {
                            Text(mark.text).font(.small).foregroundStyle(mark.blue ? Palette.blue : Palette.grey).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .row(selected: pane == item)
                }
                .buttonStyle(.plain)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                if let progress = controller.progress {
                    ProgressView(value: progress.fraction).tint(Palette.blue)
                }
                ForEach(Array(controller.statusLines.enumerated()), id: \.offset) { _, line in
                    Text(line.text).foregroundStyle(line.problem ? Palette.red : Palette.grey).lineLimit(3)
                }
            }
            .font(.small)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 8)
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .background(Palette.rail)
    }

    /// The small note at the end of a rail row; blue when it asks for something.
    private func mark(for pane: Pane) -> (text: String, blue: Bool)? {
        switch pane {
        case .recordings:
            let count = controller.conversations.filter { !$0.fromCloud }.count
            return count == 0 ? nil : ("\(count)", false)
        case .people:
            return controller.unnamed.isEmpty ? nil : ("\(controller.unnamed.count)", true)
        case .pendant:
            guard let pendant = controller.pendant else { return nil }
            if !pendant.connected { return ("away", false) }
            if pendant.muted == true { return ("muted", false) }
            return pendant.battery.map { ("\($0)%", false) }
        case .setup:
            return controller.settings.destination == nil || controller.settings.mailbox == nil ? ("to do", true) : nil
        }
    }
}

/// A page of settings-like rows: one column, kept narrow enough to read.
struct Page<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text(title).font(.heading)
                content
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 36)
            .padding(.top, 34)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
