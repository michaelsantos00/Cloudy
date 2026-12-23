import FileProvider
import Foundation

/// Foundation may report a generic Cocoa write failure for an eviction.
/// Only unwrap a single cause. Never retry a mixed or ambiguous error.
enum RemovalFailure {
    case blocked, busy, unsynced, other

    init(_ error: Error) {
        var cause = error as NSError
        for _ in 0..<8 {
            let children = cause.underlyingErrors
            if children.isEmpty {
                switch (cause.domain, cause.code) {
                case (NSFileProviderErrorDomain, NSFileProviderError.Code.nonEvictable.rawValue):
                    self = .blocked
                case (NSFileProviderErrorDomain, NSFileProviderError.Code.unsyncedEdits.rawValue):
                    self = .unsynced
                case (NSPOSIXErrorDomain, Int(EBUSY)):
                    self = .busy
                default:
                    self = .other
                }
                return
            }
            guard cause.domain == NSCocoaErrorDomain, cause.code == NSFileWriteUnknownError,
                  children.count == 1 else { break }
            cause = children[0] as NSError
        }
        self = .other
    }

    var reason: String? {
        switch self {
        case .blocked:
            return "iCloud blocked removal (−2008). Check Keep Downloaded on the file and its parent folders, or try Remove Download in Finder."
        case .busy:
            return "The file is in use. Close it and hide Finder’s preview pane before trying again."
        case .unsynced:
            return "iCloud is still syncing changes to this file."
        case .other:
            return nil
        }
    }
}

#if !APPSTORE
/// One per pass. On some Macs the Finder action and brctl work even when
/// evictUbiquitousItem reports nonEvictable for an uploaded, unpinned file.
struct RemovalRecovery {
    static let preferenceKey = "retryBlockedRemovals"

    enum Eligibility { case ready, skip, unavailable }
    private let enabled: Bool
    private var failures = 0

    init(enabled: Bool) { self.enabled = enabled }

    mutating func retry(
        _ item: URL, failure: RemovalFailure, isPackage: Bool,
        check: (URL) -> Eligibility = eligibility,
        evict: (URL) -> Bool = evictDownload,
        verify: (URL) -> Bool = isDataless
    ) -> Bool {
        guard enabled, failure == .blocked, !isPackage, failures < 2, !Task.isCancelled else { return false }
        switch check(item) {
        case .skip: return false
        case .unavailable:
            failures += 1
            return false
        case .ready: break
        }
        guard !Task.isCancelled, evict(item), verify(item) else {
            failures += 1
            return false
        }
        failures = 0
        return true
    }

    private static func eligibility(_ item: URL) -> Eligibility {
        // Read fresh metadata. Never pass a directory, link or another provider's file to brctl.
        let url = URL(fileURLWithPath: item.path, isDirectory: false)
        guard CloudFiles.path(url.path, isWithin: CloudFiles.iCloudDrive.path),
              url.resolvingSymlinksInPath().path == url.path,
              let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey,
                .ubiquitousItemUploadingErrorKey, .ubiquitousItemHasUnresolvedConflictsKey
              ]),
              values.isRegularFile == true, values.isSymbolicLink == false, values.isPackage == false,
              values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .current,
              values.ubiquitousItemIsUploaded == true, values.ubiquitousItemIsUploading == false,
              values.ubiquitousItemIsDownloading == false, values.ubiquitousItemUploadingError == nil,
              values.ubiquitousItemHasUnresolvedConflicts == false
        else { return .skip }

        // The effective pin includes any Keep Downloaded setting on a parent.
        // Inspect only this file, without requesting access to parent folders.
        guard let status = run("/usr/bin/fileproviderctl", ["evaluate", url.path]) else { return .unavailable }
        return eligibility(from: status)
    }

    static func eligibility(from status: String) -> Eligibility {
        // This text format isn't a stable API. Missing or duplicate flags must fail closed.
        let expected: [Substring: Substring] = [
            "isKeepDownloaded": "0;", "isDownloaded": "1;", "isUploaded": "1;",
            "isDownloading": "0;", "isUploading": "0;", "isSyncPaused": "0;",
            "hasUnresolvedConflicts": "0;"
        ]
        var seen = Set<Substring>()
        var result = Eligibility.ready
        for line in status.split(whereSeparator: \.isNewline) {
            // Recognise the field before validating its syntax so a conflicting
            // "isKeepDownloaded=1;" can't be mistaken for an unrelated line.
            let key = line.split(maxSplits: 1) { !$0.isLetter && !$0.isNumber && $0 != "_" }.first
            guard let key, let value = expected[key] else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[0] == key, parts[1] == "=",
                  parts[2] == "0;" || parts[2] == "1;", seen.insert(key).inserted
            else { return .unavailable }
            if parts[2] != value { result = .skip }
        }
        return seen.count == expected.count ? result : .unavailable
    }

    private static func evictDownload(_ url: URL) -> Bool {
        run("/usr/bin/brctl", ["evict", url.path]) != nil
    }

    private static func isDataless(_ url: URL) -> Bool {
        // The command may finish before APFS has updated the file flags.
        for attempt in 0...10 {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
            if attempt < 10 { Thread.sleep(forTimeInterval: 0.05) }
        }
        return false
    }

    private static func run(_ tool: String, _ arguments: [String]) -> String? {
        guard !CloudFiles.isSandboxed else { return nil }
        let command = Process()
        command.executableURL = URL(fileURLWithPath: tool)
        command.arguments = arguments
        command.standardInput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        let output = Pipe()
        command.standardOutput = output
        let finished = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in finished.signal() }
        do { try command.run() } catch { return nil }
        guard finished.wait(timeout: .now() + 10) == .success else {
            if command.isRunning { command.terminate() }
            return nil
        }
        guard command.terminationReason == .exit, command.terminationStatus == 0 else { return nil }
        return String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }
}
#endif
