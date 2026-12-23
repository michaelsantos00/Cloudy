import Foundation

/// What one pass over the folders with rules did, and what is still outstanding after it.
struct EnforceReport: Sendable {
    var entries: [ActivityEntry] = []
    var freedBytes: Int64 = 0
    /// Local files in Cloud Only folders that can't go yet because iCloud doesn't have them.
    var waitingForUpload = 0
    /// Local files in Cloud Only folders still inside the "remove after" delay.
    var waitingForDelay = 0
    /// When the first of those delays runs out.
    var nextDue: Date?
    /// Items in Keep Downloaded folders that are on their way.
    var downloading = 0
    /// Downloads held back because the disk is nearly full.
    var skippedForSpace = 0
    var failures: [Failure] = []
    var failureCount = 0
    var scannedFiles = 0
    /// Rule folders where something changed, so their sizes need measuring again.
    var changedFolders: [String] = []
    /// When something outstanding needs another look, even if no file changes before then.
    var nextCheck: Date?
}

/// What a pass looks at, besides anything outstanding from earlier passes.
struct PassScope: Equatable, Sendable {
    /// Every folder with a setting.
    var isEverything = false
    /// These folders and all that is in them.
    var folders: Set<String> = []
    /// Just these files.
    var paths: Set<String> = []
    /// Try items that failed before again now, instead of when their wait is over.
    var retries = false

    static let everything = PassScope(isEverything: true)

    mutating func formUnion(_ other: PassScope) {
        isEverything = isEverything || other.isEverything
        folders.formUnion(other.folders)
        paths.formUnion(other.paths)
        retries = retries || other.retries
    }
}

/// How the enforcer reaches the cloud provider. Tests swap in their own.
struct CloudAccess: Sendable {
    var flag = FileScan.cloudOnlyFlag
    var supports: @Sendable (URL, SyncMode) -> Bool = { CloudFiles.provider(at: $0)?.supports($1) == true }
    var download: @Sendable (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    var downloadError: @Sendable (URL) -> String? = {
        (try? $0.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?.ubiquitousItemDownloadingError?.localizedDescription
    }
    var freeSpace: @Sendable (URL) -> Int64? = { CloudFiles.freeSpace(at: $0) }
}

/// Makes files match the rules: removes downloads in Cloud Only folders and fetches missing files in
/// Keep Downloaded folders. A pass looks at what changed and at what is still outstanding, so whole
/// folders are only walked when the app starts, when a setting changes and now and then as a safety net.
actor Enforcer {
    /// A downloaded file in a Cloud Only folder that couldn't be removed yet.
    private struct LocalItem {
        var folder: String
        /// When it was first noticed with nothing left to upload; the removal delay counts from here.
        var seen: Date?
        var next = Date.distantPast
        var isUploading = false
        var attempts = 0
        var error: String?
    }

    /// The pass being run.
    private struct Pass {
        let now = Date()
        let rules: [String: SyncMode]
        /// The rules that can be applied: access was granted and the provider allows it.
        let active: [String: SyncMode]
        let delay: TimeInterval
        let immediate: Set<String>
        var scannedFiles = 0
        var removed: [String: (count: Int, bytes: Int64)] = [:]
        var requested: [String: (count: Int, bytes: Int64)] = [:]
        #if !APPSTORE
        var recovery = RemovalRecovery(enabled: UserDefaults.standard.bool(forKey: RemovalRecovery.preferenceKey))
        #endif
    }

    private let access: CloudAccess
    private var missing = DownloadQueue()
    private var local: [String: LocalItem] = [:]
    private var lastRules: [String: SyncMode] = [:]
    private var lastActive: [String: SyncMode] = [:]
    private var lastDelay: TimeInterval?

    /// Keeps this much disk space free when downloading.
    private let spaceReserve: Int64 = 5_000_000_000

    private static let walkKeys: [URLResourceKey] = [
        .isDirectoryKey, .isRegularFileKey, .isPackageKey, .fileSizeKey,
        .totalFileAllocatedSizeKey, .contentModificationDateKey,
    ]
    private static let cloudKeys: Set<URLResourceKey> = [
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey,
    ]

    init(access: CloudAccess = CloudAccess()) { self.access = access }

    /// - Parameters:
    ///   - rules: folder path → mode. A folder without an entry follows the nearest folder above it.
    ///   - accessible: folders Cloudy has been granted; rules outside them are skipped.
    ///   - delay: how long a download may stay in a Cloud Only folder before it is removed.
    ///   - immediate: folders where the delay is ignored (the person just asked for them to be cleared).
    ///   - scope: what to look at.
    func enforce(
        rules: [String: SyncMode],
        accessible: [String],
        delay: TimeInterval,
        immediate: Set<String>,
        scope: PassScope
    ) -> EnforceReport {
        var pass = Pass(rules: rules, active: usable(rules, accessible: accessible), delay: delay, immediate: immediate)

        if rules != lastRules || pass.active != lastActive {
            // Forget what a rule that is gone, or now says something else, was waiting for.
            missing.keepOnly { path, _ in Self.rule(for: path, in: rules).map { pass.active[$0.folder] == .keep } ?? false }
            local = local.filter { path, _ in Self.rule(for: path, in: rules).map { pass.active[$0.folder] == .cloudOnly } ?? false }
            lastRules = rules
            lastActive = pass.active
        }
        if delay != lastDelay {
            for path in local.keys { local[path]?.next = .distantPast }
            lastDelay = delay
        }
        if scope.retries { missing.retryNow() }

        let scans = Self.scans(for: scope, rules: rules, active: pass.active)
        for (folder, rule) in scans.sorted(by: { $0.key < $1.key }) { scan(folder, rule: rule, in: &pass) }
        for path in scope.paths where !scans.keys.contains(where: { CloudFiles.path(path, isWithin: $0) }) {
            check(path, in: &pass)
        }
        for (path, item) in local where item.next <= pass.now { checkLocal(URL(fileURLWithPath: path), rule: item.folder, in: &pass) }
        requestDownloads(in: &pass)
        return report(on: pass)
    }

    // MARK: What to look at

    /// The setting that applies at `path`, and the folder it is set on.
    static func rule(for path: String, in rules: [String: SyncMode]) -> (folder: String, mode: SyncMode)? {
        var folder = path
        while folder.count > 1 {
            if let mode = rules[folder] { return (folder, mode) }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The folders to walk, each with the folder its rule is set on. Folders with a rule of their own
    /// are walked separately, so they are listed too when they sit inside one that is asked for.
    static func scans(for scope: PassScope, rules: [String: SyncMode], active: [String: SyncMode]) -> [String: String] {
        if scope.isEverything { return Dictionary(uniqueKeysWithValues: active.keys.map { ($0, $0) }) }
        var result: [String: String] = [:]
        var last: String?
        for folder in scope.folders.sorted() {
            // Sorted, so a folder nearly always follows the one it is inside. Walking one twice does no harm.
            if let last, CloudFiles.path(folder, isWithin: last) { continue }
            last = folder
            if let rule = rule(for: folder, in: rules), active[rule.folder] != nil { result[folder] = rule.folder }
            for inner in active.keys where CloudFiles.path(inner, isWithin: folder) { result[inner] = inner }
        }
        return result
    }

    private func usable(_ rules: [String: SyncMode], accessible: [String]) -> [String: SyncMode] {
        rules.filter { folder, mode in
            guard mode != .automatic else { return false }
            let resolved = URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard let grant = accessible.first(where: { CloudFiles.path(folder, isWithin: $0) }) else { return false }
            let granted = URL(fileURLWithPath: grant).resolvingSymlinksInPath().standardizedFileURL
            return CloudFiles.path(resolved.path, isWithin: granted.path) && access.supports(resolved, mode)
        }
    }

    private func scan(_ folder: String, rule: String, in pass: inout Pass) {
        switch pass.active[rule] {
        case .keep: scanKept(folder, rule: rule, in: &pass)
        case .cloudOnly: scanCloudOnly(folder, rule: rule, in: &pass)
        default: break
        }
    }

    private func check(_ path: String, in pass: inout Pass) {
        guard let rule = Self.rule(for: path, in: pass.rules)?.folder else { return }
        switch pass.active[rule] {
        case .keep:
            pass.scannedFiles += 1
            checkKept(path, rule: rule, in: &pass)
        case .cloudOnly:
            pass.scannedFiles += 1
            guard let item = Self.visibleItem(at: path, under: rule) else { break }
            checkLocal(item, rule: rule, in: &pass)
        default:
            break
        }
    }

    // MARK: Keep Downloaded

    private func scanKept(_ folder: String, rule: String, in pass: inout Pass) {
        // Not a folder any more, or one that isn't listed on this Mac.
        guard let entry = FileScan.entry(at: folder, flag: access.flag), entry.isFolder, !entry.isCloudOnly else {
            checkKept(folder, rule: rule, in: &pass)
            return
        }
        var found = Set<String>()
        pass.scannedFiles += FileScan.walk(folder, flag: access.flag, skipping: { pass.rules[$0] != nil }) { entry in
            missing.add(entry, folder: rule)
            if folder == rule { found.insert(entry.path) }
        }
        // A whole rule folder was walked, so anything of its that wasn't found has arrived or is gone.
        if folder == rule { missing.keepOnly { path, item in item.folder != rule || found.contains(path) } }
    }

    private func checkKept(_ path: String, rule: String, in pass: inout Pass) {
        guard !FileScan.isTrash(path), let entry = FileScan.entry(at: path, flag: access.flag) else {
            missing.remove(path)
            return
        }
        if entry.isCloudOnly {
            missing.add(entry, folder: rule)
        } else if missing.arrived(path, at: pass.now) != nil, entry.isFolder {
            // A folder that wasn't listed now is, so its files can be looked at.
            scanKept(path, rule: rule, in: &pass)
        }
    }

    private func requestDownloads(in pass: inout Pass) {
        let inFlight = missing.inFlight(at: pass.now)
        let due = missing.due(at: pass.now, limit: min(DownloadQueue.batch, DownloadQueue.inFlightLimit - inFlight.count))
        guard let first = due.first.flatMap({ missing.items[$0] }) else { return }
        let free = access.freeSpace(URL(fileURLWithPath: first.folder, isDirectory: true)) ?? 0
        var left = max(0, free - spaceReserve - inFlight.bytes)

        for path in due {
            checkKept(path, rule: missing.items[path]?.folder ?? "", in: &pass)
            guard let item = missing.items[path] else { continue }
            guard item.size < left else {
                missing.hold(path, at: pass.now)
                continue
            }
            let url = URL(fileURLWithPath: path, isDirectory: item.isFolder)
            var problem = item.attempts > 0 ? access.downloadError(url) : nil
            do { try access.download(url) } catch { problem = error.localizedDescription }
            missing.markAsked(path, at: pass.now, error: problem)
            left -= item.size
            if item.attempts == 0 {
                pass.requested[item.folder, default: (0, 0)].count += 1
                pass.requested[item.folder, default: (0, 0)].bytes += item.size
            }
        }
    }

    // MARK: Cloud Only

    private func scanCloudOnly(_ folder: String, rule: String, in pass: inout Pass) {
        guard let start = Self.visibleItem(at: folder, under: rule) else { return }
        let kind = try? start.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        guard kind?.isDirectory == true, kind?.isPackage != true else {
            checkLocal(start, rule: rule, in: &pass)
            return
        }
        guard let enumerator = FileManager.default.enumerator(
            at: start,
            includingPropertiesForKeys: Self.walkKeys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else { return }
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: Set(Self.walkKeys)) else { continue }
            if values.isDirectory == true, values.isPackage != true {
                // A subfolder with its own rule is handled on its own turn (or left alone if Automatic).
                if pass.rules[item.path] != nil { enumerator.skipDescendants() }
                continue
            }
            pass.scannedFiles += 1
            removeDownload(item, values: values, rule: rule, in: &pass)
        }
        // Files that were waiting and have since been deleted or moved.
        for (path, item) in local where item.folder == rule && FileScan.entry(at: path) == nil { local[path] = nil }
    }

    private func checkLocal(_ item: URL, rule: String, in pass: inout Pass) {
        guard let values = try? URL(fileURLWithPath: item.path).resourceValues(forKeys: Set(Self.walkKeys)) else {
            local[item.path] = nil
            return
        }
        removeDownload(item, values: values, rule: rule, in: &pass)
    }

    /// Removes the item's download, or notes what it is waiting for.
    private func removeDownload(_ item: URL, values: URLResourceValues, rule: String, in pass: inout Pass) {
        let path = item.path
        let isPackage = values.isPackage == true
        let size = Int64(values.fileSize ?? 0)
        // A plain file with nothing on disk is already cloud-only (or empty).
        guard isPackage || (values.isRegularFile == true && (values.totalFileAllocatedSize ?? 0) > 0),
              let cloud = cloudValues(of: item), cloud.isUbiquitousItem == true,
              let status = cloud.ubiquitousItemDownloadingStatus, status != .notDownloaded
        else {
            local[path] = nil
            return
        }
        let isImmediate = pass.immediate.contains { CloudFiles.path(path, isWithin: $0) }
        var state = local[path] ?? LocalItem(folder: rule)
        var isRemoved = false
        // Once removed there is nothing to wait for; if it is opened and downloaded again, its clock starts over.
        defer { local[path] = isRemoved ? nil : state }

        func waitForUpload() {
            state.isUploading = true
            state.error = nil
            state.next = pass.now.addingTimeInterval(isImmediate ? 20 : 300)
        }
        guard cloud.ubiquitousItemIsUploaded == true, cloud.ubiquitousItemIsUploading != true else {
            waitForUpload()
            return
        }
        state.isUploading = false
        let seen = state.seen ?? pass.now
        state.seen = seen
        if pass.delay > 0, !isImmediate {
            // Editing a file restarts its clock.
            let due = max(seen, values.contentModificationDate ?? .distantPast).addingTimeInterval(pass.delay)
            if due > pass.now {
                state.next = due
                state.error = nil
                return
            }
        }
        // Failed before: wait longer each time, unless it was just asked for.
        if state.error != nil, state.next > pass.now, !isImmediate { return }

        let bytes = isPackage ? CloudFiles.measure(item).localBytes : size
        do {
            try FileManager.default.evictUbiquitousItem(at: item)
        } catch {
            let failure = RemovalFailure(error)
            if failure == .unsynced {
                waitForUpload()
                return
            }
            #if !APPSTORE
            let recovered = pass.recovery.retry(item, failure: failure, isPackage: isPackage)
            #else
            let recovered = false
            #endif
            if !recovered {
                state.attempts += 1
                state.error = failure.reason ?? error.localizedDescription
                state.next = pass.now.addingTimeInterval(DownloadQueue.wait(after: state.attempts))
                return
            }
        }
        pass.removed[rule, default: (0, 0)].count += 1
        pass.removed[rule, default: (0, 0)].bytes += bytes
        isRemoved = true
    }

    /// The file a change at `path` is about: the package it is in, if any, or nil inside a hidden
    /// folder. Cloud Only leaves hidden files alone.
    private static func visibleItem(at path: String, under rule: String) -> URL? {
        var url = URL(fileURLWithPath: rule, isDirectory: true)
        for name in path.dropFirst(rule.count).split(separator: "/") {
            if name.hasPrefix(".") { return nil }
            url.appendPathComponent(String(name))
            if !url.pathExtension.isEmpty, (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { break }
        }
        return url
    }

    private func cloudValues(of url: URL) -> URLResourceValues? {
        // A fresh URL: the enumerator's URL has cached values that don't include these keys.
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: Self.cloudKeys)
    }

    // MARK: Reporting

    private func report(on pass: Pass) -> EnforceReport {
        var report = EnforceReport()
        report.scannedFiles = pass.scannedFiles
        for (kind, folders) in [(ActivityEntry.Kind.removed, pass.removed), (.downloading, pass.requested)] {
            for (folder, total) in folders.sorted(by: { $0.key < $1.key }) {
                report.entries.append(ActivityEntry(date: pass.now, kind: kind, folderPath: folder, count: total.count, bytes: total.bytes))
                report.changedFolders.append(folder)
                if kind == .removed { report.freedBytes += total.bytes }
            }
        }

        var failures = missing.failures(at: pass.now)
        report.skippedForSpace = missing.heldCount
        report.downloading = missing.items.count - failures.count - report.skippedForSpace
        for (path, item) in local {
            if let error = item.error {
                failures.append(Failure(path: path, reason: error))
            } else if item.isUploading {
                report.waitingForUpload += 1
            } else {
                report.waitingForDelay += 1
                report.nextDue = min(report.nextDue ?? item.next, item.next)
            }
        }
        report.failureCount = failures.count
        report.failures = Array(failures.sorted { $0.path < $1.path }.prefix(50))
        report.nextCheck = [missing.nextCheck, local.values.lazy.map(\.next).min()].compactMap { $0 }.min()
        return report
    }
}
