import Darwin
import Foundation

/// Reads names, sizes and flags straight from the disk, hidden files included.
///
/// Nothing here waits for a cloud provider. Looking inside a folder that isn't listed on this Mac yet
/// normally blocks until the provider answers, which can be never, so reads run with fetching turned
/// off and such folders are reported as cloud-only instead of being opened.
enum FileScan {
    struct Entry: Equatable {
        var path: String
        var size: Int64
        var isFolder: Bool
        /// A file whose contents aren't on this Mac, or a folder that isn't listed on it.
        var isCloudOnly: Bool
    }

    /// The flag macOS puts on cloud-only files and folders.
    static let cloudOnlyFlag = UInt32(SF_DATALESS)

    static func withoutFetching<T>(_ body: () throws -> T) rethrows -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, max(previous, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)) }
        return try body()
    }

    /// iCloud Drive's own Trash is not worth keeping on this Mac.
    static func isTrash(_ path: String) -> Bool {
        path.hasSuffix("/.Trash") || path.contains("/.Trash/")
    }

    /// The file or folder at `path`, or nil when there is none (links count as none).
    static func entry(at path: String, flag: UInt32 = cloudOnlyFlag) -> Entry? {
        var info = stat()
        guard withoutFetching({ lstat(path, &info) }) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return Entry(path: path, size: kind == S_IFREG ? info.st_size : 0, isFolder: kind == S_IFDIR,
                     isCloudOnly: info.st_flags & flag != 0)
    }

    /// Goes through everything inside `root` and calls `found` for each cloud-only file or folder.
    /// `skipping` is asked about every folder inside it. Returns how many files were looked at.
    @discardableResult
    static func walk(
        _ root: String, flag: UInt32 = cloudOnlyFlag,
        skipping: (String) -> Bool = { _ in false }, found: (Entry) -> Void
    ) -> Int {
        withoutFetching {
            guard let start = strdup(root) else { return 0 }
            defer { free(start) }
            var arguments: [UnsafeMutablePointer<CChar>?] = [start, nil]
            guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 0 }
            defer { fts_close(tree) }

            var files = 0
            while let item = fts_read(tree) {
                let kind = Int32(item.pointee.fts_info)
                guard kind == FTS_F || kind == FTS_D, let info = item.pointee.fts_statp?.pointee else { continue }
                let isCloudOnly = info.st_flags & flag != 0
                if kind == FTS_F { files += 1 }
                // Paths are only spelled out when needed: most files are fine, and there can be millions.
                guard kind == FTS_D || isCloudOnly else { continue }
                let path = String(cString: item.pointee.fts_path)
                if kind == FTS_D, item.pointee.fts_level > 0, isTrash(path) || skipping(path) {
                    fts_set(tree, item, FTS_SKIP)
                    continue
                }
                guard isCloudOnly else { continue }
                if kind == FTS_D { fts_set(tree, item, FTS_SKIP) }
                found(Entry(path: path, size: kind == FTS_F ? info.st_size : 0, isFolder: kind == FTS_D, isCloudOnly: true))
            }
            return files
        }
    }
}
