import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let hotKeys = HotKeyManager()
    private let permissions = PermissionState.shared
    private var statusItem: NSStatusItem?
    private var prefsWindow: NSWindow?
    private var permissionsWindow: NSWindow?
    private var pollTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var activity: NSObjectProtocol?
    private var signalSources = [DispatchSourceSignal]()
    private var prefsOrigin: NSPoint?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A menu-bar utility with no windows is a prime App Nap candidate; napping delays timers and redraws,
        // which makes the switcher panel show up late or not at all after the app has been idle.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Whisk listens for the window-switching shortcut")
        // Every Accessibility call to another app blocks until it answers, 6 s by default. A busy app could then
        // freeze Whisk (and with it the shortcut) for a long time, so cap the wait for every element we don't set
        // explicitly.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        quitOtherCopies()
        quitCleanlyOnSignals()
        RecentWindows.shared.start()
        permissions.refresh()
        if !permissions.allGranted { showPermissions() }

        let settings = Settings.shared
        settings.$showMenuBarIcon.receive(on: RunLoop.main).sink { [weak self] in self?.setMenuBarIcon(visible: $0) }.store(in: &cancellables)
        settings.$triggerModifier.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.hotKeys.applySystemShortcutOverrides()
            self?.hotKeys.registerSystemHotKeys()
        }.store(in: &cancellables)

        installHotKeysIfPossible()
        // Keep checking: the user grants permissions while the app is already running.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        pollTimer?.tolerance = 0.3   // lets macOS combine this with other wake-ups
    }

    /// Two copies running at once (say, a new download next to the old one) would fight over the shortcut: the one
    /// just opened wins.
    private func quitOtherCopies() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: id)
        where other.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            debugLog("quitting another running copy (pid \(other.processIdentifier))")
            other.terminate()
        }
    }

    /// `kill` and logout scripts end the app without the normal quit steps, which would leave ⌘Tab dead system-wide.
    private func quitCleanlyOnSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeys.restoreSystemShortcuts()
    }

    /// Launching the app again (e.g. from Finder) opens Preferences — handy when the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPreferences()
        return true
    }

    private func poll() {
        let before = permissions.allGranted
        permissions.refresh()
        if hotKeys.isInstalled, !permissions.accessibility {
            debugLog("accessibility permission was removed: releasing the shortcut")
            hotKeys.uninstall()
        }
        installHotKeysIfPossible()
        hotKeys.ensureHealthy()
        RecentWindows.shared.tick()
        if !before, permissions.allGranted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.permissionsWindow?.close() }
        }
    }

    private func installHotKeysIfPossible() {
        guard !hotKeys.isInstalled, AXIsProcessTrusted() else { return }
        if hotKeys.install() {
            hotKeys.applySystemShortcutOverrides()
            hotKeys.registerSystemHotKeys()
        }
    }

    // MARK: Menu bar

    private func setMenuBarIcon(visible: Bool) {
        if !visible {
            if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
            statusItem = nil
            return
        }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Whisk")
        let menu = NSMenu()
        menu.addItem(withTitle: "Preferences…", action: #selector(openPreferences), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Permissions…", action: #selector(openPermissions), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Whisk", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        statusItem = item
    }

    @objc private func openPreferences() { showPreferences() }
    @objc private func openPermissions() { showPermissions() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Windows

    private func showPreferences() {
        if prefsWindow == nil {
            let w = makePreferencesWindow()
            if let prefsOrigin { w.setFrameOrigin(prefsOrigin) }
            w.delegate = self
            prefsWindow = w
        }
        present(prefsWindow!)
    }

    private func showPermissions() {
        if permissionsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: PermissionsView()))
            w.title = "Whisk Setup"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            w.delegate = self
            permissionsWindow = w
        }
        present(permissionsWindow!)
    }

    private func present(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

extension AppDelegate: NSWindowDelegate {
    /// Closed windows are thrown away. Kept around, the Appearance preview went on animating in the closed window for
    /// as long as Whisk ran, and its pages and images stayed in memory.
    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        if w === prefsWindow { prefsOrigin = w.frame.origin; prefsWindow = nil }
        if w === permissionsWindow { permissionsWindow = nil }
        DispatchQueue.main.async { w.contentViewController = nil }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { malloc_zone_pressure_relief(nil, 0) }
    }
}
