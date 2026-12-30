import SwiftUI
import ServiceManagement

enum TriggerModifier: String, CaseIterable, Identifiable {
    case option, control, command

    var id: String { rawValue }

    var title: String {
        switch self {
        case .option: return "Option (⌥)"
        case .control: return "Control (⌃)"
        case .command: return "Command (⌘) — replaces the system app switcher"
        }
    }

    var symbol: String {
        switch self {
        case .option: return "⌥"
        case .control: return "⌃"
        case .command: return "⌘"
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .option: return .maskAlternate
        case .control: return .maskControl
        case .command: return .maskCommand
        }
    }
}

enum TileSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var thumbHeight: CGFloat {
        switch self {
        case .small: return 100
        case .medium: return 140
        case .large: return 190
        }
    }
}

enum ThemeChoice: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum ScreenFilter: String, CaseIterable, Identifiable {
    case all, mouseScreen
    var id: String { rawValue }
    var title: String { self == .all ? "All screens" : "Only the screen with the mouse pointer" }
}

/// All user preferences, persisted in UserDefaults.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard
    /// Off for the developer aids, so trying out a look never changes the user's own preferences.
    static var persists = true
    private func save(_ value: Any, _ key: String) { if Self.persists { d.set(value, forKey: key) } }

    @Published var triggerModifier: TriggerModifier { didSet { save(triggerModifier.rawValue, "triggerModifier") } }
    @Published var tileSize: TileSize { didSet { save(tileSize.rawValue, "tileSize") } }
    @Published var theme: ThemeChoice { didSet { save(theme.rawValue, "theme") } }
    @Published var screenFilter: ScreenFilter { didSet { save(screenFilter.rawValue, "screenFilter") } }
    @Published var showThumbnails: Bool { didSet { save(showThumbnails, "showThumbnails") } }
    @Published var showTitles: Bool { didSet { save(showTitles, "showTitles") } }
    /// Experimental: Liquid Glass panel with a fluid selection that flows from window to window.
    @Published var liquidGlass: Bool { didSet { save(liquidGlass, "liquidGlass") } }
    /// Liquid Glass frostedness: 0 = crystal clear, 1 = heavily frosted.
    @Published var glassFrost: Double { didSet { save(glassFrost, "glassFrost") } }
    @Published var showMinimized: Bool { didSet { save(showMinimized, "showMinimized") } }
    @Published var showHiddenApps: Bool { didSet { save(showHiddenApps, "showHiddenApps") } }
    @Published var showFullscreen: Bool { didSet { save(showFullscreen, "showFullscreen") } }
    @Published var showOtherSpaces: Bool { didSet { save(showOtherSpaces, "showOtherSpaces") } }
    @Published var showMenuBarIcon: Bool { didSet { save(showMenuBarIcon, "showMenuBarIcon") } }
    /// Seconds to wait before the panel appears. A quick tap switches without showing it.
    @Published var showDelay: Double { didSet { save(showDelay, "showDelay") } }
    @Published var excludedBundleIDs: [String] { didSet { save(excludedBundleIDs, "excludedBundleIDs") } }

    @Published var launchAtLogin: Bool {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Whisk: launch-at-login change failed: \(error)")
            }
        }
    }

    private init() {
        d.register(defaults: [
            "showThumbnails": true, "showTitles": true, "showMinimized": true, "showHiddenApps": true,
            "showFullscreen": true, "showOtherSpaces": true, "showMenuBarIcon": true, "showDelay": 0.1, "glassFrost": 0.3,
        ])
        triggerModifier = TriggerModifier(rawValue: d.string(forKey: "triggerModifier") ?? "") ?? .option
        tileSize = TileSize(rawValue: d.string(forKey: "tileSize") ?? "") ?? .medium
        theme = ThemeChoice(rawValue: d.string(forKey: "theme") ?? "") ?? .system
        screenFilter = ScreenFilter(rawValue: d.string(forKey: "screenFilter") ?? "") ?? .all
        showThumbnails = d.bool(forKey: "showThumbnails")
        showTitles = d.bool(forKey: "showTitles")
        liquidGlass = d.bool(forKey: "liquidGlass")
        glassFrost = d.double(forKey: "glassFrost")
        showMinimized = d.bool(forKey: "showMinimized")
        showHiddenApps = d.bool(forKey: "showHiddenApps")
        showFullscreen = d.bool(forKey: "showFullscreen")
        showOtherSpaces = d.bool(forKey: "showOtherSpaces")
        showMenuBarIcon = d.bool(forKey: "showMenuBarIcon")
        showDelay = d.double(forKey: "showDelay")
        excludedBundleIDs = d.stringArray(forKey: "excludedBundleIDs") ?? []
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

}

enum Layout {
    static let pad: CGFloat = 22
    static let gap: CGFloat = 8
    static let tilePad: CGFloat = 10
    static let corner: CGFloat = 28
}
