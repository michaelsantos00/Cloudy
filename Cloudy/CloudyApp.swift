import AppKit
import SwiftUI

@main
struct CloudyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            PanelView()
                .environmentObject(model)
        } label: {
            Image(systemName: model.menuBarSymbol)
                .accessibilityLabel("Cloudy")
        }
        .menuBarExtraStyle(.window)
        // Only reachable while the Dock icon is showing, when Cloudy has a menu bar of its own.
        .commands {
            CommandGroup(after: .appInfo) {
                if AppUpdater.isAvailable {
                    Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { WindowManager.shared.showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        DockIcon.apply()
        // Starts Sparkle's scheduled checks in the direct download build; does nothing in the App Store build.
        _ = AppUpdater.shared
        // A menu bar app shows nothing on its first launch, so greet the person once.
        if AppModel.shared.shouldShowWelcome() {
            WindowManager.shared.showWelcome()
        }
    }

    /// A click on the Dock icon, or opening Cloudy again while it runs: there is no main window, so
    /// show Settings (or the welcome screen until a folder has been granted).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        DockIcon.reassertApplied()
        if AppModel.shared.needsSetup {
            WindowManager.shared.showWelcome()
        } else {
            WindowManager.shared.showSettings()
        }
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        DockIcon.reassertApplied()
    }

    /// A folder dropped on the app icon (or opened with it) is added like one picked in the panel.
    /// `cloudy://` links are commands (see `AppModel.handle(link:)`).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                guard url.hasDirectoryPath else { continue }
                AppModel.shared.addLocation(url)
                if !AppModel.shared.needsSetup { WindowManager.shared.closeWelcome() }
            } else if url.scheme == "cloudy" {
                AppModel.shared.handle(link: url)
            }
        }
    }
}

/// Settings and welcome are plain AppKit windows hosting SwiftUI, which behaves better than the
/// SwiftUI Settings scene in an app that has no Dock icon.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    static let shared = WindowManager()
    private var settings: NSWindow?
    private var welcome: NSWindow?

    func showSettings() {
        if settings == nil {
            settings = makeWindow(title: "Cloudy Settings", content: SettingsView())
        }
        present(settings)
    }

    func showWelcome() {
        if welcome == nil {
            welcome = makeWindow(title: "Welcome to Cloudy", content: WelcomeSheet())
        }
        present(welcome)
    }

    func closeWelcome() {
        welcome?.close()
    }

    #if DEBUG
    var settingsWindow: NSWindow? { settings }
    #endif

    private func makeWindow(title: String, content: some View) -> NSWindow {
        let host = NSHostingController(rootView: content.environmentObject(AppModel.shared))
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The first-launch window: the welcome text, closing itself once a folder has been granted.
private struct WelcomeSheet: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            if let message = model.alertMessage {
                Banner(text: message) { model.alertMessage = nil }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if model.needsSetup {
                WelcomeView()
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)
                Text("You’re set")
                    .font(.title2.weight(.semibold))
                Text("Click the cloud in the menu bar to see the availability options for your folders.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Done") { WindowManager.shared.closeWelcome() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 440)
    }
}
