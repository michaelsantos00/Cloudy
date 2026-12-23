import SwiftUI

struct SettingsView: View {
    private enum Pane: String, CaseIterable, Identifiable {
        case general = "General", folders = "Folders", activity = "Activity"
        var id: String { rawValue }
    }

    @State private var pane = Pane.general

    // A segmented control over the pane, not a TabView: a TabView draws its panes inside a box, which
    // left a band of window background showing between the title bar and the box.
    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 14)
            .padding(.bottom, 2)

            Group {
                switch pane {
                case .general: GeneralSettings()
                case .folders: FolderSettings()
                case .activity: ActivitySettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 520, height: 500)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(DockIcon.hiddenKey) private var dockIconHidden = false
    #if !APPSTORE
    @AppStorage(RemovalRecovery.preferenceKey) private var retryBlockedRemovals = false
    #endif
    @State private var showRelaunchAlert = false
    @Bindable private var updater = AppUpdater.shared

    var body: some View {
        Form {
            Section {
                Toggle("Open Cloudy at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.launchAtLogin = $0 }
                ))
                Toggle("Hide Dock icon", isOn: $dockIconHidden)
                    .onChange(of: dockIconHidden) { _, _ in
                        showRelaunchAlert = DockIcon.needsRelaunch
                    }
                    .alert("Quit and reopen Cloudy?", isPresented: $showRelaunchAlert) {
                        Button("Quit & Reopen") { DockIcon.relaunch() }
                        Button("Later", role: .cancel) {}
                    } message: {
                        Text(dockIconHidden
                             ? "The Dock icon will be hidden the next time Cloudy opens. Cloudy stays in the menu bar."
                             : "The Dock icon will return the next time Cloudy opens.")
                    }
                // Chosen "Later": keep the way to finish the change in view.
                if DockIcon.needsRelaunch {
                    HStack {
                        Text(dockIconHidden
                             ? "The Dock icon will be hidden the next time Cloudy opens."
                             : "The Dock icon will return the next time Cloudy opens.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Quit & Reopen") { DockIcon.relaunch() }
                    }
                }
            }

            Section {
                Toggle("Pause Cloudy", isOn: $model.isPaused)
            } footer: {
                Text("While paused, nothing is removed or downloaded. Your choices are kept.")
            }

            Section {
                Picker("Remove downloads", selection: $model.delayMinutes) {
                    ForEach(AppModel.delayChoices, id: \.minutes) { choice in
                        Text(choice.title).tag(choice.minutes)
                    }
                }
                #if !APPSTORE
                if !CloudFiles.isSandboxed {
                    Toggle("Retry blocked removals with Apple’s iCloud tool", isOn: $retryBlockedRemovals)
                        .help("When iCloud returns error −2008, try brctl evict on uploaded files with Keep Downloaded off. Applies on the next check.")
                }
                #endif
            } header: {
                Text("Cloud Only folders")
            } footer: {
                Text("When you open a file in a Cloud Only folder, macOS downloads it. This is how long Cloudy leaves it on this Mac after you last changed it. Files that haven’t finished uploading are never removed.")
            }

            if AppUpdater.isAvailable {
                Section("Updates") {
                    Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                    HStack {
                        Spacer()
                        Button("Check for Updates…") { updater.checkForUpdates() }
                            .disabled(!updater.canCheckForUpdates)
                    }
                }
            }

            Section {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                LabeledContent("Space freed so far", value: Format.bytes(model.totalFreed))
            }
        }
        .formStyle(.grouped)
    }
}

struct FolderSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var removing: Location?

    var body: some View {
        Form {
            Section {
                ForEach(model.locations) { location in
                    let url = URL(fileURLWithPath: location.path, isDirectory: true)
                    let name = CloudFiles.displayName(for: url)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: location.isHidden ? "icloud" : "icloud.fill")
                                .foregroundStyle(.tint)
                                .frame(width: 22)
                            VStack(alignment: .leading) {
                                Text(name)
                                Text(CloudFiles.tildePath(location.path))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            // The only place a hidden folder's own setting can be changed.
                            ModeMenu(url: url, name: name)
                            Button("Remove") { removing = location }
                        }
                        Toggle("Show in menu bar", isOn: Binding(
                            get: { !location.isHidden },
                            set: { model.setHidden(!$0, for: location.id) }
                        ))
                        .toggleStyle(.checkbox)
                        .padding(.leading, 30)
                    }
                }
                ForEach(model.brokenLocations) { location in
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading) {
                            Text((location.path as NSString).lastPathComponent)
                            Text("Cloudy lost access to this folder. Add it again to keep managing it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { model.removeLocation(location.id) }
                    }
                }
                Button("Add Folder…") { model.chooseLocation() }
            } header: {
                Text("Cloud folders")
            } footer: {
                Text("iCloud Drive supports both modes. Synology Drive supports Keep Downloaded. Use Finder for other providers’ availability controls.")
            }

            Section {
                Toggle("Hide the top folder when there is only one", isOn: $model.hidesSingleRoot)
            } header: {
                Text("Menu bar")
            } footer: {
                Text("With a single folder in the menu bar, Cloudy lists what’s inside it and leaves out the folder’s own row. Its setting stays here, in the list above.")
            }

            Section("Your choices") {
                let entries = model.rules.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
                if entries.isEmpty {
                    Text("No folders set yet. Everything is Automatic.")
                        .foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.key) { path, mode in
                    HStack {
                        Image(systemName: mode.symbol)
                            .foregroundStyle(mode == .automatic ? Color.accentColor : mode.tint)
                            .frame(width: 20)
                        VStack(alignment: .leading) {
                            Text(model.displayPath(path))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(model.provider(for: path).map { $0.supports(mode) } == false
                                ? "\(mode.title) · Inactive for this provider" : mode.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Clear") { model.removeRule(atPath: path) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Stop managing this folder?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { location in
            Button("Stop Managing", role: .destructive) { model.removeLocation(location.id) }
        } message: { _ in
            Text("Cloudy forgets the choices you made inside it. No files are changed.")
        }
    }
}

struct ActivitySettings: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            if let failures = model.lastReport?.failures, !failures.isEmpty {
                Section("Couldn’t be changed in the last check") {
                    ForEach(failures) { failure in
                        VStack(alignment: .leading) {
                            Text(model.displayPath(failure.path))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(failure.reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                if model.activity.isEmpty {
                    Text("Nothing yet. Downloads Cloudy removes or fetches are listed here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.activity) { entry in
                    HStack {
                        Image(systemName: entry.kind == .removed ? "cloud.fill" : "arrow.down.circle.fill")
                            .foregroundStyle(entry.kind == .removed ? .blue : .green)
                            .frame(width: 20)
                        VStack(alignment: .leading) {
                            Text(title(for: entry))
                            Text(model.displayPath(entry.folderPath))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Text(entry.date.formatted(.relative(presentation: .named)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Recent activity")
            } footer: {
                if let checked = model.lastChecked {
                    Text("Last checked \(checked.formatted(date: .omitted, time: .shortened)).")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func title(for entry: ActivityEntry) -> String {
        switch entry.kind {
        case .removed:
            "Removed \(Format.count(entry.count, "download", "downloads")), freeing \(Format.bytes(entry.bytes))"
        case .downloading:
            "Downloading \(Format.count(entry.count, "item", "items")) (\(Format.bytes(entry.bytes)))"
        }
    }
}
