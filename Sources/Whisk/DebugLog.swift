import Foundation

private let logQueue = DispatchQueue(label: "whisk.debug-log", qos: .utility)

var debugLogEnabled: Bool { UserDefaults.standard.bool(forKey: "debugLog") }

/// Appends a line to ~/Library/Logs/Whisk.log (handy for diagnosing switching problems).
/// Off by default: enable with `defaults write io.github.nithinkr080.whisk debugLog -bool true`.
/// The message is only built when logging is on, and written off the calling thread.
func debugLog(_ message: @autoclosure () -> String) {
    guard debugLogEnabled else { return }
    let text = message(), now = Date()
    logQueue.async {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Whisk.log")
        guard let data = "\(now.ISO8601Format()) \(text)\n".data(using: .utf8) else { return }
        guard let handle = try? FileHandle(forWritingTo: url) else { try? data.write(to: url); return }
        defer { try? handle.close() }
        // Start over past 2 MB so a forgotten debug switch can't fill the disk.
        if let end = try? handle.seekToEnd(), end > 2_000_000 { try? handle.truncate(atOffset: 0) }
        try? handle.write(contentsOf: data)
    }
}
