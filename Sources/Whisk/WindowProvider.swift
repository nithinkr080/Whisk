import AppKit
import ApplicationServices

enum SwitchMode { case allApps, currentApp }

final class WindowInfo: ObservableObject, Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String?
    let icon: NSImage
    let bounds: CGRect
    var axWindow: AXUIElement?
    var onOtherSpace: Bool
    var spaceKey = 0
    var displayUUID: String?
    @Published var title: String
    @Published var isMinimized: Bool
    @Published var isAppHidden: Bool
    @Published var isFullscreen: Bool
    @Published var thumbnail: NSImage?

    init(id: CGWindowID, pid: pid_t, appName: String, bundleID: String?, icon: NSImage, bounds: CGRect,
         axWindow: AXUIElement?, onOtherSpace: Bool, title: String, isMinimized: Bool, isAppHidden: Bool, isFullscreen: Bool) {
        self.id = id; self.pid = pid; self.appName = appName; self.bundleID = bundleID; self.icon = icon
        self.bounds = bounds; self.axWindow = axWindow; self.onOtherSpace = onOtherSpace; self.title = title
        self.isMinimized = isMinimized; self.isAppHidden = isAppHidden; self.isFullscreen = isFullscreen
    }
}

enum AX {
    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }

    /// Reads several attributes in one round trip to the app (each round trip waits for the app to answer).
    /// Attributes the element doesn't have come back as an error value, which no `as?` cast below accepts.
    static func attrs(_ el: AXUIElement, _ names: [String]) -> [AnyObject]? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as [AnyObject]?, list.count == names.count else { return nil }
        return list
    }

    static func element(_ v: AnyObject) -> AXUIElement? {
        CFGetTypeID(v) == AXUIElementGetTypeID() ? (v as! AXUIElement) : nil
    }
}

enum WindowProvider {
    private struct AXWin {
        let element: AXUIElement
        let title: String
        let minimized: Bool
        let fullscreen: Bool
    }

    /// Every window that existed when the list was last built (of any app), for dropping stale cached data.
    private(set) static var existingWindowIDs = Set<CGWindowID>()

    /// Apps that own windows. An app's icon and name don't change while it runs, and asking for them again gives a
    /// new image object each time, which has to be decoded and drawn again.
    private final class KnownApp {
        let app: NSRunningApplication
        lazy var name = app.localizedName ?? "App"
        lazy var icon = app.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        init(_ app: NSRunningApplication) { self.app = app }
    }
    private static var known = [pid_t: KnownApp]()

    private static func runningApp(_ pid: pid_t) -> NSRunningApplication? {
        if let k = known[pid], !k.app.isTerminated { return k.app }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        known[pid] = KnownApp(app)
        return app
    }

    /// Windows ordered front-to-back (most recently used first).
    static func windows(mode: SwitchMode) -> [WindowInfo] {
        let s = Settings.shared
        let me = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        let cgList = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        var existing = Set<CGWindowID>(minimumCapacity: cgList.count), owners = Set<pid_t>()
        for d in cgList {
            if let wid = d[kCGWindowNumber as String] as? Int { existing.insert(CGWindowID(wid)) }
            if (d[kCGWindowLayer as String] as? Int) == 0, let pid = d[kCGWindowOwnerPID as String] as? Int { owners.insert(pid_t(pid)) }
        }
        existingWindowIDs = existing

        // Only look at apps that own a window. Going through NSWorkspace.runningApplications instead makes macOS look
        // up the details of every process on the Mac, which took longer than everything else here together.
        known = known.filter { owners.contains($0.key) }
        var apps = [pid_t: NSRunningApplication]()
        for pid in owners where pid != me {
            if mode == .currentApp, pid != frontPID { continue }
            guard let app = runningApp(pid), app.activationPolicy == .regular else { continue }
            if let b = app.bundleIdentifier, s.excludedBundleIDs.contains(b) { continue }
            apps[pid] = app
        }

        // Query every app's windows in parallel so one slow app can't hold up (or drop out of) the list.
        var ax = [CGWindowID: (pid: pid_t, win: AXWin)]()
        let pids = Array(apps.keys)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: pids.count) { i in
            let found = axWindows(for: pids[i], isFrontmost: pids[i] == frontPID)
            lock.lock()
            for (wid, w) in found { ax[wid] = (pids[i], w) }
            lock.unlock()
        }

        let mouseScreenFrame: CGRect? = {
            guard s.screenFilter == .mouseScreen else { return nil }
            let p = NSEvent.mouseLocation
            return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }?.frame
        }()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let primaryWidth = NSScreen.screens.first?.frame.width ?? 0
        let snapshot = SpaceSnapshot()

        var result = [WindowInfo]()
        var seen = Set<CGWindowID>()

        func add(_ info: WindowInfo) {
            guard seen.insert(info.id).inserted else { return }
            if !s.showMinimized && info.isMinimized { return }
            if !s.showHiddenApps && info.isAppHidden { return }
            if !s.showFullscreen && info.isFullscreen { return }
            if !s.showOtherSpaces && info.onOtherSpace { return }
            if let frame = mouseScreenFrame {
                let center = CGPoint(x: info.bounds.midX, y: primaryHeight - info.bounds.midY)
                if !frame.contains(center) { return }
            }
            result.append(info)
        }

        for d in cgList {
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let widNum = d[kCGWindowNumber as String] as? Int,
                  let pidNum = d[kCGWindowOwnerPID as String] as? Int,
                  let app = apps[pid_t(pidNum)] else { continue }
            let wid = CGWindowID(widNum)
            let alpha = (d[kCGWindowAlpha as String] as? Double) ?? 1
            guard alpha > 0.01 else { continue }
            var bounds = CGRect.zero
            if let bd = d[kCGWindowBounds as String] { bounds = CGRect(dictionaryRepresentation: bd as! CFDictionary) ?? .zero }
            guard bounds.width >= 80, bounds.height >= 50 else { continue }
            let cgTitle = (d[kCGWindowName as String] as? String) ?? ""
            let onScreen = (d[kCGWindowIsOnscreen as String] as? Bool) ?? false

            if let entry = ax[wid] {
                let info = makeInfo(wid: wid, app: app, bounds: bounds, ax: entry.win, title: entry.win.title.isEmpty ? cgTitle : entry.win.title, otherSpace: false)
                applySpace(to: info, snapshot: snapshot)
                add(info)
            } else if isPlausibleWindow(bounds, primaryWidth: primaryWidth) {
                // Not reported by Accessibility. macOS's own Space data decides what this window is
                // (the "on screen" flag is unreliable for windows in other Spaces).
                let spaces = snapshot.spaces(of: wid)
                guard !spaces.isEmpty else { continue }   // helper / offscreen surface owned by no Space
                if snapshot.visible.isDisjoint(with: spaces) {
                    // Lives in another Space (including a fullscreen app's own Space).
                    if GhostWindows.shared.isGhost(wid) { continue }
                    let info = makeInfo(wid: wid, app: app, bounds: bounds, ax: nil, title: cgTitle, otherSpace: false)
                    applySpace(to: info, snapshot: snapshot)
                    add(info)
                } else if onScreen {
                    // Visible right now but Accessibility missed it (e.g. the app answered too slowly).
                    add(makeInfo(wid: wid, app: app, bounds: bounds, ax: nil, title: cgTitle, otherSpace: false))
                }
            }
        }

        // Anything Accessibility knows about that CoreGraphics did not list.
        for (wid, entry) in ax.sorted(by: { $0.key < $1.key }) where !seen.contains(wid) {
            guard let app = apps[entry.pid] else { continue }
            let frame = (AX.attr(entry.win.element, kAXPositionAttribute) as AXValue?).flatMap { pos -> CGRect? in
                var p = CGPoint.zero; var sz = CGSize.zero
                AXValueGetValue(pos, .cgPoint, &p)
                if let sv = AX.attr(entry.win.element, kAXSizeAttribute) as AXValue? { AXValueGetValue(sv, .cgSize, &sz) }
                return CGRect(origin: p, size: sz)
            } ?? .zero
            let info = makeInfo(wid: wid, app: app, bounds: frame, ax: entry.win, title: entry.win.title, otherSpace: false)
            applySpace(to: info, snapshot: snapshot)
            add(info)
        }

        // A fullscreen app's own Space often holds small overlay surfaces (popups, toolbars) next to the real
        // window. Only there, keep just the windows comparable in size to the largest one. Regular desktops are untouched.
        var largest = [String: CGFloat]()
        func key(_ w: WindowInfo) -> String { "\(w.pid)-\(w.spaceKey)" }
        func isFullscreenSpaceWindow(_ w: WindowInfo) -> Bool { w.onOtherSpace && w.isFullscreen }
        for w in result where isFullscreenSpaceWindow(w) { largest[key(w), default: 0] = max(largest[key(w)] ?? 0, w.bounds.width * w.bounds.height) }
        result.removeAll { isFullscreenSpaceWindow($0) && $0.bounds.width * $0.bounds.height < (largest[key($0)] ?? 0) * 0.3 }

        // Most recently used first. Windows we have not seen focused yet keep CoreGraphics' order, after the known ones.
        let rank = RecentWindows.shared.ranks()
        let original = Dictionary(uniqueKeysWithValues: result.enumerated().map { ($1.id, $0) })
        result.sort { a, b in
            let ra = rank[a.id] ?? Int.max, rb = rank[b.id] ?? Int.max
            return ra != rb ? ra < rb : original[a.id]! < original[b.id]!
        }
        debugLog("order: " + result.prefix(6).map { "\($0.appName)#\($0.id)" }.joined(separator: ", "))
        return result
    }

    /// Marks a window as living in another Space based on macOS's Space data. Accessibility alone can't tell:
    /// some apps (e.g. VS Code) report windows of every Space, which would skip the Space switch on focus.
    private static func applySpace(to info: WindowInfo, snapshot: SpaceSnapshot) {
        let spaces = snapshot.spaces(of: info.id)
        guard !spaces.isEmpty, snapshot.visible.isDisjoint(with: spaces) else { return }
        let space = spaces.first { snapshot.isFullscreenSpace($0) } ?? spaces[0]
        info.onOtherSpace = true
        info.spaceKey = space
        info.displayUUID = snapshot.display(of: space)
        if snapshot.isFullscreenSpace(space) { info.isFullscreen = true }
    }

    /// Filters out menu-bar strips, fullscreen toolbar overlays and other non-window surfaces.
    private static func isPlausibleWindow(_ b: CGRect, primaryWidth: CGFloat) -> Bool {
        guard b.width >= 80, b.height >= 60 else { return false }
        if b.height < 200, b.width > primaryWidth * 0.8 { return false }
        return true
    }

    private static func makeInfo(wid: CGWindowID, app: NSRunningApplication, bounds: CGRect, ax: AXWin?, title: String, otherSpace: Bool) -> WindowInfo {
        let identity = known[app.processIdentifier] ?? KnownApp(app)
        let name = identity.name, icon = identity.icon
        return WindowInfo(id: wid, pid: app.processIdentifier, appName: name, bundleID: app.bundleIdentifier, icon: icon,
                          bounds: bounds, axWindow: ax?.element, onOtherSpace: otherSpace,
                          title: title.isEmpty ? name : title,
                          isMinimized: ax?.minimized ?? false, isAppHidden: app.isHidden, isFullscreen: ax?.fullscreen ?? false)
    }

    private static let windowAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXMinimizedAttribute, "AXFullScreen"]

    private static func axWindows(for pid: pid_t, isFrontmost: Bool) -> [CGWindowID: AXWin] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // A busy app answers slowly; don't let it hold the switcher up. Whatever isn't read in time still shows
        // up from the CoreGraphics list, just without accessibility details.
        let deadline = Date().addingTimeInterval(0.35)
        var wins: [AXUIElement]?
        if isFrontmost, let values = AX.attrs(app, [kAXWindowsAttribute, kAXFocusedWindowAttribute]) {
            wins = values[0] as? [AXUIElement]
            // The window in use right now must be first in the usage history.
            var focused: CGWindowID = 0
            if let el = AX.element(values[1]), _AXUIElementGetWindow(el, &focused) == .success { RecentWindows.shared.note(focused) }
        } else {
            wins = AX.attr(app, kAXWindowsAttribute)
        }
        guard let wins else { return [:] }
        var out = [CGWindowID: AXWin]()
        for w in wins {
            if Date() > deadline { debugLog("window list: pid \(pid) too slow, skipped remaining windows"); break }
            AXUIElementSetMessagingTimeout(w, 0.15)
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
            guard let values = AX.attrs(w, windowAttributes), values[0] as? String == kAXWindowRole else { continue }
            let sub = values[1] as? String
            let title = values[2] as? String ?? ""
            let ok = sub == kAXStandardWindowSubrole || sub == kAXDialogSubrole || sub == kAXSystemDialogSubrole
                || (sub == nil && !title.isEmpty)
            guard ok else { continue }
            out[wid] = AXWin(element: w, title: title, minimized: values[3] as? Bool ?? false, fullscreen: values[4] as? Bool ?? false)
        }
        return out
    }
}

enum WindowActions {
    // Every call to another app waits for that app to answer. None of that happens on the main thread, which also
    // delivers the keyboard shortcut.
    private static let queue = DispatchQueue(label: "whisk.window-actions", qos: .userInteractive)
    private static let requestLock = NSLock()
    nonisolated(unsafe) private static var latestFocus = 0

    private static func isLatest(_ request: Int) -> Bool {
        requestLock.lock(); defer { requestLock.unlock() }
        return request == latestFocus
    }

    static func focus(_ w: WindowInfo) {
        RecentWindows.shared.note(w.id)
        debugLog("focus wid=\(w.id) app=\(w.appName) otherSpace=\(w.onOtherSpace) space=\(w.spaceKey) ax=\(w.axWindow != nil) min=\(w.isMinimized)")
        requestLock.lock(); latestFocus += 1; let request = latestFocus; requestLock.unlock()
        let pid = w.pid, wid = w.id, minimized = w.isMinimized, known = w.axWindow, otherSpace = w.onOtherSpace
        queue.async {
            // Raising the window's own Accessibility element makes macOS switch to its Space natively (with the
            // normal animation), including fullscreen Spaces. Other-Space windows have no element yet: find it.
            // If the user has already switched again, this older request must not steal the focus back.
            guard isLatest(request) else { return }
            let element = known ?? (otherSpace ? findElement(pid: pid, wid: wid, isWanted: { isLatest(request) }) : nil)
            guard isLatest(request) else { debugLog("  focus of \(wid) dropped: a newer switch came in"); return }
            focusNow(pid: pid, wid: wid, element: element, minimized: minimized)
        }
    }

    /// The window's accessibility element: remembered from before, or found by probing the app.
    private static func findElement(pid: pid_t, wid: CGWindowID, isWanted: () -> Bool = { true }) -> AXUIElement? {
        if let cached = cachedElement(wid) { return cached }
        let start = Date()
        var element: AXUIElement?
        if case .found(let e) = probe(pid: pid, windowID: wid, isWanted: isWanted) { element = e; remember(e, for: wid) }
        debugLog(String(format: "  probed accessibility element: %@ in %.0f ms", element != nil ? "found" : "NOT found", Date().timeIntervalSince(start) * 1000))
        return element
    }

    /// Runs an action on the window's accessibility element, looking the element up first if needed.
    private static func withElement(of w: WindowInfo, _ action: @escaping (AXUIElement) -> Void) {
        let pid = w.pid, wid = w.id, known = w.axWindow
        queue.async { if let el = known ?? findElement(pid: pid, wid: wid) { action(el) } }
    }

    // Elements found by probing, so switching back to the same window doesn't probe again.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var elementCache = [CGWindowID: AXUIElement]()

    private static func remember(_ element: AXUIElement, for wid: CGWindowID) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if elementCache.count > 300 { elementCache.removeAll() }
        elementCache[wid] = element
    }

    private static func cachedElement(_ wid: CGWindowID) -> AXUIElement? {
        cacheLock.lock()
        let element = elementCache[wid]
        cacheLock.unlock()
        guard let element else { return nil }
        var found: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &found) == .success, found == wid else {
            cacheLock.lock(); elementCache[wid] = nil; cacheLock.unlock()
            return nil
        }
        return element
    }

    enum ProbeResult { case found(AXUIElement), absent, gaveUp }

    static func findAXWindow(pid: pid_t, windowID: CGWindowID) -> AXUIElement? {
        if case .found(let e) = probe(pid: pid, windowID: windowID) { return e }
        return nil
    }

    /// Probes the app's accessibility element ids until one is the window with the given id.
    static func probe(pid: pid_t, windowID: CGWindowID, limit: UInt64 = 2500, budget: TimeInterval = 0.8,
                      isWanted: () -> Bool = { true }) -> ProbeResult {
        let deadline = Date().addingTimeInterval(budget)
        var timeouts = 0
        var token = Data(count: 20)
        token.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: Int32(pid), toByteOffset: 0, as: Int32.self)
            raw.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
            raw.storeBytes(of: Int32(0x636f636f), toByteOffset: 8, as: Int32.self)   // "coco"
        }
        for id in 0..<limit {
            token.withUnsafeMutableBytes { $0.storeBytes(of: id, toByteOffset: 12, as: UInt64.self) }
            guard let element = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, 0.05)
            var found: CGWindowID = 0
            let err = _AXUIElementGetWindow(element, &found)
            // An app that keeps timing out is busy or hung: stop instead of waiting on it thousands of times.
            if err == .cannotComplete {
                timeouts += 1
                if timeouts >= 3 { debugLog("  probe gave up: app not responding"); return .gaveUp }
            } else {
                timeouts = 0
            }
            if id % 64 == 0 {
                if Date() > deadline { debugLog("  probe gave up: over time budget at id \(id)"); return .gaveUp }
                if !isWanted() { return .gaveUp }
            }
            if err == .success, found == windowID,
               (AX.attr(element, kAXRoleAttribute) as String?) == kAXWindowRole {
                return .found(element)
            }
        }
        return .absent
    }

    private static func focusNow(pid: pid_t, wid: CGWindowID, element: AXUIElement?, minimized: Bool) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        if app.isHidden { app.unhide() }
        if let element, minimized {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        bringToFront(pid: pid, wid: wid)
        if let element {
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        } else {
            // No handle on the window at all: activating the app at least takes us to its last-used Space.
            DispatchQueue.main.async { app.activate() }
        }
    }

    static func bringToFront(pid: pid_t, wid: CGWindowID) {
        var psn = ProcessSerialNumber()
        guard skyLightFocusAvailable, GetProcessForPID(pid, &psn) == noErr else { return }
        _ = _SLPSSetFrontProcessWithOptions(&psn, wid, 0x200)
        makeKeyWindow(&psn, wid)
    }

    private static func makeKeyWindow(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID) {
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        var w = wid
        memcpy(&bytes[0x3c], &w, MemoryLayout<UInt32>.size)
        memset(&bytes[0x20], 0xff, 0x10)
        bytes[0x08] = 0x01
        _ = SLPSPostEventRecordTo(&psn, &bytes)
        bytes[0x08] = 0x02
        _ = SLPSPostEventRecordTo(&psn, &bytes)
    }

    static func close(_ w: WindowInfo) {
        withElement(of: w) { ax in
            if let button: AXUIElement = AX.attr(ax, kAXCloseButtonAttribute) {
                AXUIElementPerformAction(button, kAXPressAction as CFString)
            }
        }
    }

    static func toggleMinimize(_ w: WindowInfo) {
        let target = !w.isMinimized
        withElement(of: w) { ax in
            guard AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, target as CFBoolean) == .success else { return }
            DispatchQueue.main.async { w.isMinimized = target }
        }
    }

    static func toggleFullscreen(_ w: WindowInfo) {
        let target = !w.isFullscreen
        withElement(of: w) { ax in
            guard AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, target as CFBoolean) == .success else { return }
            DispatchQueue.main.async { w.isFullscreen = target }
        }
    }

    static func quit(pid: pid_t) { NSRunningApplication(processIdentifier: pid)?.terminate() }

    static func hide(pid: pid_t) { NSRunningApplication(processIdentifier: pid)?.hide() }
}
