import Combine
import Foundation

/// A folder shown in the list. Children are listed the first time the folder above is opened.
@MainActor
final class FolderNode: ObservableObject, Identifiable {
    let url: URL
    let name: String
    let provider: CloudProvider
    let depth: Int
    /// Set for the folders Cloudy was granted (iCloud Drive, Desktop…), nil for folders inside them.
    let locationID: UUID?

    /// nil until listed; empty when the folder has no subfolders.
    @Published var children: [FolderNode]?
    @Published var isExpanded = false
    @Published var stats: FolderStats?
    @Published var isMeasuring = false

    /// For a granted folder: the files directly inside it. Its `stats` add the subfolders on top.
    var looseStats: FolderStats?
    var needsMeasure = true
    var measureAgainAfter = Date.distantPast

    nonisolated var id: String { url.path }
    var isRoot: Bool { locationID != nil }
    var path: String { url.path }

    init(url: URL, name: String, provider: CloudProvider, depth: Int, locationID: UUID? = nil) {
        self.url = url
        self.name = name
        self.provider = provider
        self.depth = depth
        self.locationID = locationID
    }
}
