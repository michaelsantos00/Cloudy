import Foundation

enum CloudProvider: Equatable, Sendable {
    case iCloud
    case synology
    case finder(String)

    static func identify(_ url: URL, home: URL, isUbiquitous: Bool) -> Self? {
        let library = home.appendingPathComponent("Library")
        if CloudFiles.path(url.path, isWithin: library.appendingPathComponent("Mobile Documents").path) {
            return .iCloud
        }
        guard isUbiquitous else { return nil }
        let storage = library.appendingPathComponent("CloudStorage")
        guard url.path != storage.path else { return nil }
        if CloudFiles.path(url.path, isWithin: storage.path),
           let domain = url.pathComponents.dropFirst(storage.pathComponents.count).first {
            let family = domain.prefix { $0 != "-" }
            switch family {
            case "SynologyDrive": return .synology
            case "OneDrive": return .finder("OneDrive")
            case "GoogleDrive": return .finder("Google Drive")
            case "Dropbox": return .finder("Dropbox")
            default: return .finder("Cloud storage")
            }
        }
        // Desktop and Documents can be presented outside Mobile Documents even when iCloud owns them.
        for folder in ["Desktop", "Documents"] where CloudFiles.path(url.path, isWithin: home.appendingPathComponent(folder).path) {
            return .iCloud
        }
        return .finder("Cloud storage")
    }

    var name: String {
        switch self {
        case .iCloud: "iCloud Drive"
        case .synology: "Synology Drive"
        case .finder(let name): name
        }
    }

    func supports(_ mode: SyncMode) -> Bool {
        switch mode {
        case .automatic: true
        case .keep: self == .iCloud || self == .synology
        case .cloudOnly: self == .iCloud
        }
    }
}

/// File-system helpers. None of these download anything: listing a folder and reading sizes
/// only touches metadata, so they are safe to run over cloud-only files.
enum CloudFiles {
    static let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// The real home folder. Inside the sandbox `NSHomeDirectory()` is the app's container.
    static let realHome: URL = {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()

    static let iCloudDrive = realHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)

    /// "~/Documents/Work" for a path in the person's home folder. Foundation's own abbreviation
    /// takes the sandbox container as home, so it leaves real paths written out in full.
    static func tildePath(_ path: String) -> String {
        let home = realHome.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// True for a path inside this app's sandbox container, which is never a folder in iCloud Drive.
    static func isInsideOwnContainer(_ url: URL) -> Bool {
        isSandboxed && path(url.path, isWithin: NSHomeDirectory())
    }

    static func provider(at url: URL) -> CloudProvider? {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let ubiquitous = (try? resolved.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
        return CloudProvider.identify(resolved, home: realHome, isUbiquitous: ubiquitous)
    }

    static func displayName(for url: URL) -> String {
        if url.path == iCloudDrive.path { return "iCloud Drive" }
        return FileManager.default.displayName(atPath: url.path)
    }

    /// True when `path` is `ancestor` or lies inside it.
    static func path(_ path: String, isWithin ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")
    }

    /// Visible subfolders, sorted the way Finder sorts them. Packages (apps, libraries) count as files.
    static func subfolders(of url: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { item in
                let values = try? item.resourceValues(forKeys: Set(keys))
                return values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Adds up the files under `url`. With `recursive` off, only the files directly inside it.
    static func measure(_ url: URL, recursive: Bool = true, isCancelled: () -> Bool = { false }) -> FolderStats {
        FileScan.withoutFetching { measureListed(url, recursive: recursive, isCancelled: isCancelled) }
    }

    private static func measureListed(_ url: URL, recursive: Bool, isCancelled: () -> Bool) -> FolderStats {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys, options: options, errorHandler: { _, _ in true }
        ) else { return FolderStats() }

        var stats = FolderStats()
        var visited = 0
        for case let item as URL in enumerator {
            visited += 1
            if visited % 256 == 0, isCancelled() { break }
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            stats.fileCount += 1
            stats.totalBytes += size
            // A cloud-only file keeps its size but has no blocks on disk.
            if size == 0 || (values.totalFileAllocatedSize ?? 0) > 0 {
                stats.localCount += 1
                stats.localBytes += size
            }
        }
        return stats
    }

    /// Space that is free right now. The "important usage" figure also counts what macOS could clear,
    /// which includes the very downloads Cloudy is keeping.
    static func freeSpace(at url: URL) -> Int64? {
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}

/// Runs measurements one at a time, off the main thread, so a big drive never pegs the disk.
actor Measurer {
    func measure(_ url: URL, recursive: Bool) -> FolderStats {
        CloudFiles.measure(url, recursive: recursive, isCancelled: { Task.isCancelled })
    }

    func subfolders(of url: URL) -> [URL] {
        CloudFiles.subfolders(of: url)
    }
}
