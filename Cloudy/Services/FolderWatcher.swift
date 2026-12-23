import CoreServices
import Foundation

/// Something that changed under a watched folder.
struct FileChange: Equatable {
    var path: String
    /// Everything inside has to be looked at too: a folder that is new here or was moved in (its
    /// contents aren't reported one by one), or changes macOS lost track of.
    var includesContents = false

    init(path: String, includesContents: Bool = false) {
        self.path = path
        self.includesContents = includesContents
    }

    init(path: String, flags: Int) {
        let isFolder = flags & kFSEventStreamEventFlagItemIsDir != 0
        let isNew = flags & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed) != 0
        self.init(path: path, includesContents: flags & kFSEventStreamEventFlagMustScanSubDirs != 0 || (isFolder && isNew))
    }
}

/// Tells the app when something changes under the watched folders (a file downloaded by opening it,
/// a new file synced down, a download removed by macOS). Events arrive batched on the main queue.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let handler: ([FileChange]) -> Void

    init?(paths: [String], latency: TimeInterval = 3, handler: @escaping ([FileChange]) -> Void) {
        guard !paths.isEmpty else { return nil }
        self.handler = handler

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.handler((0..<min(count, paths.count)).map { FileChange(path: paths[$0], flags: Int(eventFlags[$0])) })
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
