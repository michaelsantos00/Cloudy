# Cloudy

Cloudy is a macOS menu bar utility for managing which cloud files stay on this Mac. Grant access to a folder from a cloud drive in Finder.

iCloud Drive folders support three modes:

- **Keep Downloaded**: every file is kept on this Mac, hidden files included. If macOS removes one to save space, Cloudy downloads it again.
- **Cloud Only**: files live in iCloud. Any local copy is removed once it is safely uploaded. The file still shows in
  Finder and downloads when you open it; Cloudy removes it again after a delay you choose.
- **Automatic**: macOS decides, as it does without Cloudy.

Synology Drive on-demand folders in the standard macOS CloudStorage location support **Keep Downloaded** and **Automatic**. Cloudy requests missing downloads through macOS. The Synology client handles the transfer. To release local space or change Synology’s permanent pin, choose **Manage in Finder…** and use Synology’s context menu. For OneDrive, Google Drive, Dropbox, and other recognized File Provider folders, Cloudy shows folder sizes and offers **Manage in Finder…**. No account setup is needed in Cloudy.

Existing rules that a provider cannot apply appear as inactive in Settings. You can clear them there. Automation links use the same provider limits as the menu.

A folder without its own setting follows the folder above it, so a Cloud Only folder can hold a Keep Downloaded
subfolder and the other way round. Cloudy never deletes or moves files. It only changes which ones are downloaded.

A managed folder can be hidden from the menu bar panel (Settings ▸ Folders ▸ Show in menu bar, or right-click it in
the panel). It is still managed in the background, and its own mode is set from the same row in Settings.

With only one folder in the menu bar, Settings ▸ Folders ▸ Hide the top folder when there is only one lists what is
inside it directly, without the folder's own row (off by default).

Cloudy shows a Dock icon as well as its menu bar icon; clicking it opens Settings. Settings ▸ General ▸ Hide Dock
icon turns it off, after a quit and reopen that the app offers to do itself.

## How it works

- Removing a download is `FileManager.evictUbiquitousItem(at:)`; fetching one is `startDownloadingUbiquitousItem(at:)`.
  Both are public API and both work from inside the App Sandbox on a folder the person has granted.
- macOS refuses to remove a file that hasn't finished uploading, and Cloudy checks first, so nothing local-only is lost.
- An FSEvents watcher reports each file that changes, including downloads macOS removes, and a pass looks at just those
  files. Whole folders are only walked at launch, when their setting changes, on Apply Now and once a day. Only folders
  with a Keep Downloaded or Cloud Only setting are looked at.
- Files that are still missing are remembered and asked for again after 5 minutes, then at growing intervals up to an
  hour. Ones the cloud service refuses are listed in Settings ▸ Activity. So are ones that still haven't arrived after
  four tries, unless other files in the folder arrived in the last hour.
- Keep Downloaded in iCloud Drive also sets Finder's own Keep Downloaded, so macOS leaves the files alone to begin
  with. Finder stores that as an attribute on the folder (`com.apple.fileprovider.pinned#PX`). Apple doesn't document
  it, so Cloudy doesn't rely on it. Pins set in Finder are never removed.
- Downloads stop when less than 5 GB is free. That is space free right now, not counting what macOS could clear.
- Looking through folders never waits for a cloud provider. A folder that isn't listed on this Mac yet is asked for and
  gone through once it arrives.
- `log show --last 1h --info --predicate 'subsystem == "fm.beard.Cloudy"'` lists each pass: why it ran, how many files
  it looked at, how long it took and what it did.
- Folder access is granted once in an Open panel and kept as a security-scoped bookmark.

`Prototype/` holds the probe that proved this: `Prototype/build.sh` builds it as a plain tool and as a sandboxed app,
and both run the same create → upload → remove download → download again test. Results from macOS 27.2:

| | Not sandboxed | Sandboxed |
|---|---|---|
| Remove a download (file) | works | works |
| Remove downloads (whole folder in one call) | works | works |
| Remove before upload finished | refused by macOS | refused by macOS |
| Download a file | works | works |
| Download a whole folder in one call | does nothing | does nothing |

So Cloudy asks for downloads file by file.

### Blocked download removals

On the direct download build, Settings ▸ General ▸ **Retry blocked removals with Apple’s iCloud tool**
enables an optional workaround for File Provider error −2008. The default is off. If the normal call fails with
that error, Cloudy checks the file’s current iCloud status with `fileproviderctl evaluate`. It tries `brctl evict`
only for fully uploaded, unpinned regular files in iCloud Drive. Cloudy skips the retry if any required flag
is missing, repeated or unreadable. After two consecutive failures to read the status or verify a removal,
Cloudy stops using the tools for the rest of that pass. These macOS commands and their output may change
between releases. The App Store build excludes them.

To run the offline checks from the project root on a Mac with the Command Line Tools installed, use

```sh
mkdir -p build
swiftc -parse-as-library Cloudy/Model/SyncMode.swift Cloudy/Services/{CloudFiles,FileScan,RemovalRecovery}.swift \
    Tests/RemovalRecoveryTests.swift -o build/RemovalRecoveryTests
build/RemovalRecoveryTests
```

To check the App Store variant, add `-D APPSTORE` after `swiftc` and run the resulting executable again.
Both variants use simulated errors and leave iCloud Drive files alone.

## Project layout

- `Cloudy/CloudyApp.swift`: app entry (a `MenuBarExtra` window), app delegate, settings and welcome windows.
- `Cloudy/Model/AppModel.swift`: granted folders, the setting on each folder, scheduling of passes, status text.
- `Cloudy/Model/FolderNode.swift`, `SyncMode.swift`: the folder tree shown in the panel and the small value types.
- `Cloudy/Services/Enforcer.swift`: one pass: looks at what changed and removes or requests downloads.
- `Cloudy/Services/DownloadQueue.swift`: the files that are missing and when to ask for each one again.
- `Cloudy/Services/FileScan.swift`: finds cloud-only files, hidden ones included, without waiting for a provider.
- `Cloudy/Services/FolderPin.swift`: Finder's own Keep Downloaded on iCloud Drive folders.
- `Cloudy/Services/CloudFiles.swift`: listing and measuring folders without downloading anything.
- `Cloudy/Services/FolderWatcher.swift`: FSEvents wrapper.
- `Cloudy/Views/`: the menu bar panel, welcome screen and settings.
- `Cloudy/Debug/Snapshot.swift`: debug builds only; renders each screen to a PNG.
- `Cloudy/Services/AppUpdater.swift`: Sparkle updates in the direct download build; an empty stub in the App Store build.
- `Config/Info.plist`: the direct download build's Sparkle keys, the `cloudy://` scheme and the folder document type.
- `Config/AppStore-Info.plist`: the same without Sparkle, for the App Store build.
- `Config/Cloudy-AppStore.entitlements`: App Sandbox, user-selected read/write, app-scoped bookmarks. Nothing else.
- `Tools/release.sh`, `Tools/update-appcast.py`, `release-notes/`: the direct download release (see below).
- `Cloudy/Services/DockIcon.swift`: the Hide Dock icon setting, applied at launch.
- `AppStore/metadata.md`: the App Store listing text; `AppStore/screenshots/`: the three Mac screenshots.
- `Tools/archive-appstore.sh`: archives the Release build and uploads it to App Store Connect. Run it only when
  Stephen asks for an upload.
- `Tools/appstore.mjs`: fills in the listing from `AppStore/metadata.md`, uploads screenshots, attaches the build
  and submits for review (`node Tools/appstore.mjs status` shows where things stand).
- `Tools/make-screenshots.swift`: composes the App Store screenshots from captures of the app.
- `Tools/make-icon.swift`: renders the app icon PNGs into the asset catalog. It holds several designs; the app uses
  `split-a` (`swift Tools/make-icon.swift Cloudy/Assets.xcassets/AppIcon.appiconset split-a`).

The provider policy check runs locally with synthetic paths:

```sh
swiftc -parse-as-library Cloudy/Model/SyncMode.swift Cloudy/Services/{CloudFiles,FileScan}.swift Prototype/provider-policy-check.swift -o /tmp/cloudy-provider-check && /tmp/cloudy-provider-check
```

The Keep Downloaded checks use a temporary folder and a stand-in for the cloud:

```sh
mkdir -p build
swiftc -parse-as-library Cloudy/Model/SyncMode.swift \
    Cloudy/Services/{CloudFiles,DownloadQueue,Enforcer,FileScan,FolderPin,FolderWatcher,RemovalRecovery}.swift \
    Tests/KeepDownloadedTests.swift -o build/KeepDownloadedTests
build/KeepDownloadedTests
```

## Building

There are two targets that share every source file:

- **Cloudy** is the direct download. It is not sandboxed, is signed with Developer ID and notarized, and updates
  itself with [Sparkle](https://sparkle-project.org) (the only dependency, fetched by Swift Package Manager).
- **Cloudy App Store** is the Mac App Store build: sandboxed, no Sparkle, compiled with the `APPSTORE` condition.

Open `Cloudy.xcodeproj` in Xcode and run either scheme, or:

```
xcodebuild -project Cloudy.xcodeproj -scheme Cloudy -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath build/Direct build CODE_SIGN_IDENTITY="-"
```

Both behave the same: folders are granted in an Open panel and remembered with a bookmark (security-scoped in the
sandboxed build). Requires macOS 15 or later.

## Releasing the direct download

```
Tools/release.sh --notarize --upload
```

Builds Release, signs it and Sparkle's helpers with Developer ID, notarizes the app and the DMG, and writes
`dist/Cloudy <version>.dmg`. With `--upload` it also signs the DMG with the EdDSA key in the login keychain (account
`cloudy`, public half in `Config/Info.plist`), copies it into the beardfm.app site checkout as
`downloads/Cloudy-<version>.dmg` and `downloads/Cloudy.dmg`, and adds the release to `site/static/cloudy/appcast.xml`
with `release-notes/<version>.html` as its notes. The release is not live until the site's `scripts/publish.sh`
command it prints has been run. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in the project first; Sparkle
compares the build number.

The App Store build goes up separately with `Tools/archive-appstore.sh` and `Tools/appstore.mjs`.

## Links

Cloudy answers these, for Shortcuts, launchers and scripts. Paths must be inside a folder Cloudy manages.

- `cloudy://keep?path=…`, `cloudy://cloud?path=…`, `cloudy://auto?path=…` set a folder's mode.
- `cloudy://hide?path=…`, `cloudy://show?path=…` take a managed folder out of the menu bar panel or put it back.
- `cloudy://apply` checks every folder now and removes downloads that are waiting.
- `cloudy://pause`, `cloudy://resume`, `cloudy://settings`.

Debug builds also answer `cloudy://demo` (sample folders, captured at four times the size for the App Store
screenshots; nothing on disk is read or changed), `cloudy://relaunch`, `cloudy://snapshot` (PNG of each screen, and of the real Settings window, into the first
managed folder; use a test folder, not your own) and `cloudy://reset`
(forget every folder and setting, then quit).

## Known limits

- A sandboxed app that is handed `~/Documents` by path (dropped on the icon, `open -a`) is given its own private
  Documents folder, not the real one. Cloudy refuses that and asks for the folder to be picked with Add Folder, which
  returns the real one.
- Finder's own "Keep Downloaded" pin has no public API. Cloudy keeps folders downloaded by downloading again whatever
  goes missing, which has the same effect but does not show Finder's pin badge.
- Folders that apps keep in iCloud Drive (Pages, Shortcuts and so on) live outside `com~apple~CloudDocs`. They can be
  added one by one with Add Folder.

## License

MIT. See [LICENSE](LICENSE).
