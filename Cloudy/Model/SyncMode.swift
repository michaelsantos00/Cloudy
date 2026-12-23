import SwiftUI

/// What Cloudy does with the files in a folder.
enum SyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Leave it to macOS ("Optimize Mac Storage" decides).
    case automatic
    /// Every file is kept on this Mac; anything macOS removes is downloaded again.
    case keep
    /// Files live in iCloud only; local copies are removed once they are safely uploaded.
    case cloudOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .keep: "Keep Downloaded"
        case .cloudOnly: "Cloud Only"
        }
    }

    var shortTitle: String {
        switch self {
        case .automatic: "Auto"
        case .keep: "Keep"
        case .cloudOnly: "Cloud"
        }
    }

    var symbol: String {
        switch self {
        case .automatic: "icloud"
        case .keep: "arrow.down.circle.fill"
        case .cloudOnly: "cloud.fill"
        }
    }

    var explanation: String {
        switch self {
        case .automatic: "Your provider manages downloads."
        case .keep: "Cloudy requests missing files again so they are available offline."
        case .cloudOnly: "Stored in iCloud; downloads are removed."
        }
    }

    var tint: Color {
        switch self {
        case .automatic: .secondary
        case .keep: .green
        case .cloudOnly: .blue
        }
    }
}

/// Sizes of everything inside a folder.
struct FolderStats: Equatable, Sendable {
    /// Bytes of files whose contents are on this Mac.
    var localBytes: Int64 = 0
    /// Bytes of all files, downloaded or not.
    var totalBytes: Int64 = 0
    var fileCount = 0
    var localCount = 0

    static func + (lhs: FolderStats, rhs: FolderStats) -> FolderStats {
        FolderStats(
            localBytes: lhs.localBytes + rhs.localBytes,
            totalBytes: lhs.totalBytes + rhs.totalBytes,
            fileCount: lhs.fileCount + rhs.fileCount,
            localCount: lhs.localCount + rhs.localCount
        )
    }
}

/// One line of the activity list: what Cloudy did in one folder during one pass.
struct ActivityEntry: Identifiable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case removed, downloading
    }

    var id = UUID()
    var date = Date()
    var kind: Kind
    /// Path of the folder the rule is set on.
    var folderPath: String
    var count: Int
    var bytes: Int64
}

/// A file Cloudy could not remove or download, with macOS's reason.
struct Failure: Identifiable, Sendable {
    var id: String { path }
    var path: String
    var reason: String
}

/// A folder the person gave Cloudy access to (iCloud Drive itself, or Desktop, Documents…).
struct Location: Identifiable, Codable, Equatable {
    var id = UUID()
    var bookmark: Data
    var path: String
    /// Still managed, but left out of the menu bar panel.
    var isHidden = false

    init(bookmark: Data, path: String) {
        self.bookmark = bookmark
        self.path = path
    }

    // Written out so folders saved before `isHidden` existed still load.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        bookmark = try values.decode(Data.self, forKey: .bookmark)
        path = try values.decode(String.self, forKey: .path)
        isHidden = try values.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
    }
}

enum Format {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func count(_ value: Int, _ singular: String, _ plural: String) -> String {
        "\(value.formatted()) \(value == 1 ? singular : plural)"
    }
}
