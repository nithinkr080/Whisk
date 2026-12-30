import AppKit
import ScreenCaptureKit

/// Captures window thumbnails. Cached thumbnails are shown instantly and refreshed in the background each
/// time the switcher opens.
///
/// The primary capture API is CGWindowListCreateImage: unlike ScreenCaptureKit it can read windows that are
/// not currently drawn (fullscreen apps and windows on other Spaces). It is deprecated, so it is looked up at
/// runtime and ScreenCaptureKit is used as the fallback if it ever disappears.
@MainActor
final class ThumbnailService {
    static let shared = ThumbnailService()

    private struct Entry { let image: NSImage; let bytes: Int; let taken: CFTimeInterval }
    private struct Target { let id: CGWindowID; let pid: pid_t; let mayBeGhost: Bool }

    private var cache = [CGWindowID: Entry]()
    /// Windows neither API could capture, and when to try again: the fallback is far too slow to repeat every time.
    private var retryAfter = [CGWindowID: CFTimeInterval]()
    private var refresh: Task<Void, Never>?

    private static let maxCacheBytes = 48 << 20
    private static let freshFor: CFTimeInterval = 0.5

    func apply(to windows: [WindowInfo], pixelHeight: CGFloat) {
        for w in windows { if let c = cache[w.id] { w.thumbnail = c.image } }
        guard CGPreflightScreenCaptureAccess() else { return }
        prune(keeping: windows)

        // Windows without any picture yet come first, then the others in switcher order. A picture taken a moment
        // ago (reopening the switcher quickly) is still good.
        let now = CACurrentMediaTime()
        let due = windows.filter { w in
            if let c = cache[w.id] { return now - c.taken > Self.freshFor }
            return now >= retryAfter[w.id] ?? 0
        }
        let ordered = due.filter { cache[$0.id] == nil } + due.filter { cache[$0.id] != nil }
        let targets = ordered.map { Target(id: $0.id, pid: $0.pid, mayBeGhost: $0.onOtherSpace && $0.axWindow == nil) }
        let byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let height = Int(pixelHeight)

        refresh?.cancel()   // an older pass would only repeat the same work next to this one
        refresh = Task { [weak self] in
            for t in targets {
                if Task.isCancelled { return }
                let cg = await Self.capture(t, maxHeight: height)
                guard let self else { return }
                guard let cg else { self.retryAfter[t.id] = CACurrentMediaTime() + 20; continue }
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
                self.cache[t.id] = Entry(image: img, bytes: cg.bytesPerRow * cg.height, taken: CACurrentMediaTime())
                byID[t.id]?.thumbnail = img
            }
        }
    }

    /// Frees every stored picture (used when previews are switched off).
    func clear() {
        refresh?.cancel()
        cache.removeAll()
        retryAfter.removeAll()
    }

    /// Drops pictures of windows that no longer exist, and the oldest ones beyond the memory limit.
    private func prune(keeping windows: [WindowInfo]) {
        let existing = WindowProvider.existingWindowIDs
        cache = cache.filter { existing.contains($0.key) }
        retryAfter = retryAfter.filter { existing.contains($0.key) }
        var total = cache.values.reduce(0) { $0 + $1.bytes }
        guard total > Self.maxCacheBytes else { return }
        let shown = Set(windows.map(\.id))
        for (id, entry) in cache.sorted(by: { $0.value.taken < $1.value.taken }) where !shown.contains(id) {
            cache[id] = nil
            total -= entry.bytes
            if total <= Self.maxCacheBytes { break }
        }
    }

    private nonisolated static func capture(_ t: Target, maxHeight: Int) async -> CGImage? {
        // The full-size picture is several MB: release it right after scaling instead of whenever the pool drains.
        let small: CGImage? = autoreleasepool {
            guard let full = captureWindowList(t.id), full.width > 20, full.height > 20 else { return nil }
            return downscale(full, maxHeight: maxHeight)
        }
        if let small { return small }
        if t.mayBeGhost, canReadHiddenWindows { GhostWindows.shared.investigate(pid: t.pid, wid: t.id) }
        return await captureScreenCaptureKit(t, maxHeight: maxHeight)
    }

    // MARK: CGWindowListCreateImage

    private typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private nonisolated static let createImage: CreateImageFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: CreateImageFn.self)
    }()
    nonisolated static var canReadHiddenWindows: Bool { createImage != nil }

    nonisolated static func captureWindowList(_ id: CGWindowID) -> CGImage? {
        let includingWindow: UInt32 = 1 << 3          // kCGWindowListOptionIncludingWindow
        let ignoreFraming: UInt32 = 1 << 0            // kCGWindowImageBoundsIgnoreFraming
        let nominalResolution: UInt32 = 1 << 4        // kCGWindowImageNominalResolution
        return createImage?(.null, includingWindow, id, ignoreFraming | nominalResolution)?.takeRetainedValue()
    }

    private nonisolated static func downscale(_ image: CGImage, maxHeight: Int) -> CGImage? {
        guard image.height > maxHeight, maxHeight > 0 else { return image }
        let scale = CGFloat(maxHeight) / CGFloat(image.height)
        let width = max(1, Int(CGFloat(image.width) * scale))
        // BGRA is what the GPU uses, so the picture is shown without another converted copy.
        guard let ctx = CGContext(data: nil, width: width, height: maxHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: maxHeight))
        return ctx.makeImage() ?? image
    }

    // MARK: ScreenCaptureKit fallback

    private nonisolated static func captureScreenCaptureKit(_ t: Target, maxHeight: Int) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let sc = content.windows.first(where: { $0.windowID == t.id }),
              sc.frame.width > 1, sc.frame.height > 1 else { return nil }
        let factor = min(CGFloat(maxHeight) / sc.frame.height, 2)
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int(sc.frame.width * factor))
        cfg.height = max(1, Int(sc.frame.height * factor))
        cfg.showsCursor = false
        cfg.scalesToFit = true
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: cfg)
    }
}
