// Offline checks for Keep Downloaded. Run the swiftc command in README.md from the repository root.
// Works in a temporary folder, with the "no dump" file flag standing in for macOS's cloud-only flag.
import CoreServices
import Foundation

final class FakeCloud: @unchecked Sendable {
    var asked: [String] = []
    var free: Int64? = 100_000_000_000
    var refuses = false
    var problem: String?

    var access: CloudAccess {
        CloudAccess(
            flag: UInt32(UF_NODUMP), supports: { _, _ in true },
            download: { url in
                self.asked.append(url.path)
                if self.refuses { throw CocoaError(.fileNoSuchFile) }
            },
            downloadError: { _ in self.problem }, freeSpace: { _ in self.free }
        )
    }
}

@main
struct KeepDownloadedTests {
    static let root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        .appendingPathComponent("cloudy-tests-\(UUID().uuidString)").path

    static func file(_ path: String, cloudOnly: Bool = false) -> String {
        let full = root + "/" + path
        try! FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: full) { try! Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: full)) }
        set(full, cloudOnly: cloudOnly)
        return full
    }

    static func set(_ path: String, cloudOnly: Bool) { precondition(chflags(path, cloudOnly ? UInt32(UF_NODUMP) : 0) == 0) }

    static func main() async {
        defer { try? FileManager.default.removeItem(atPath: root) }
        queue()
        pins()
        changes()
        await enforcer()
        print("Keep Downloaded checks passed")
    }

    static func queue() {
        precondition([1, 2, 3, 4, 5, 50].map(DownloadQueue.wait) == [300, 600, 1200, 2400, 3600, 3600])
        var queue = DownloadQueue()
        let now = Date()
        for name in ["a", "b", "c"] { queue.add(.init(path: name, size: 10, isFolder: false, isCloudOnly: true), folder: "/f") }
        precondition(queue.due(at: now, limit: 2).count == 2 && queue.due(at: now, limit: -5).isEmpty)
        queue.markAsked("a", at: now, error: nil)
        queue.hold("b", at: now)
        precondition(queue.due(at: now, limit: 9) == ["c"] && queue.heldCount == 1)
        precondition(queue.inFlight(at: now) == (1, 10) && queue.inFlight(at: now.addingTimeInterval(301)) == (0, 0))
        precondition(Set(queue.due(at: now.addingTimeInterval(301), limit: 9)) == ["a", "c"])
        // Adding something again must not reset how long it has been waiting.
        queue.add(.init(path: "a", size: 10, isFolder: false, isCloudOnly: true), folder: "/f")
        precondition(queue.items["a"]?.attempts == 1 && queue.failures(at: now).isEmpty)
        for _ in 1..<DownloadQueue.stuckAfter { queue.markAsked("a", at: now, error: nil) }
        precondition(queue.failures(at: now).map(\.path) == ["a"])
        // A long line isn't a problem while files in the folder keep arriving, but an error always is.
        queue.add(.init(path: "d", size: 10, isFolder: false, isCloudOnly: true), folder: "/f")
        queue.add(.init(path: "other", size: 10, isFolder: false, isCloudOnly: true), folder: "/g")
        for _ in 0..<DownloadQueue.stuckAfter { queue.markAsked("other", at: now, error: nil) }
        precondition(queue.arrived("d", at: now) != nil && queue.arrived("d", at: now) == nil)
        precondition(queue.failures(at: now.addingTimeInterval(3500)).map(\.path) == ["other"])
        precondition(Set(queue.failures(at: now.addingTimeInterval(3700)).map(\.path)) == ["a", "other"])
        queue.markAsked("a", at: now, error: "Refused")
        precondition(Set(queue.failures(at: now).map(\.reason)).contains("Refused"))
        queue.remove("other")
        queue.retryNow()
        precondition(queue.due(at: now, limit: 9).count == 3)
    }

    static func pins() {
        let drive = "/Users/example/Library/Mobile Documents/com~apple~CloudDocs"
        let contents = [".Trash", ".DS_Store", ".agents", "Documents", "Photos", "Work"]
        func targets(_ rules: [String: SyncMode]) -> Set<String> {
            let keep = rules.filter { $0.value == .keep }.map(\.key)
            let found = FolderPin.targets(keep: keep, rules: rules, drive: drive) { _ in contents }
            return Set(found.map { String($0.dropFirst(drive.count + 1)) })
        }
        precondition(targets([drive: .keep]) == [".agents", "Documents", "Photos", "Work"])
        precondition(targets([drive + "/Work/A": .keep]) == ["Work/A"])
        // A pin covers everything inside, so nothing that contains an exception is pinned.
        precondition(targets([drive: .keep, drive + "/Photos": .cloudOnly, drive + "/Work/B": .automatic]) == [".agents", "Documents"])
        let file = file("pin/me")
        precondition(!FolderPin.isSet(file) && FolderPin.set(file) && FolderPin.isSet(file) && FolderPin.clear(file) && !FolderPin.isSet(file))
    }

    static func changes() {
        let folder = kFSEventStreamEventFlagItemIsDir, file = kFSEventStreamEventFlagItemIsFile
        func contents(_ flags: Int) -> Bool { FileChange(path: "/a", flags: flags).includesContents }
        precondition(!contents(file | kFSEventStreamEventFlagItemCreated) && !contents(file | kFSEventStreamEventFlagItemXattrMod))
        precondition(!contents(folder | kFSEventStreamEventFlagItemInodeMetaMod))
        precondition(contents(folder | kFSEventStreamEventFlagItemCreated) && contents(folder | kFSEventStreamEventFlagItemRenamed))
        precondition(contents(kFSEventStreamEventFlagMustScanSubDirs))

        let rules: [String: SyncMode] = ["/a": .keep, "/a/b": .cloudOnly, "/a/c": .automatic, "/z": .keep]
        let active = rules.filter { $0.value != .automatic }
        func scans(_ folders: Set<String>) -> [String: String] { Enforcer.scans(for: PassScope(folders: folders), rules: rules, active: active) }
        precondition(Enforcer.scans(for: .everything, rules: rules, active: active) == ["/a": "/a", "/a/b": "/a/b", "/z": "/z"])
        precondition(scans(["/a/x", "/a/x/y"]) == ["/a/x": "/a"] && scans(["/a/c/d"]).isEmpty && scans(["/other"]).isEmpty)
        precondition(scans(["/"]) == ["/a": "/a", "/a/b": "/a/b", "/z": "/z"])
    }

    static func enforcer() async {
        let cloud = FakeCloud()
        let enforcer = Enforcer(access: cloud.access)
        var rules: [String: SyncMode] = [root: .keep, root + "/auto": .automatic]
        func pass(_ scope: PassScope) async -> EnforceReport {
            cloud.asked = []
            return await enforcer.enforce(rules: rules, accessible: [root], delay: 0, immediate: [], scope: scope)
        }

        _ = file("here.txt")
        let plain = file("gone.txt", cloudOnly: true)
        let hidden = file(".agent/deep/.state", cloudOnly: true)
        _ = file(".Trash/old", cloudOnly: true)
        _ = file("auto/left-alone", cloudOnly: true)
        let packaged = file("App.xcodeproj/project.pbxproj", cloudOnly: true)
        try! FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: plain)

        var report = await pass(.everything)
        precondition(Set(cloud.asked) == [plain, hidden, packaged], "\(cloud.asked)")
        precondition(report.downloading == 3 && report.entries.first?.count == 3 && report.failureCount == 0)

        // Nothing new: nothing is asked for twice, and only the changed file is looked at.
        set(hidden, cloudOnly: false)
        report = await pass(PassScope(paths: [hidden]))
        precondition(cloud.asked.isEmpty && report.scannedFiles == 1 && report.downloading == 2)

        // macOS removes a download: that one file is fetched again.
        set(hidden, cloudOnly: true)
        report = await pass(PassScope(paths: [hidden]))
        precondition(cloud.asked == [hidden] && report.scannedFiles == 1)

        // A pass with nothing to look at looks at nothing.
        report = await pass(PassScope())
        precondition(cloud.asked.isEmpty && report.scannedFiles == 0 && report.nextCheck! > Date().addingTimeInterval(200))

        // Everything arrived, and a full check agrees.
        for path in [plain, hidden, packaged] { set(path, cloudOnly: false) }
        report = await pass(.everything)
        precondition(cloud.asked.isEmpty && report.downloading == 0 && report.nextCheck == nil)

        // A folder that isn't listed on this Mac is asked for, never opened, then gone through once it is.
        let inside = file("later/.git/config", cloudOnly: true)
        set(root + "/later", cloudOnly: true)
        report = await pass(PassScope(folders: [root + "/later"]))
        precondition(cloud.asked == [root + "/later"], "\(cloud.asked)")
        set(root + "/later", cloudOnly: false)
        report = await pass(PassScope(paths: [root + "/later"]))
        precondition(cloud.asked == [inside], "\(cloud.asked)")
        set(inside, cloudOnly: false)
        _ = await pass(PassScope(paths: [inside]))

        // Too little free space holds downloads back, and a retry picks them up once there is room.
        set(plain, cloudOnly: true)
        cloud.free = 5_000_000_050
        report = await pass(PassScope(paths: [plain]))
        precondition(cloud.asked.isEmpty && report.skippedForSpace == 1 && report.downloading == 0)
        cloud.free = nil
        report = await pass(PassScope(retries: true))
        precondition(cloud.asked.isEmpty && report.skippedForSpace == 1)
        cloud.free = 6_000_000_000
        report = await pass(PassScope(retries: true))
        precondition(cloud.asked == [plain] && report.skippedForSpace == 0 && report.downloading == 1)

        // A provider that refuses is reported and not asked again right away.
        cloud.refuses = true
        report = await pass(PassScope(retries: true))
        precondition(cloud.asked == [plain] && report.failureCount == 1 && report.failures.first?.path == plain && report.entries.isEmpty)
        report = await pass(.everything)
        precondition(cloud.asked.isEmpty && report.failureCount == 1)
        cloud.refuses = false

        // A changed setting drops what it was waiting for; so does deleting the file.
        rules[root] = .automatic
        report = await pass(PassScope(folders: [root]))
        precondition(cloud.asked.isEmpty && report.failureCount == 0 && report.nextCheck == nil)
        rules[root] = .keep
        report = await pass(PassScope(folders: [root]))
        precondition(cloud.asked == [plain])
        try! FileManager.default.removeItem(atPath: plain)
        report = await pass(PassScope(paths: [plain]))
        precondition(report.downloading == 0 && report.nextCheck == nil)
    }
}
