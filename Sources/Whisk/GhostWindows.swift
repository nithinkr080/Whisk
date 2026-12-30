import CoreGraphics
import Foundation

/// Windows an app created but never shows (or closed without destroying). macOS lists them like any other window
/// on another Space, so they used to appear in the switcher as windows the user doesn't have open.
///
/// A window only counts as a ghost when both checks agree: it has no picture at all, and a complete search of the
/// app's accessibility elements doesn't find it. A real window on another Space passes at least one of them.
final class GhostWindows: @unchecked Sendable {
    static let shared = GhostWindows()

    private let lock = NSLock()
    private var ghosts = Set<CGWindowID>()
    private var checking = Set<CGWindowID>()
    private let queue = DispatchQueue(label: "whisk.ghost-check", qos: .utility)

    /// Still a ghost right now? A window that has a picture has been shown since, so it is real again.
    func isGhost(_ wid: CGWindowID) -> Bool {
        lock.lock(); let known = ghosts.contains(wid); lock.unlock()
        guard known else { return false }
        if ThumbnailService.captureWindowList(wid) == nil { return true }
        lock.lock(); ghosts.remove(wid); lock.unlock()
        return false
    }

    /// Called for a window on another Space that has no picture: find out in the background whether it is real.
    func investigate(pid: pid_t, wid: CGWindowID) {
        lock.lock()
        let isNew = !ghosts.contains(wid) && checking.insert(wid).inserted
        lock.unlock()
        guard isNew else { return }
        queue.async { [self] in
            let result = WindowActions.probe(pid: pid, windowID: wid)
            lock.lock(); defer { lock.unlock() }
            checking.remove(wid)
            if case .absent = result {
                if ghosts.count > 500 { ghosts.removeAll() }
                ghosts.insert(wid)
                debugLog("window \(wid) of pid \(pid) is never shown: leaving it out of the switcher")
            }
        }
    }
}
