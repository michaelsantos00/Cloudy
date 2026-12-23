import SwiftUI

/// The window that drops down from the menu bar icon.
struct PanelView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let message = model.alertMessage {
                Banner(text: message) { model.alertMessage = nil }
                Divider()
            }
            if model.needsSetup {
                WelcomeView(compact: true)
                    .padding(20)
            } else if model.panelRoots.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "eye.slash")
                        .font(.title)
                        .foregroundStyle(.secondary)
                    Text("Every folder is hidden")
                        .font(.headline)
                    Text("They are still managed in the background. Choose which ones show here in Settings.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Settings…") { WindowManager.shared.showSettings() }
                        .padding(.top, 2)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let root = model.flattenedRoot {
                            FlattenedRows(root: root)
                        } else {
                            ForEach(model.panelRoots) { root in
                                FolderRow(node: root)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                // Fits the rows it has, up to a height that still leaves the menu bar panel compact.
                .frame(height: min(420, max(132, CGFloat(model.visibleRowCount) * 43 + 8)))
            }
            Divider()
            footer
        }
        .frame(width: 400)
        .onAppear { model.panelDidAppear() }
        .onDisappear { model.panelDidDisappear() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "icloud.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Cloudy").font(.headline)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !model.needsSetup {
                Button {
                    model.isPaused.toggle()
                } label: {
                    Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.borderless)
                .help(model.isPaused ? "Resume" : "Pause: leave every folder as it is for now")
            }
            Menu {
                Button("Settings…") { WindowManager.shared.showSettings() }
                Button("Add Folder…") { model.chooseLocation() }
                if AppUpdater.isAvailable {
                    Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }
                }
                Divider()
                Button("Quit Cloudy") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape.fill")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var summary: String {
        guard !model.needsSetup else { return "Choose what stays on this Mac" }
        guard !model.panelRoots.isEmpty else { return "Managing folders in the background" }
        guard let stats = model.overallStats else { return "Measuring folders…" }
        return "\(Format.bytes(stats.localBytes)) of \(Format.bytes(stats.totalBytes)) on this Mac"
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.isWorking {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: model.hasProblem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.hasProblem ? .orange : (model.isPaused ? .secondary : .green))
                    .opacity(model.needsSetup ? 0 : 1)
            }
            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !model.needsSetup {
                Button("Apply Now") { model.applyNow() }
                    .controlSize(.small)
                    .disabled(model.isWorking || model.isPaused || model.activeRuleCount == 0)
                    .help("Check every folder now and remove downloads that are waiting")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

/// The folders inside the one managed folder, listed without that folder's own row
/// (Settings ▸ Folders ▸ "Hide the top folder when there is only one").
struct FlattenedRows: View {
    @ObservedObject var root: FolderNode

    var body: some View {
        ForEach(root.children ?? []) { child in
            FolderRow(node: child, indentOffset: 1)
        }
    }
}

/// One folder, with the folders inside it underneath when it is open.
struct FolderRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var node: FolderNode
    /// Levels of indentation to leave out, when the folders above this one have no rows of their own.
    var indentOffset = 0
    @State private var hovering = false

    var body: some View {
        let mode = model.effectiveMode(for: node.url)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Button {
                    model.toggle(node)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(node.children?.isEmpty == false ? 1 : 0)
                .disabled(node.children?.isEmpty != false)
                .accessibilityLabel(node.isExpanded ? "Close \(node.name)" : "Open \(node.name)")

                Image(systemName: node.isRoot ? "icloud.fill" : "folder.fill")
                    .foregroundStyle(mode == .automatic ? Color.accentColor : mode.tint)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name)
                        .fontWeight(node.isRoot ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                ModeMenu(url: node.url, name: node.name)
            }
            .padding(.leading, CGFloat(max(0, node.depth - indentOffset)) * 16 + 8)
            .padding(.trailing, 10)
            .padding(.vertical, 5)
            .background(hovering ? Color.primary.opacity(0.06) : .clear)
            .onHover { hovering = $0 }
            .contextMenu {
                if let id = node.locationID {
                    Button("Hide from Menu Bar") { model.setHidden(true, for: id) }
                }
            }

            if node.isExpanded, let children = node.children {
                ForEach(children) { child in
                    FolderRow(node: child, indentOffset: indentOffset)
                }
            }
        }
    }

    private var sizeText: String {
        guard let stats = node.stats else { return "Measuring…" }
        if stats.fileCount == 0 { return "Empty" }
        let total = Format.bytes(stats.totalBytes)
        if stats.localCount == 0 { return "\(total), all online" }
        if stats.localCount == stats.fileCount { return "\(total), all on this Mac" }
        return "\(Format.bytes(stats.localBytes)) of \(total) on this Mac"
    }
}

/// The Automatic / Keep Downloaded / Cloud Only chooser on a row.
struct ModeMenu: View {
    @EnvironmentObject private var model: AppModel
    let url: URL
    let name: String

    var body: some View {
        let provider = model.provider(for: url.path) ?? .finder("Cloud storage")
        if provider.supports(.keep) {
            let mode = model.effectiveMode(for: url)
            Menu {
                Picker("Files in “\(name)”", selection: Binding(
                    get: { mode },
                    set: { model.setMode($0, for: url) }
                )) {
                    ForEach(SyncMode.allCases.filter(provider.supports)) { choice in
                        Label(choice.title, systemImage: choice.symbol).tag(choice)
                    }
                }
                .pickerStyle(.inline)
                if model.explicitMode(for: url) == nil, mode != .automatic {
                    Text("Follows the folder above")
                }
                if !provider.supports(.cloudOnly) {
                    Divider()
                    Button("Manage in Finder…", action: showInFinder)
                    Text("Use Synology Drive in Finder to free up space.")
                }
            } label: {
                Label(mode.shortTitle, systemImage: mode.symbol)
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .tint(mode.tint)
            .opacity(model.explicitMode(for: url) == nil && mode != .automatic ? 0.6 : 1)
            .help(mode.explanation)
        } else {
            Button("Manage in Finder…", action: showInFinder)
                .controlSize(.small)
                .help("Select this folder in Finder to use its provider’s availability controls.")
        }
    }

    private func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct Banner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }
}

/// Shown until Cloudy has been given a folder: what it does, and the button that grants access.
struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 12 : 18) {
            Image(systemName: "icloud.fill")
                .font(.system(size: compact ? 40 : 56))
                .foregroundStyle(.tint)
            Text("Choose what stays on this Mac")
                .font(compact ? .title3.weight(.semibold) : .title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                point(SyncMode.keep, "Keep Downloaded", "Cloudy fetches missing downloads in iCloud Drive and Synology Drive.")
                point(SyncMode.cloudOnly, "Cloud Only", "Cloudy frees space in iCloud Drive after files finish uploading.")
                point(SyncMode.automatic, "Automatic", "Your cloud provider manages downloads.")
            }
            Button("Choose a Cloud Folder…") { model.chooseLocation() }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
            Text("Cloudy never deletes files. A Cloud Only file still shows in Finder and downloads when you open it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 360)
    }

    private func point(_ mode: SyncMode, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: mode.symbol)
                .foregroundStyle(mode == .automatic ? Color.accentColor : mode.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
