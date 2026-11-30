import OmiImportCore
import SwiftUI
import UIKit
import VisionKit

@main
struct EngelbartApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var relay = Relay.shared

    init() {
        // Bluetooth is set up as the app starts, not when the screen
        // appears: iOS starts the app in the background for the pendant, and
        // then no screen ever does.
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["OMI_RELAY_CHECK_ZIP"] {
            // Reads a firmware zip the way an update would, and says what is in it.
            FirmwareCenter.describe(URL(fileURLWithPath: path))
        }
        if let appearance = environment["OMI_RELAY_APPEARANCE"] {
            UserDefaults.standard.set(appearance, forKey: Appearance.key)
        }
        if let name = environment["OMI_RELAY_SAMPLE"] {
            let sample = Relay.Sample(rawValue: name) ?? .recording
            Relay.shared.loadSample(sample)
            let firmware: FirmwareCenter.Sample
            switch environment["OMI_RELAY_FIRMWARE"] {
            case "offered": firmware = .offered
            case "failed": firmware = .failed
            default: firmware = sample == .updating ? .updating : .upToDate
            }
            FirmwareCenter.shared.loadSample(firmware, relay: Relay.shared)
            return
        }
        #endif
        Relay.shared.start()
        #if DEBUG
        if environment["OMI_RELAY_FIXTURE"] == "1" { Relay.shared.plantFixture() }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(relay)
        }
    }
}

/// The two screens, in the chosen appearance (dark unless set to light).
struct RootView: View {
    @EnvironmentObject private var relay: Relay
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Appearance.key) private var appearance = Appearance.dark.rawValue
    @State private var path: [Screen] = RootView.startingPath

    var body: some View {
        let scheme = (Appearance(rawValue: appearance) ?? .dark).scheme
        let theme = Theme.of(scheme)
        NavigationStack(path: $path) {
            MainView(path: $path, frozenMute: Self.debugValue("OMI_RELAY_MUTE_PROGRESS").flatMap(Double.init))
                .navigationDestination(for: Screen.self) { screen in
                    switch screen {
                    case .device:
                        DeviceView(path: $path, scrollTo: Self.debugValue("OMI_RELAY_SCROLL"), showing: Self.debugValue("OMI_RELAY_SHOW"))
                    case .log:
                        LogView()
                    }
                }
        }
        .environment(\.theme, theme)
        .tint(theme.acc)
        .preferredColorScheme(scheme)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                relay.reload()
                relay.refresh()
            }
        }
    }

    private static func debugValue(_ key: String) -> String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment[key]
        #else
        return nil
        #endif
    }

    private static var startingPath: [Screen] {
        switch debugValue("OMI_RELAY_SCREEN") {
        case "device": return [.device]
        case "log": return [.device, .log]
        default: return []
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// iOS started the app to say uploads finished while it wasn't running.
    /// The uploader keeps the handler until the session has delivered them,
    /// or calls it at once if that already happened.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            Relay.shared.start()
            Relay.shared.uploader?.whenEventsDelivered = completionHandler
        }
    }
}

/// The camera, looking for the Mac's QR code.
struct Scanner: UIViewControllerRepresentable {
    var found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void

        init(found: @escaping (String) -> Void) {
            self.found = found
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                if let text = code.payloadStringValue { found(text) }
            }
        }
    }
}
