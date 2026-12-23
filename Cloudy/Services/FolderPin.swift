import Darwin
import Foundation

/// Finder's own Keep Downloaded for iCloud Drive: an attribute on a folder that covers everything in
/// it, so macOS leaves those files alone when it frees up space. Finder sets it from its menu and Apple
/// has no call for it, so nothing depends on it working: Cloudy still fetches whatever goes missing.
/// Other providers keep their own pins and ignore this one.
enum FolderPin {
    private static let attribute = "com.apple.fileprovider.pinned#PX"

    static func isSet(_ path: String) -> Bool {
        getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW) > 0
    }

    static func set(_ path: String) -> Bool {
        setxattr(path, attribute, "1", 1, 0, XATTR_NOFOLLOW) == 0
    }

    @discardableResult
    static func clear(_ path: String) -> Bool {
        removexattr(path, attribute, XATTR_NOFOLLOW) == 0
    }

    /// What to pin so every folder in `keep` stays. iCloud Drive itself has no pin in Finder, so the
    /// items in it are pinned instead. A folder with a different setting somewhere inside is left out,
    /// because a pin can't make exceptions.
    static func targets(
        keep: [String], rules: [String: SyncMode], drive: String, contents: (String) -> [String]
    ) -> Set<String> {
        var result = Set<String>()
        for folder in keep {
            let items = folder != drive ? [folder] : contents(folder)
                .filter { $0 != ".Trash" && $0 != ".DS_Store" }
                .map { drive + "/" + $0 }
                .filter { rules[$0] == nil }
            for item in items where !rules.contains(where: { $0.value != .keep && CloudFiles.path($0.key, isWithin: item) }) {
                result.insert(item)
            }
        }
        return result
    }
}
