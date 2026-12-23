// Offline regression checks. Run the swiftc command in README.md from the repository root.
import FileProvider
import Foundation

@main
struct RemovalRecoveryTests {
    static func main() {
        let blocked = NSError(domain: NSFileProviderErrorDomain, code: -2008)
        let busy = NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))
        let unsynced = NSError(domain: NSFileProviderErrorDomain, code: -2007)
        func wrapped(_ error: NSError) -> NSError {
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: error])
        }

        precondition(RemovalFailure(blocked) == .blocked)
        precondition(RemovalFailure(wrapped(blocked)) == .blocked)
        precondition(RemovalFailure(wrapped(busy)) == .busy)
        precondition(RemovalFailure(wrapped(unsynced)) == .unsynced)
        precondition(RemovalFailure(NSError(domain: NSCocoaErrorDomain, code: 512)) == .other)
        precondition(RemovalFailure(NSError(domain: "Other", code: -2008)) == .other)
        let mixed = NSError(domain: NSCocoaErrorDomain, code: 512,
                            userInfo: [NSMultipleUnderlyingErrorsKey: [blocked, unsynced]])
        precondition(RemovalFailure(mixed) == .other)

        #if !APPSTORE
        let fields = ["isKeepDownloaded = 0;", "isUploaded = 1;", "isDownloaded = 1;",
                      "isUploading = 0;", "isDownloading = 0;", "isSyncPaused = 0;",
                      "hasUnresolvedConflicts = 0;"]
        let status = fields.joined(separator: "\n    ")
        precondition(RemovalRecovery.eligibility(from: status) == .ready)
        precondition(RemovalRecovery.eligibility(from: status + "\nisUploadedByOtherDevice = 0;") == .ready)
        for field in fields {
            let key = field.prefix { $0 != " " }
            let opposite = field.hasSuffix("1;") ? "0;" : "1;"
            let changed = status.replacingOccurrences(of: field, with: "\(key) = \(opposite)")
            let unknown = status.replacingOccurrences(of: field, with: "\(key) = unknown;")
            let missing = status.replacingOccurrences(of: field, with: "")
            precondition(RemovalRecovery.eligibility(from: changed) == .skip)
            precondition(RemovalRecovery.eligibility(from: unknown) == .unavailable)
            precondition(RemovalRecovery.eligibility(from: missing) == .unavailable)
            for duplicate in [field, "\(key)=\(opposite)", "\(key): \(opposite)"] {
                precondition(RemovalRecovery.eligibility(from: status + "\n" + duplicate) == .unavailable)
                precondition(RemovalRecovery.eligibility(from: duplicate + "\n" + status) == .unavailable)
            }
        }

        let item = URL(fileURLWithPath: "/fixture/example.txt")
        var recovery = RemovalRecovery(enabled: false)
        var checks = 0
        var commands = 0
        func retry(_ failure: RemovalFailure, package: Bool = false,
                   status: RemovalRecovery.Eligibility = .ready, verified: Bool = true) -> Bool {
            recovery.retry(item, failure: failure, isPackage: package, check: { _ in checks += 1; return status },
                           evict: { _ in commands += 1; return true }, verify: { _ in verified })
        }
        precondition(!retry(.blocked))
        recovery = RemovalRecovery(enabled: true)
        for failure in [RemovalFailure.unsynced, .busy, .other] { precondition(!retry(failure)) }
        precondition(!retry(.blocked, package: true))
        precondition(checks == 0)
        let ambiguous = RemovalRecovery.eligibility(from: status + "\nisKeepDownloaded=1;")
        for _ in 0..<100 { precondition(!retry(.blocked, status: ambiguous)) }
        precondition(checks == 2 && commands == 0)
        recovery = RemovalRecovery(enabled: true)
        precondition(!retry(.blocked, status: .skip))
        precondition(commands == 0)
        precondition(retry(.blocked) && commands == 1)
        // A zero exit code alone must never count toward the bytes freed.
        for _ in 0..<100 { precondition(!retry(.blocked, verified: false)) }
        precondition(commands == 3)
        #endif
        print("Removal recovery checks passed")
    }
}
