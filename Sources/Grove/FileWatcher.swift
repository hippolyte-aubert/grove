import CoreServices
import Foundation

/// Reports changes anywhere under a folder, coalesced by FSEvents.
final class FileWatcher {
    private var stream: FSEventStreamRef?
    private let handler: (Set<String>?) -> Void

    /// The handler gets the changed paths, or nil when there were too many for macOS to list.
    init(paths: [String], handler: @escaping (Set<String>?) -> Void) {
        self.handler = handler
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            if (0..<count).contains(where: { flags[$0] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 }) { return watcher.handler(nil) }
            // Lock files appear and vanish around every git command; the real change follows.
            let names = (unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []).filter { !$0.hasSuffix(".lock") }
            if !names.isEmpty { watcher.handler(Set(names)) }
        }
        stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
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
