import CoreServices
import Foundation

/// Calls back, on the main queue, when anything in a folder changes from
/// outside: a recording deleted in Finder, a note edited in Engelbart.
/// Changes inside `.omi-import` are the app's own and are ignored. Several
/// changes close together are one call.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let changed: @MainActor () -> Void
    private let folder: String

    init(folder: URL, changed: @escaping @MainActor () -> Void) {
        self.folder = folder.standardizedFileURL.path
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            guard list.prefix(count).contains(where: { !$0.contains("/.omi-import/") && !$0.hasSuffix("/.omi-import") }) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { watcher.changed() } }
        }
        stream = FSEventStreamCreate(nil, callback, &context, [self.folder] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
