// Run from the repository root using the command in README.md.
import Foundation

@main
struct ProviderPolicyCheck {
    static func main() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        func check(_ path: String, ubiquitous: Bool = true, provider: CloudProvider?, modes: [SyncMode]) {
            let url = home.appendingPathComponent(path, isDirectory: true)
            let detected = CloudProvider.identify(url, home: home, isUbiquitous: ubiquitous)
            precondition(detected == provider, "Wrong provider for \(path)")
            let offered = SyncMode.allCases.filter { detected?.supports($0) == true }
            precondition(offered == modes, "Wrong actions for \(path)")
        }

        let all = SyncMode.allCases
        check("Library/Mobile Documents/com~apple~CloudDocs/Work", provider: .iCloud, modes: all)
        check("Documents/Work", provider: .iCloud, modes: all)
        check("Desktop", ubiquitous: false, provider: nil, modes: [])
        check("Library/CloudStorage/SynologyDrive-Personal/Work", provider: .synology, modes: [.automatic, .keep])
        check("Library/CloudStorage/OneDrive-Personal", provider: .finder("OneDrive"), modes: [.automatic])
        check("Library/CloudStorage/GoogleDrive-account", provider: .finder("Google Drive"), modes: [.automatic])
        check("Library/CloudStorage/Dropbox", provider: .finder("Dropbox"), modes: [.automatic])
        check("Library/CloudStorage/SynologyDriveCopy", provider: .finder("Cloud storage"), modes: [.automatic])
        check("Library/CloudStorage", provider: nil, modes: [])
        check("Library/CloudStorage/SynologyDrive-Local", ubiquitous: false, provider: nil, modes: [])
        check("Downloads/Library/Mobile Documents", ubiquitous: false, provider: nil, modes: [])
        check("External/Other", provider: .finder("Cloud storage"), modes: [.automatic])
        print("Provider policy checks passed.")
    }
}
