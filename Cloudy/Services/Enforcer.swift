import Foundation

/// What one pass over the folders with rules did and found.
struct EnforceReport: Sendable {
    var entries: [ActivityEntry] = []
    var freedBytes: Int64 = 0
    /// Local files in Cloud Only folders that can't go yet because iCloud doesn't have them.
    var waitingForUpload = 0
    /// Local files in Cloud Only folders still inside the "remove after" delay.
    var waitingForDelay = 0
    /// When the first of those delays runs out.
    var nextDue: Date?
    /// Downloads held back because the disk is nearly full.
    var skippedForSpace = 0
    var failures: [Failure] = []
    var failureCount = 0
    var scannedFiles = 0
    /// Rule folders where something changed, so their sizes need measuring again.
    var changedFolders: [String] = []
}

/// Walks every folder that has a rule and makes the files match it:
/// removes downloads in Cloud Only folders and fetches missing files in Keep Downloaded folders.
actor Enforcer {
    /// When each local file in a Cloud Only folder was first noticed; the removal delay counts from here.
    private var firstSeenLocal: [String: Date] = [:]
    /// Downloads already asked for, so the activity list doesn't repeat them every pass.
    private var requestedDownloads: [String: Date] = [:]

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

    /// - Parameters:
    ///   - rules: folder path → mode. A folder without an entry follows the nearest folder above it.
    ///   - accessible: folders Cloudy has been granted; rules outside them are skipped.
    ///   - delay: how long a download may stay in a Cloud Only folder before it is removed.
    ///   - immediate: folders where the delay is ignored (the person just asked for them to be cleared).
    func enforce(
        rules: [String: SyncMode],
        accessible: [String],
        delay: TimeInterval,
        immediate: Set<String>
    ) -> EnforceReport {
        var report = EnforceReport()
        #if !APPSTORE
        var recovery = RemovalRecovery(enabled: UserDefaults.standard.bool(forKey: RemovalRecovery.preferenceKey))
        #endif
        let now = Date()
        var stillLocal = Set<String>()
        var spaceLeft: Int64?

        for (folder, mode) in rules.sorted(by: { $0.key < $1.key }) where mode != .automatic {
            let root = URL(fileURLWithPath: folder, isDirectory: true)
            let resolved = root.resolvingSymlinksInPath().standardizedFileURL
            guard let grant = accessible.first(where: { CloudFiles.path(folder, isWithin: $0) }),
                  CloudFiles.path(resolved.path, isWithin: URL(fileURLWithPath: grant).resolvingSymlinksInPath().standardizedFileURL.path),
                  CloudFiles.provider(at: resolved)?.supports(mode) == true else { continue }
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: Self.walkKeys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in true }
            ) else { continue }

            if mode == .keep, spaceLeft == nil {
                spaceLeft = max(0, (CloudFiles.freeSpace(at: root) ?? 0) - spaceReserve)
            }
            var count = 0
            var bytes: Int64 = 0

            for case let item as URL in enumerator {
                guard let values = try? item.resourceValues(forKeys: Set(Self.walkKeys)) else { continue }
                let isPackage = values.isPackage == true
                if values.isDirectory == true, !isPackage {
                    // A subfolder with its own rule is handled on its own turn (or left alone if Automatic).
                    if rules[item.path] != nil { enumerator.skipDescendants() }
                    continue
                }
                guard isPackage || values.isRegularFile == true else { continue }
                report.scannedFiles += 1

                let size = Int64(values.fileSize ?? 0)
                let hasBlocks = (values.totalFileAllocatedSize ?? 0) > 0

                switch mode {
                case .cloudOnly:
                    // A plain file with nothing on disk is already cloud-only (or empty).
                    guard isPackage || hasBlocks else { continue }
                    guard let cloud = cloudValues(of: item), cloud.isUbiquitousItem == true,
                          let status = cloud.ubiquitousItemDownloadingStatus, status != .notDownloaded
                    else { continue }
                    guard cloud.ubiquitousItemIsUploaded == true, cloud.ubiquitousItemIsUploading != true else {
                        report.waitingForUpload += 1
                        continue
                    }
                    stillLocal.insert(item.path)
                    if delay > 0, !immediate.contains(where: { CloudFiles.path(item.path, isWithin: $0) }) {
                        let seen = firstSeenLocal[item.path] ?? now
                        firstSeenLocal[item.path] = seen
                        // Editing a file restarts its clock.
                        let due = max(seen, values.contentModificationDate ?? .distantPast).addingTimeInterval(delay)
                        if due > now {
                            report.waitingForDelay += 1
                            report.nextDue = min(report.nextDue ?? due, due)
                            continue
                        }
                    }
                    let itemBytes = isPackage ? CloudFiles.measure(item).localBytes : size
                    do {
                        try FileManager.default.evictUbiquitousItem(at: item)
                    } catch {
                        let failure = RemovalFailure(error)
                        if failure == .unsynced {
                            report.waitingForUpload += 1
                            continue
                        }
                        #if !APPSTORE
                        let recovered = recovery.retry(item, failure: failure, isPackage: isPackage)
                        #else
                        let recovered = false
                        #endif
                        if !recovered {
                            note(error, at: item, in: &report, reason: failure.reason)
                            continue
                        }
                    }
                    count += 1
                    bytes += itemBytes
                    stillLocal.remove(item.path)

                case .keep:
                    guard isPackage || (!hasBlocks && size > 0) else { continue }
                    guard let cloud = cloudValues(of: item), cloud.isUbiquitousItem == true,
                          cloud.ubiquitousItemDownloadingStatus == .notDownloaded
                    else { continue }
                    if cloud.ubiquitousItemIsDownloading == true { continue }
                    if let asked = requestedDownloads[item.path], now.timeIntervalSince(asked) < 300 { continue }
                    if let left = spaceLeft {
                        guard size <= left else {
                            report.skippedForSpace += 1
                            continue
                        }
                        spaceLeft = left - size
                    }
                    do {
                        try FileManager.default.startDownloadingUbiquitousItem(at: item)
                        requestedDownloads[item.path] = now
                        count += 1
                        bytes += size
                    } catch {
                        note(error, at: item, in: &report)
                    }

                case .automatic:
                    break
                }
            }

            if count > 0 {
                report.entries.append(ActivityEntry(
                    date: now, kind: mode == .cloudOnly ? .removed : .downloading,
                    folderPath: folder, count: count, bytes: bytes
                ))
                report.changedFolders.append(folder)
                if mode == .cloudOnly { report.freedBytes += bytes }
            }
        }

        firstSeenLocal = firstSeenLocal.filter { stillLocal.contains($0.key) }
        requestedDownloads = requestedDownloads.filter { now.timeIntervalSince($0.value) < 3600 }
        return report
    }

    private func cloudValues(of url: URL) -> URLResourceValues? {
        // A fresh URL: the enumerator's URL has cached values that don't include these keys.
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: Self.cloudKeys)
    }

    private func note(_ error: Error, at url: URL, in report: inout EnforceReport, reason: String? = nil) {
        report.failureCount += 1
        if report.failures.count < 50 {
            report.failures.append(Failure(path: url.path, reason: reason ?? error.localizedDescription))
        }
    }
}
