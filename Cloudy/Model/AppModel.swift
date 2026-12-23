import AppKit
import Combine
import os
import ServiceManagement
import SwiftUI

/// The app's state: which folders Cloudy can reach, the rule on each folder, and the passes that
/// make the files match those rules.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // MARK: Published state

    @Published private(set) var locations: [Location] = []
    /// Locations whose saved access no longer works (folder moved, permission reset).
    @Published private(set) var brokenLocations: [Location] = []
    @Published private(set) var roots: [FolderNode] = [] {
        didSet { visibleRowCount = panelRowCount() }
    }
    /// Rows currently shown in the panel, which sizes itself to fit them.
    @Published private(set) var visibleRowCount = 0
    @Published private(set) var rules: [String: SyncMode] = [:]
    @Published private(set) var isWorking = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var lastReport: EnforceReport?
    @Published private(set) var activity: [ActivityEntry] = []
    @Published private(set) var totalFreed: Int64 = 0
    @Published var alertMessage: String?

    @Published var isPaused: Bool {
        didSet {
            defaults.set(isPaused, forKey: Keys.paused)
            // Changes weren't followed while paused.
            if !isPaused { scheduleEnforce(after: 0.5, scope: .everything, reason: "resumed") }
        }
    }

    /// Minutes a download may stay in a Cloud Only folder before it is removed. 0 removes right away.
    @Published var delayMinutes: Int {
        didSet {
            defaults.set(delayMinutes, forKey: Keys.delay)
            scheduleEnforce(after: 0.5, reason: "delay changed")
        }
    }

    /// With one folder in the menu bar, list what is inside it and leave out the folder's own row.
    @Published var hidesSingleRoot: Bool {
        didSet {
            defaults.set(hidesSingleRoot, forKey: Keys.hidesSingleRoot)
            visibleRowCount = panelRowCount()
        }
    }

    static let delayChoices: [(minutes: Int, title: String)] = [
        (0, "Right away"), (5, "After 5 minutes"), (60, "After 1 hour"), (1440, "After 1 day"),
    ]

    // MARK: Private state

    private enum Keys {
        static let locations = "locations"
        static let rules = "rules"
        static let paused = "paused"
        static let delay = "delayMinutes"
        static let freed = "totalFreed"
        static let activity = "activity"
        static let welcomed = "welcomed"
        static let hidesSingleRoot = "hideSingleFolderRow"
        static let pinned = "pinnedFolders"
    }

    private let defaults = UserDefaults.standard
    private let log = Logger(subsystem: "fm.beard.Cloudy", category: "sync")
    private let enforcer = Enforcer()
    private let measurer = Measurer()
    private let lister = Measurer()
    private var accessed: [UUID: URL] = [:]
    private var watcher: FolderWatcher?
    private var safetyTimer: Timer?

    private var enforceTimer: Task<Void, Never>?
    private var enforceFireDate: Date?
    /// Folders being cleared on request, and until when. Kept for a while so files that were still
    /// uploading when the person chose Cloud Only go as soon as they finish, not after the usual delay.
    private var immediateUntil: [String: Date] = [:]
    /// What the next pass will look at, and why.
    private var pendingScope = PassScope()
    private var pendingReasons: Set<String> = []
    private var isEnforcing = false
    private var lastEnforceFinished = Date.distantPast
    private var lastFullCheck = Date.distantPast

    private var statsTimer: Task<Void, Never>?
    private var measureTasks: [String: Task<Void, Never>] = [:]
    private var panelVisible = false
    /// The folder picker while it is on screen.
    private var folderPanel: NSOpenPanel?
    /// Debug builds can fill the app with sample folders for screenshots; nothing is read or changed then.
    private var isDemo = false

    // MARK: Setup

    private init() {
        isPaused = defaults.bool(forKey: Keys.paused)
        delayMinutes = defaults.object(forKey: Keys.delay) as? Int ?? 60
        hidesSingleRoot = defaults.bool(forKey: Keys.hidesSingleRoot)
        totalFreed = (defaults.object(forKey: Keys.freed) as? NSNumber)?.int64Value ?? 0
        if let stored = defaults.dictionary(forKey: Keys.rules) as? [String: String] {
            rules = stored.compactMapValues(SyncMode.init(rawValue:))
        }
        if let data = defaults.data(forKey: Keys.activity),
           let stored = try? JSONDecoder().decode([ActivityEntry].self, from: data) {
            activity = stored
        }
        if let data = defaults.data(forKey: Keys.locations),
           let stored = try? JSONDecoder().decode([Location].self, from: data) {
            locations = stored
        }
        restoreLocations()

        // Changes are followed as they happen. Once a day everything is checked, in case one was missed.
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.checkEverythingIfDue() }
        }
        timer.tolerance = 300
        safetyTimer = timer
        syncPins()
        scheduleEnforce(after: 2, scope: .everything, reason: "launch")
    }

    var needsSetup: Bool { roots.isEmpty }

    /// True the first time it is asked, so the welcome window shows once.
    func shouldShowWelcome() -> Bool {
        guard needsSetup, !defaults.bool(forKey: Keys.welcomed) else { return false }
        defaults.set(true, forKey: Keys.welcomed)
        return true
    }

    // MARK: Locations

    private var bookmarkCreation: URL.BookmarkCreationOptions { CloudFiles.isSandboxed ? [.withSecurityScope] : [] }
    private var bookmarkResolution: URL.BookmarkResolutionOptions { CloudFiles.isSandboxed ? [.withSecurityScope] : [] }

    private func restoreLocations() {
        var working: [Location] = []
        var broken: [Location] = []
        for var location in locations {
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: location.bookmark, options: bookmarkResolution,
                relativeTo: nil, bookmarkDataIsStale: &stale
            ), !CloudFiles.isInsideOwnContainer(url),
               url.startAccessingSecurityScopedResource() || !CloudFiles.isSandboxed else {
                broken.append(location)
                continue
            }
            guard let provider = CloudFiles.provider(at: url) else {
                if CloudFiles.isSandboxed { url.stopAccessingSecurityScopedResource() }
                broken.append(location)
                continue
            }
            if stale, let fresh = try? url.bookmarkData(options: bookmarkCreation, includingResourceValuesForKeys: nil, relativeTo: nil) {
                location.bookmark = fresh
            }
            location.path = url.path
            accessed[location.id] = url
            working.append(location)
            roots.append(makeRoot(url, id: location.id, provider: provider))
        }
        locations = working
        brokenLocations = broken
        visibleRowCount = panelRowCount()
        log.notice("restored \(working.count) folders (\(working.filter(\.isHidden).count) hidden), \(broken.count) without access")
        restartWatcher()
    }

    /// Shows the folder picker. The first time it opens on iCloud Drive, ready to be granted.
    func chooseLocation() {
        // Already open: bring it forward instead of stacking a second one.
        if let folderPanel {
            NSApp.activate(ignoringOtherApps: true)
            folderPanel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Grant Access"
        if roots.isEmpty {
            panel.directoryURL = CloudFiles.iCloudDrive
            panel.message = "Choose a folder in iCloud Drive or another cloud location in Finder."
        } else {
            panel.message = "Choose a folder in a cloud drive."
        }
        folderPanel = panel
        // Shown as an ordinary window once the click that asked for it has finished. Run as a modal
        // session from inside the button's action (with the menu bar panel still up), the picker could
        // be used but its sidebar couldn't be dragged wider.
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            panel.begin { response in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.folderPanel = nil
                    guard response == .OK, let url = panel.url else { return }
                    self.addLocation(url)
                }
            }
        }
    }

    func addLocation(_ picked: URL) {
        let url = picked.standardizedFileURL
        let name = CloudFiles.displayName(for: url)
        // Handed "Documents" by path, a sandboxed app is given its own private Documents folder
        // rather than the real one. Picking it in the panel returns the real folder.
        guard !CloudFiles.isInsideOwnContainer(url) else {
            alertMessage = "Choose “\(name)” with Add Folder instead, so Cloudy is given the real folder."
            return
        }
        guard let provider = CloudFiles.provider(at: url) else {
            alertMessage = "“\(name)” isn’t a cloud folder. Choose a folder inside a cloud drive in Finder."
            return
        }
        if let existing = roots.first(where: { CloudFiles.path(url.path, isWithin: $0.path) }) {
            if existing.path != url.path {
                alertMessage = "“\(name)” is already included: it is inside \(existing.name)."
            }
            return
        }
        guard let bookmark = try? url.bookmarkData(options: bookmarkCreation, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            alertMessage = "Cloudy couldn’t save access to “\(name)”. Try choosing it again."
            return
        }
        // A folder already granted that sits inside the new one is now covered by it.
        for nested in locations where CloudFiles.path(nested.path, isWithin: url.path) {
            dropLocation(nested.id)
        }
        let location = Location(bookmark: bookmark, path: url.path)
        brokenLocations.removeAll { $0.path == url.path }
        locations.append(location)
        accessed[location.id] = url
        roots.append(makeRoot(url, id: location.id, provider: provider))
        log.notice("added a folder; \(self.roots.count) managed")
        saveLocations()
        restartWatcher()
        alertMessage = nil
        syncPins()
        scheduleEnforce(after: 1, scope: PassScope(folders: [url.path]), reason: "folder added")
    }

    /// Stops managing a granted folder and forgets the rules inside it.
    func removeLocation(_ id: UUID) {
        guard let location = (locations + brokenLocations).first(where: { $0.id == id }) else { return }
        rules = rules.filter { !CloudFiles.path($0.key, isWithin: location.path) }
        // Saving also takes Cloudy's pins off, which needs the access that is dropped next.
        saveRules()
        dropLocation(id)
        saveLocations()
        restartWatcher()
    }

    /// Leaves a granted folder out of the menu bar panel, or puts it back. Either way it stays managed.
    func setHidden(_ hidden: Bool, for id: UUID) {
        guard let index = locations.firstIndex(where: { $0.id == id }), locations[index].isHidden != hidden else { return }
        locations[index].isHidden = hidden
        saveLocations()
        visibleRowCount = panelRowCount()
        guard !hidden else { return }
        // Nothing kept its sizes up to date while it had no rows.
        func markStale(_ node: FolderNode) {
            node.needsMeasure = true
            node.children?.forEach(markStale)
        }
        roots.filter { $0.locationID == id }.forEach(markStale)
        if panelVisible { refreshStats() }
    }

    /// The granted folders listed in the menu bar panel: all of them except the hidden ones.
    var panelRoots: [FolderNode] {
        let hidden = Set(locations.filter(\.isHidden).map(\.id))
        guard !hidden.isEmpty else { return roots }
        return roots.filter { root in root.locationID.map { !hidden.contains($0) } ?? true }
    }

    private func dropLocation(_ id: UUID) {
        if CloudFiles.isSandboxed { accessed[id]?.stopAccessingSecurityScopedResource() }
        accessed[id] = nil
        locations.removeAll { $0.id == id }
        brokenLocations.removeAll { $0.id == id }
        roots.removeAll { $0.locationID == id }
    }

    private func saveLocations() {
        defaults.set(try? JSONEncoder().encode(locations + brokenLocations), forKey: Keys.locations)
    }

    private func restartWatcher() {
        watcher?.stop()
        watcher = FolderWatcher(paths: roots.map(\.path)) { [weak self] changes in
            MainActor.assumeIsolated { self?.filesChanged(changes) }
        }
    }

    // MARK: Folder tree

    private func makeRoot(_ url: URL, id: UUID, provider: CloudProvider) -> FolderNode {
        let node = FolderNode(url: url, name: CloudFiles.displayName(for: url), provider: provider, depth: 0, locationID: id)
        node.isExpanded = true
        loadChildren(of: node, lookAhead: true)
        return node
    }

    func toggle(_ node: FolderNode) {
        node.isExpanded.toggle()
        visibleRowCount = panelRowCount()
        guard node.isExpanded else { return }
        loadChildren(of: node, lookAhead: true)
    }

    /// Lists a folder's subfolders. With `lookAhead`, also lists one level further so each row knows
    /// whether it has anything to open.
    private func loadChildren(of node: FolderNode, lookAhead: Bool) {
        guard !isDemo else { return }
        Task {
            let urls = await lister.subfolders(of: node.url)
            let known = Dictionary(uniqueKeysWithValues: (node.children ?? []).map { ($0.id, $0) })
            let children = urls.map { url in
                known[url.path] ?? FolderNode(url: url, name: CloudFiles.displayName(for: url), provider: node.provider, depth: node.depth + 1)
            }
            if children.map(\.id) != node.children?.map(\.id) {
                node.children = children
                visibleRowCount = panelRowCount()
            }
            guard lookAhead else { return }
            for child in children where child.children == nil || child.isExpanded {
                loadChildren(of: child, lookAhead: child.isExpanded)
            }
            refreshStats()
        }
    }

    /// The one folder in the menu bar whose own row is left out, when that option is on: the panel
    /// then lists what is inside it. Nil while it has no subfolders to list, so it never shows nothing.
    var flattenedRoot: FolderNode? {
        guard hidesSingleRoot else { return nil }
        let shown = panelRoots
        guard shown.count == 1, let root = shown.first, root.children?.isEmpty == false else { return nil }
        return root
    }

    /// Every folder the panel is showing or summing: a folder counts when the folders above it are
    /// open. Hidden folders are left out, so they are not measured either. A folder whose row is left
    /// out by `flattenedRoot` still counts: its files are in the total and its subfolders are listed.
    private func visibleNodes() -> [FolderNode] {
        let flattened = flattenedRoot
        var result: [FolderNode] = []
        func visit(_ node: FolderNode) {
            result.append(node)
            guard node.isExpanded || node === flattened else { return }
            node.children?.forEach(visit)
        }
        panelRoots.forEach(visit)
        return result
    }

    /// Rows the panel draws, which is one fewer than `visibleNodes` while a folder's own row is left out.
    private func panelRowCount() -> Int {
        visibleNodes().count - (flattenedRoot == nil ? 0 : 1)
    }

    func panelDidAppear() {
        panelVisible = true
        let flattened = flattenedRoot
        for node in visibleNodes() where node.isExpanded || node === flattened {
            loadChildren(of: node, lookAhead: true)
        }
        refreshStats()
    }

    func panelDidDisappear() {
        panelVisible = false
    }

    // MARK: Sizes

    func refreshStats() {
        let now = Date()
        for node in visibleNodes() where node.needsMeasure && node.measureAgainAfter <= now { measure(node) }
    }

    private func measure(_ node: FolderNode) {
        // Already being measured: leave it flagged and it is measured again when that finishes.
        guard measureTasks[node.id] == nil, !isDemo else { return }
        node.needsMeasure = false
        node.isMeasuring = true
        let id = node.id
        let started = Date()
        measureTasks[id] = Task(priority: .utility) { [weak self] in
            // A granted folder only counts its own files here; its subfolders are added from their rows.
            let stats = await self?.measurer.measure(node.url, recursive: !node.isRoot) ?? FolderStats()
            guard let self else { return }
            measureTasks[id] = nil
            node.isMeasuring = false
            // A folder that takes a while to add up isn't added up again for every file that changes in it.
            node.measureAgainAfter = Date().addingTimeInterval(Date().timeIntervalSince(started) * 20)
            if node.isRoot { node.looseStats = stats } else { node.stats = stats }
            updateRootTotals()
            if node.needsMeasure, panelVisible { scheduleStatsRefresh(after: 4) }
        }
    }

    private func updateRootTotals() {
        var changed = false
        for root in roots {
            guard let loose = root.looseStats, let children = root.children,
                  children.allSatisfy({ $0.stats != nil }) else { continue }
            let total = children.reduce(loose) { $0 + ($1.stats ?? FolderStats()) }
            if root.stats != total {
                root.stats = total
                changed = true
            }
        }
        // The panel's header total is read from the folders, which don't publish through the model.
        if changed { objectWillChange.send() }
    }

    /// Sizes for everything listed in the panel, once every top-level folder there has been measured.
    var overallStats: FolderStats? {
        let shown = panelRoots
        guard !shown.isEmpty, shown.allSatisfy({ $0.stats != nil }) else { return nil }
        return shown.reduce(FolderStats()) { $0 + ($1.stats ?? FolderStats()) }
    }

    private func markStale(_ path: String, includingInside: Bool) {
        for node in visibleNodes() {
            if CloudFiles.path(path, isWithin: node.path) || (includingInside && CloudFiles.path(node.path, isWithin: path)) {
                node.needsMeasure = true
            }
        }
    }

    private func scheduleStatsRefresh(after delay: TimeInterval) {
        guard statsTimer == nil else { return }
        statsTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            statsTimer = nil
            if panelVisible { refreshStats() }
        }
    }

    // MARK: Rules

    func explicitMode(for url: URL) -> SyncMode? { rules[url.path] }

    /// The mode a folder gets from the folders above it.
    func inheritedMode(for url: URL) -> SyncMode { inheritedMode(forPath: url.path) }

    private func inheritedMode(forPath path: String) -> SyncMode {
        var parent = (path as NSString).deletingLastPathComponent
        while parent.count > 1 {
            if let mode = rules[parent] { return mode }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return .automatic
    }

    func provider(for path: String) -> CloudProvider? {
        roots.first { CloudFiles.path(path, isWithin: $0.path) }?.provider
    }

    func effectiveMode(for url: URL) -> SyncMode {
        let mode = rules[url.path] ?? inheritedMode(for: url)
        return provider(for: url.path)?.supports(mode) == true ? mode : .automatic
    }

    func setMode(_ mode: SyncMode, for url: URL) {
        let path = url.path
        guard let provider = provider(for: path) else { return }
        guard provider.supports(mode) else {
            alertMessage = "Use Finder to change this folder’s availability in \(provider.name)."
            return
        }
        guard mode != (rules[path] ?? inheritedMode(for: url)) else { return }
        rules[path] = mode
        pruneRules()
        saveRules()
        switch mode {
        case .cloudOnly: scheduleEnforce(after: 0.3, scope: PassScope(folders: [path]), reason: "setting changed", immediate: [path])
        case .keep: scheduleEnforce(after: 0.3, scope: PassScope(folders: [path]), reason: "setting changed")
        case .automatic: break
        }
    }

    func removeRule(atPath path: String) {
        rules[path] = nil
        pruneRules()
        saveRules()
        scheduleEnforce(after: 0.5, scope: PassScope(folders: [path]), reason: "setting changed")
    }

    /// Drops rules that say the same as the folder above them.
    private func pruneRules() {
        for path in rules.keys.sorted(by: { $0.count < $1.count }) where rules[path] == inheritedMode(forPath: path) {
            rules[path] = nil
        }
    }

    private func saveRules() {
        defaults.set(rules.mapValues(\.rawValue), forKey: Keys.rules)
        syncPins()
    }

    /// Sets Finder's Keep Downloaded on iCloud folders that should stay, so macOS doesn't remove their
    /// files to begin with, and takes it off again when the setting changes. A pin the person set in
    /// Finder is never removed.
    private func syncPins() {
        guard !isDemo else { return }
        let keep = activeRules.filter { $0.value == .keep && provider(for: $0.key) == .iCloud }.map(\.key)
        let wanted = FolderPin.targets(keep: keep, rules: rules, drive: CloudFiles.iCloudDrive.path) {
            (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []
        }
        let before = Set(defaults.stringArray(forKey: Keys.pinned) ?? [])
        var ours = before
        // A folder that can't be reached now keeps its entry, to be tidied up when it can.
        for path in before.subtracting(wanted) where provider(for: path) != nil {
            FolderPin.clear(path)
            ours.remove(path)
        }
        for path in wanted where !FolderPin.isSet(path) && FolderPin.set(path) { ours.insert(path) }
        guard ours != before else { return }
        defaults.set(ours.sorted(), forKey: Keys.pinned)
        log.notice("pinned \(ours.count) iCloud items")
    }

    /// "iCloud Drive/Photos/2021" for a path inside a granted folder.
    func displayPath(_ path: String) -> String {
        for root in roots where CloudFiles.path(path, isWithin: root.path) {
            return root.name + path.dropFirst(root.path.count)
        }
        return CloudFiles.tildePath(path)
    }

    private var activeRules: [String: SyncMode] {
        rules.filter { path, mode in mode != .automatic && provider(for: path)?.supports(mode) == true }
    }

    var activeRuleCount: Int { activeRules.count }

    // MARK: Enforcing

    /// Checks everything now, trying again what failed and removing downloads even if their delay hasn't run out.
    func applyNow() {
        scheduleEnforce(
            after: 0, scope: PassScope(isEverything: true, retries: true), reason: "apply now",
            immediate: Set(activeRules.filter { $0.value == .cloudOnly }.keys)
        )
    }

    private func checkEverythingIfDue() {
        guard Date().timeIntervalSince(lastFullCheck) > 86_400 else { return }
        scheduleEnforce(after: 0, scope: .everything, reason: "daily")
    }

    /// Asks for a pass over `scope` `delay` seconds from now. What is outstanding from earlier passes is
    /// always looked at too. An earlier pass already on the way is kept, and takes this scope along.
    private func scheduleEnforce(
        after delay: TimeInterval, scope: PassScope = PassScope(), reason: String, immediate: Set<String> = []
    ) {
        pendingScope.formUnion(scope)
        pendingReasons.insert(reason)
        for path in immediate { immediateUntil[path] = Date().addingTimeInterval(600) }
        let fireDate = Date().addingTimeInterval(delay)
        if enforceTimer != nil, let scheduled = enforceFireDate, scheduled <= fireDate { return }
        enforceTimer?.cancel()
        enforceFireDate = fireDate
        enforceTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled, let self else { return }
            enforceTimer = nil
            enforceFireDate = nil
            // Its own task, so scheduling the next pass can't cancel this one half way.
            Task(priority: .utility) { await self.runEnforce() }
        }
    }

    private func runEnforce() async {
        // A pass that is running schedules the next one when it ends.
        guard !isEnforcing else { return }
        let scope = pendingScope
        let reason = pendingReasons.sorted().joined(separator: ", ")
        pendingScope = PassScope()
        pendingReasons = []
        guard !isPaused, !roots.isEmpty, !isDemo else { return }
        guard activeRuleCount > 0 else {
            lastChecked = Date()
            lastReport = EnforceReport()
            return
        }
        let started = Date()
        isEnforcing = true
        // Looking at a few files takes no time; only show it when whole folders are gone through.
        isWorking = scope.isEverything || scope.folders.contains { rules[$0] != nil }
        immediateUntil = immediateUntil.filter { $0.value > Date() }
        let immediate = Set(immediateUntil.keys)
        let report = await enforcer.enforce(
            rules: rules, accessible: roots.map(\.path),
            delay: TimeInterval(delayMinutes * 60), immediate: immediate, scope: scope
        )
        isEnforcing = false
        isWorking = false
        lastChecked = Date()
        lastEnforceFinished = Date()
        if scope.isEverything { lastFullCheck = Date() }
        lastReport = report
        let removed = report.entries.filter { $0.kind == .removed }.reduce(0) { $0 + $1.count }
        let fetched = report.entries.filter { $0.kind == .downloading }.reduce(0) { $0 + $1.count }
        let seconds = Date().timeIntervalSince(started).formatted(.number.precision(.fractionLength(1)))
        let summary = "\(scope.isEverything ? "full check" : "check") (\(reason)): \(report.scannedFiles) files in \(seconds)s, \(removed) downloads removed (\(report.freedBytes) bytes), \(fetched) downloads requested, \(report.downloading) on their way, \(report.waitingForUpload) uploading, \(report.waitingForDelay) waiting, \(report.skippedForSpace) held for space, \(report.failureCount) failed"
        // Checks that did nothing are only kept in the log for a short while.
        log.log(level: scope.isEverything || removed + fetched > 0 ? .default : .info, "\(summary, privacy: .public)")
        if scope.isEverything {
            for failure in report.failures.prefix(5) {
                log.notice("failed: \(failure.path, privacy: .private) \(failure.reason, privacy: .public)")
            }
        }

        if !report.entries.isEmpty {
            activity = Array((report.entries.reversed() + activity).prefix(200))
            defaults.set(try? JSONEncoder().encode(activity), forKey: Keys.activity)
        }
        if report.freedBytes > 0 {
            totalFreed += report.freedBytes
            defaults.set(NSNumber(value: totalFreed), forKey: Keys.freed)
        }
        for folder in report.changedFolders { markStale(folder, includingInside: true) }
        if !report.changedFolders.isEmpty { scheduleStatsRefresh(after: 3) }

        if report.waitingForUpload == 0 { immediateUntil = [:] }
        // Asked for while this pass was running.
        if enforceTimer == nil, let reason = pendingReasons.first { scheduleEnforce(after: 5, reason: reason) }
        if let next = report.nextCheck { scheduleEnforce(after: max(10, next.timeIntervalSinceNow + 2), reason: "follow-up") }
    }

    private func filesChanged(_ changes: [FileChange]) {
        let ruleFolders = Array(activeRules.keys)
        let upToDate = visibleNodes().filter { !$0.needsMeasure }
        var scope = PassScope()
        var driveChanged = false
        for change in changes {
            // Hidden files aren't part of the sizes shown.
            if change.includesContents || !change.path.contains("/.") {
                for node in upToDate where CloudFiles.path(change.path, isWithin: node.path) { node.needsMeasure = true }
            }
            if ruleFolders.contains(where: { CloudFiles.path(change.path, isWithin: $0) }) {
                if change.includesContents { scope.folders.insert(change.path) } else { scope.paths.insert(change.path) }
            } else if change.includesContents, ruleFolders.contains(where: { CloudFiles.path($0, isWithin: change.path) }) {
                scope.folders.insert(change.path)
            }
            if !driveChanged { driveChanged = (change.path as NSString).deletingLastPathComponent == CloudFiles.iCloudDrive.path }
        }
        if panelVisible { scheduleStatsRefresh(after: 4) }
        if driveChanged { syncPins() }
        // Changes can arrive constantly while a lot is being downloaded: look at them at most every 20 seconds.
        if scope != PassScope() {
            scheduleEnforce(after: max(3, 20 - Date().timeIntervalSince(lastEnforceFinished)), scope: scope, reason: "changes")
        }
    }

    // MARK: Automation

    /// Handles `cloudy://` links, for Shortcuts, launchers and scripts:
    /// `cloudy://keep?path=…`, `cloudy://cloud?path=…`, `cloudy://auto?path=…` set a folder,
    /// `cloudy://hide?path=…` and `cloudy://show?path=…` take a managed folder out of the panel or put it back,
    /// and `cloudy://apply`, `cloudy://pause`, `cloudy://resume`, `cloudy://settings` do what they say.
    func handle(link: URL) {
        let command = link.host ?? ""
        let modes: [String: SyncMode] = ["keep": .keep, "cloud": .cloudOnly, "auto": .automatic]
        let query = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        let target = query?.first(where: { $0.name == "path" })?.value.flatMap { raw in
            raw.isEmpty ? nil : URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        if command == "hide" || command == "show" {
            guard let url = target else { return }
            guard let location = locations.first(where: { $0.path == url.path }) else {
                alertMessage = "“\(url.lastPathComponent)” isn’t one of the folders Cloudy manages, so it can’t be hidden or shown."
                return
            }
            setHidden(command == "hide", for: location.id)
            return
        }
        if let mode = modes[command] {
            guard let url = target else { return }
            var isDirectory: ObjCBool = false
            guard roots.contains(where: { CloudFiles.path(url.path, isWithin: $0.path) }),
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
            else {
                alertMessage = "“\(url.lastPathComponent)” isn’t a folder inside one Cloudy manages. Add its location in Settings first."
                return
            }
            setMode(mode, for: url)
            return
        }
        #if DEBUG
        if command == "snapshot", let root = roots.first {
            Snapshot.write(into: root.url)
            return
        }
        // Sample folders for screenshots, captured into the first real folder Cloudy manages.
        if command == "demo", let folder = roots.first?.url {
            loadDemo()
            Snapshot.write(into: folder, scale: 4)
            return
        }
        if command == "choose" {
            chooseLocation()
            return
        }
        if command == "relaunch" {
            DockIcon.relaunch()
            return
        }
        // Forgets every folder and choice, for starting over as a new user would.
        if command == "reset" {
            defaults.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "")
            defaults.synchronize()
            NSApp.terminate(nil)
            return
        }
        #endif
        switch command {
        case "apply": applyNow()
        case "pause": isPaused = true
        case "resume": isPaused = false
        case "settings": WindowManager.shared.showSettings()
        default: break
        }
    }

    #if DEBUG
    /// Replaces what the app shows with sample folders and sizes. Nothing on disk is read or changed,
    /// and nothing here is saved: quit and reopen to get the real folders back.
    private func loadDemo() {
        isDemo = true
        watcher?.stop()
        let gb: Int64 = 1_000_000_000
        func stats(local: Double, total: Double, files: Int) -> FolderStats {
            let localBytes = Int64(local * Double(gb)), totalBytes = Int64(total * Double(gb))
            let localCount = total > 0 ? Int(Double(files) * local / total) : 0
            return FolderStats(localBytes: localBytes, totalBytes: totalBytes, fileCount: files, localCount: local == total ? files : localCount)
        }
        func folder(_ parent: FolderNode, _ name: String, _ folderStats: FolderStats, mode: SyncMode? = nil) -> FolderNode {
            let node = FolderNode(url: parent.url.appendingPathComponent(name, isDirectory: true), name: name, provider: parent.provider, depth: parent.depth + 1)
            node.stats = folderStats
            node.children = []
            node.needsMeasure = false
            if let mode { rules[node.path] = mode }
            return node
        }

        rules = [:]
        let drive = Location(bookmark: Data(), path: CloudFiles.iCloudDrive.path)
        var desktop = Location(bookmark: Data(), path: CloudFiles.realHome.appendingPathComponent("Desktop").path)
        desktop.isHidden = true
        rules[desktop.path] = .keep

        let root = FolderNode(url: CloudFiles.iCloudDrive, name: "iCloud Drive", provider: .iCloud, depth: 0, locationID: drive.id)
        root.isExpanded = true
        root.needsMeasure = false
        let projects = folder(root, "Projects", stats(local: 12.1, total: 31.8, files: 4210))
        projects.isExpanded = true
        projects.children = [
            folder(projects, "Client Work", stats(local: 9.6, total: 9.6, files: 1830), mode: .keep),
            folder(projects, "Old Renders", stats(local: 0, total: 18.3, files: 412), mode: .cloudOnly),
            folder(projects, "Templates", stats(local: 2.5, total: 3.9, files: 1968)),
        ]
        root.children = [
            folder(root, "Documents", stats(local: 4.2, total: 4.2, files: 6120), mode: .keep),
            folder(root, "Photo Archive", stats(local: 0, total: 86.4, files: 23870), mode: .cloudOnly),
            projects,
            folder(root, "Podcast Recordings", stats(local: 0, total: 142.6, files: 1204), mode: .cloudOnly),
            folder(root, "Screenshots", stats(local: 1.1, total: 2.4, files: 3050)),
        ]
        root.stats = (root.children ?? []).reduce(FolderStats()) { $0 + ($1.stats ?? FolderStats()) }
        let hiddenRoot = FolderNode(url: URL(fileURLWithPath: desktop.path, isDirectory: true), name: "Desktop", provider: .iCloud, depth: 0, locationID: desktop.id)
        hiddenRoot.children = []
        hiddenRoot.needsMeasure = false

        locations = [drive, desktop]
        brokenLocations = []
        roots = [root, hiddenRoot]
        visibleRowCount = panelRowCount()
        lastChecked = Date()
        lastReport = EnforceReport()
        alertMessage = nil
        totalFreed = 247 * gb + 300_000_000
        let hour: TimeInterval = 3600
        activity = [
            ActivityEntry(date: Date().addingTimeInterval(-0.2 * hour), kind: .removed, folderPath: projects.path + "/Old Renders", count: 38, bytes: 4_600_000_000),
            ActivityEntry(date: Date().addingTimeInterval(-2 * hour), kind: .downloading, folderPath: projects.path + "/Client Work", count: 12, bytes: 820_000_000),
            ActivityEntry(date: Date().addingTimeInterval(-5 * hour), kind: .removed, folderPath: root.path + "/Podcast Recordings", count: 214, bytes: 61_300_000_000),
            ActivityEntry(date: Date().addingTimeInterval(-26 * hour), kind: .removed, folderPath: root.path + "/Photo Archive", count: 9412, bytes: 86_400_000_000),
            ActivityEntry(date: Date().addingTimeInterval(-27 * hour), kind: .downloading, folderPath: root.path + "/Documents", count: 310, bytes: 1_900_000_000),
        ]
    }
    #endif

    // MARK: Status

    var hasProblem: Bool {
        !brokenLocations.isEmpty || (lastReport?.failureCount ?? 0) > 0 || (lastReport?.skippedForSpace ?? 0) > 0
    }

    var menuBarSymbol: String {
        if isPaused { return "icloud.slash" }
        if isWorking { return "arrow.triangle.2.circlepath.icloud" }
        if hasProblem { return "exclamationmark.icloud" }
        return "icloud"
    }

    var statusText: String {
        if needsSetup { return "Grant access to get started" }
        if isPaused { return "Paused" }
        if isWorking { return "Checking folders…" }
        if rules.contains(where: { path, mode in provider(for: path)?.supports(mode) == false }) {
            return "A saved choice is inactive. See Folders in Settings."
        }
        if activeRuleCount == 0 { return "Choose a folder’s availability in its menu" }
        guard let report = lastReport else { return "Waiting to check" }
        var parts: [String] = []
        if report.waitingForDelay > 0 {
            var text = Format.count(report.waitingForDelay, "download", "downloads") + " will be removed"
            if let due = report.nextDue, due > Date() {
                text += ", next " + due.formatted(.relative(presentation: .numeric))
            }
            parts.append(text)
        }
        if report.waitingForUpload > 0 {
            parts.append(Format.count(report.waitingForUpload, "file", "files") + " still uploading")
        }
        if report.downloading > 0 {
            parts.append("Downloading " + Format.count(report.downloading, "item", "items"))
        }
        if report.skippedForSpace > 0 {
            parts.append("Not enough free space for " + Format.count(report.skippedForSpace, "download", "downloads"))
        }
        if report.failureCount > 0 {
            parts.append(Format.count(report.failureCount, "item", "items") + " couldn’t be changed")
        }
        return parts.isEmpty ? "Everything matches your choices" : parts.joined(separator: " · ")
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                alertMessage = "Couldn’t change the login item: \(error.localizedDescription)"
            }
            objectWillChange.send()
        }
    }
}
