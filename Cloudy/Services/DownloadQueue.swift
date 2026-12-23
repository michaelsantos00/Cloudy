import Foundation

/// The files in Keep Downloaded folders that aren't on this Mac, and when to ask for each one next.
/// Remembering them is what lets Cloudy follow up without looking through every folder again.
struct DownloadQueue {
    struct Item {
        /// The folder the Keep Downloaded setting is on.
        var folder: String
        var size: Int64
        var isFolder: Bool
        var attempts = 0
        var asked: Date?
        var next = Date.distantPast
        /// Held back because the disk is nearly full.
        var isHeld = false
        var error: String?
    }

    /// Asked for at most this many at a time, with at most this many on their way.
    static let batch = 1_000
    static let inFlightLimit = 5_000
    /// After this many tries an item can be listed as a problem. Cloudy still keeps trying.
    static let stuckAfter = 4
    /// While a folder's files keep arriving, the rest are only waiting in line, however often they were asked for.
    static let quietAfter: TimeInterval = 3600

    private(set) var items: [String: Item] = [:]
    /// When something last arrived, by the folder the setting is on.
    private var lastArrival: [String: Date] = [:]

    /// 5 minutes after the first try, then twice as long each time, up to an hour.
    static func wait(after attempts: Int) -> TimeInterval {
        min(300 * pow(2, Double(max(0, min(attempts, 20) - 1))), 3600)
    }

    mutating func add(_ entry: FileScan.Entry, folder: String) {
        guard items[entry.path] == nil else { return }
        items[entry.path] = Item(folder: folder, size: entry.size, isFolder: entry.isFolder)
    }

    @discardableResult
    mutating func remove(_ path: String) -> Item? { items.removeValue(forKey: path) }

    /// The item is on this Mac now.
    @discardableResult
    mutating func arrived(_ path: String, at now: Date) -> Item? {
        guard let item = remove(path) else { return nil }
        lastArrival[item.folder] = now
        return item
    }

    mutating func keepOnly(_ isIncluded: (String, Item) -> Bool) { items = items.filter { isIncluded($0.key, $0.value) } }

    /// Someone asked for another try: don't wait out the delays.
    mutating func retryNow() {
        for path in items.keys { items[path]?.next = .distantPast }
    }

    func due(at now: Date, limit: Int) -> [String] {
        Array(items.lazy.filter { $0.value.next <= now }.map(\.key).prefix(max(0, limit)))
    }

    /// What was asked for recently and hasn't arrived.
    func inFlight(at now: Date) -> (count: Int, bytes: Int64) {
        items.values.reduce(into: (0, 0)) { total, item in
            guard let asked = item.asked, now.timeIntervalSince(asked) < Self.wait(after: 1) else { return }
            total.0 += 1
            total.1 += item.size
        }
    }

    mutating func markAsked(_ path: String, at now: Date, error: String?) {
        guard var item = items[path] else { return }
        item.attempts += 1
        item.asked = now
        item.isHeld = false
        item.error = error
        item.next = now.addingTimeInterval(Self.wait(after: item.attempts))
        items[path] = item
    }

    mutating func hold(_ path: String, at now: Date) {
        items[path]?.isHeld = true
        items[path]?.next = now.addingTimeInterval(600)
    }

    var nextCheck: Date? { items.values.lazy.map(\.next).min() }
    var heldCount: Int { items.values.lazy.filter(\.isHeld).count }

    func isStuck(_ item: Item, at now: Date) -> Bool {
        if item.isHeld { return false }
        if item.error != nil { return true }
        let isArriving = lastArrival[item.folder].map { now.timeIntervalSince($0) < Self.quietAfter } ?? false
        return item.attempts >= Self.stuckAfter && !isArriving
    }

    func failures(at now: Date) -> [Failure] {
        items.filter { isStuck($0.value, at: now) }.map { path, item in
            Failure(path: path, reason: item.error
                ?? "Asked \(item.attempts) times, but the cloud service hasn’t delivered it. Cloudy will keep trying.")
        }
    }
}
