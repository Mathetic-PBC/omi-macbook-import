import AppKit
import Combine
import OmiImportCore
import SwiftUI

/// The program starts here. Run as `OmiImport --transcribe` it is the speech
/// helper and never shows anything; otherwise it is the app.
@main
enum Entry {
    static func main() {
        if SpeechWorker.isWanted { SpeechWorker.run() }
        OmiImportApp.main()
    }
}

struct OmiImportApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var controller = ImportController.shared

    var body: some Scene {
        MenuBarExtra(isInserted: .constant(!Headless.on)) {
            MenuContent().environmentObject(controller)
        } label: {
            Image(systemName: controller.isBusy ? "waveform.badge.plus" : "waveform")
        }
    }
}

/// A scripted run that must not be seen: no menu bar item, and a window
/// drawn for snapshots without being put on any screen. Debug builds only.
enum Headless {
    #if DEBUG
    static let on = ProcessInfo.processInfo.environment["OMI_IMPORT_HEADLESS"] == "1"
    #else
    static let on = false
    #endif
}

private struct MenuContent: View {
    @EnvironmentObject private var controller: ImportController

    var body: some View {
        if let pendant = controller.pendant {
            Text(pendantLine(pendant))
        }
        ForEach(Array(controller.statusLines.enumerated()), id: \.offset) { _, line in Text(line.text) }
        Divider()
        Button("Open Engelbart Recorder") { AppDelegate.showWindow() }
            .keyboardShortcut("o")
        if let muted = controller.pendant?.muted {
            Button(muted ? "Unmute the Pendant" : "Mute the Pendant") { controller.wish { $0.muted = !muted } }
        }
        Button("Check Now") { controller.checkNow() }
            .disabled(controller.settings.destination == nil)
        Button("Open Folder") { controller.openFolder() }
            .disabled(controller.settings.destination == nil)
        Divider()
        Button("Quit Engelbart Recorder") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func pendantLine(_ pendant: PendantReport) -> String {
        guard pendant.connected else { return "Pendant away" }
        let state = pendant.muted == true ? "Muted" : "Recording"
        return "\(state)\(pendant.battery.map { " · \($0)%" } ?? "")"
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var window: NSWindow?
    private var themeWatch: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.apply(ImportController.shared.settings.theme)
        themeWatch = ImportController.shared.$settings.map(\.theme).removeDuplicates().sink { theme in
            Task { @MainActor in Self.apply(theme) }
        }
        #if DEBUG
        // A debug build only ever runs against a folder of its own.
        guard Paths.isOverridden else {
            NSLog("Engelbart Recorder debug builds need OMI_IMPORT_HOME set. Exiting.")
            exit(0)
        }
        if let theme = ProcessInfo.processInfo.environment["OMI_IMPORT_THEME"].flatMap(Theme.init(rawValue:)) {
            ImportController.shared.settings.theme = theme
            Self.apply(theme)
        }
        // OMI_IMPORT_ARRANGE_ONCE=1: sets damaged recordings aside, arranges
        // the notes, prints what it found, and quits.
        if ProcessInfo.processInfo.environment["OMI_IMPORT_ARRANGE_ONCE"] == "1" {
            let controller = ImportController.shared
            controller.reloadLibrary(quarantine: true)
            let pendant = controller.conversations.filter { !$0.fromCloud }
            let cloud = controller.conversations.filter(\.fromCloud)
            print("recordings: \(controller.recordings.count)")
            print("conversations: \(pendant.count) from \(pendant.reduce(0) { $0 + $1.parts.count }) recordings; \(pendant.filter { $0.parts.count > 1 }.count) of more than one")
            print("in engelbart: pendant \(pendant.filter(\.inEngelbart).count) of \(pendant.count), cloud \(cloud.filter(\.inEngelbart).count) of \(cloud.count)")
            print("people: \(controller.people.persons.count) (\(controller.people.persons.filter { $0.name != nil }.count) named), learning from \(controller.people.learnFrom.map { $0.formatted() } ?? "always")")
            print("media: \(pendant.filter(\.media).map(\.id))")
            print("unnamed: \(controller.unnamed.count)")
            for item in controller.unnamed {
                print("  \(controller.label(item)) \(Int(item.seconds)) s in \(item.recordings) recordings, sample \(controller.sample(item).map { "\($0.file) at \(Int($0.start)) s" } ?? "-")")
            }
            for row in pendant.sorted(by: { $0.start < $1.start }) {
                print("  \(row.id) parts \(row.parts.count) \(Int(row.seconds)) s speech \(Int(row.speech ?? -1))\(row.media ? " media" : "") \(row.verdict) \(row.note ?? "-")")
            }
            exit(0)
        }
        if let path = ProcessInfo.processInfo.environment["OMI_IMPORT_SNAPSHOT"] {
            Self.snapshot(to: path)
            return
        }
        // OMI_IMPORT_ENGELBART=status|add with OMI_IMPORT_ENGELBART_FOLDER:
        // runs the library bridge once, prints what happened, and quits.
        if let command = ProcessInfo.processInfo.environment["OMI_IMPORT_ENGELBART"],
           let folder = ProcessInfo.processInfo.environment["OMI_IMPORT_ENGELBART_FOLDER"] {
            guard let install = Engelbart.detect() else { print("engelbart: not found"); exit(1) }
            print("library: \(install.library.path)")
            print("runtime: \(install.runtime.path)")
            print("open in: \(Engelbart.holders(of: install))")
            let url = URL(fileURLWithPath: folder, isDirectory: true)
            print("can list: \(Engelbart.canList(url))")
            do {
                print("result: \(try Engelbart.run(command, folder: url, name: url.lastPathComponent, install: install))")
                exit(0)
            } catch {
                print("refused: \(error.localizedDescription)")
                exit(2)
            }
        }
        #endif
        let controller = ImportController.shared
        controller.start()
        if controller.settings.destination == nil || controller.settings.mailbox == nil { Self.showWindow() }
    }

    static func apply(_ theme: Theme) {
        NSApp.appearance = theme.appearance
        window?.appearance = theme.appearance
    }

    /// Clicking the app again in Finder opens the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Self.showWindow()
        return false
    }

    static func showWindow() {
        if window == nil {
            let root = MainView().environmentObject(ImportController.shared)
            let made = NSWindow(contentViewController: NSHostingController(rootView: root))
            made.title = "Engelbart Recorder"
            made.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            made.titlebarAppearsTransparent = true
            made.titleVisibility = .hidden
            made.appearance = ImportController.shared.settings.theme.appearance
            made.setContentSize(NSSize(width: 1080, height: 700))
            made.contentMinSize = NSSize(width: 900, height: 520)
            made.isReleasedWhenClosed = false
            made.center()
            made.setFrameAutosaveName("OmiImportMain")
            made.backgroundColor = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.04, alpha: 1) : .white }
            window = made
        }
        if Headless.on {
            window?.alphaValue = 0
            window?.ignoresMouseEvents = true
            window?.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window?.orderBack(nil)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

#if DEBUG
extension AppDelegate {
    /// Draws the window into a PNG and quits, so a build can be looked at
    /// without anything appearing on screen. OMI_IMPORT_PANE picks the pane,
    /// OMI_IMPORT_SELECT the row in it, OMI_IMPORT_SIZE the size ("1080x700").
    static func snapshot(to path: String) {
        ImportController.shared.loadForSnapshot()
        showWindow()
        let size = (ProcessInfo.processInfo.environment["OMI_IMPORT_SIZE"] ?? "1080x700").split(separator: "x").compactMap { Double($0) }
        if size.count == 2 { window?.setContentSize(NSSize(width: size[0], height: size[1])) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard let view = window?.contentView?.superview ?? window?.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            exit(0)
        }
    }
}
#endif
