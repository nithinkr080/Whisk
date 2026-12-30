import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Global keyboard handling through a CGEventTap (requires the Accessibility permission).
///
///  - <modifier> Tab           → switch between all windows (add ⇧ to go backwards)
///  - <modifier> `             → switch between windows of the frontmost app
///  - while open: ← → ↑ ↓, Return, Esc, Q quit app, W close window, M minimize, H hide app
@MainActor
final class HotKeyManager {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var hotKeyRefs = [EventHotKeyRef]()
    private var hotKeyHandler: EventHandlerRef?
    private var lastTrigger: (code: Int, shift: Bool, time: CFTimeInterval) = (0, false, 0)
    private let controller = SwitcherController.shared

    private enum Key {
        static let tab = 48, backtick = 50, escape = 53, enter = 36, keypadEnter = 76
        static let left = 123, right = 124, down = 125, up = 126
        static let q = 12, w = 13, m = 46, h = 4
    }

    var isInstalled: Bool { tap != nil }

    @discardableResult
    func install() -> Bool {
        guard tap == nil else { return true }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated { manager.handle(type: type, event: event) }
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// The shortcut itself, from either path. Returns false when there was nothing to switch to.
    @discardableResult
    private func handleShortcut(code: Int, shift: Bool, via: String, isRepeat: Bool = false) -> Bool {
        // The same key press can arrive through both the event tap and the registered hot key: act on it once.
        let now = CACurrentMediaTime()
        if !isRepeat, lastTrigger.code == code, lastTrigger.shift == shift, now - lastTrigger.time < 0.02 { return true }
        lastTrigger = (code, shift, now)
        if !controller.isActive {
            debugLog("shortcut via \(via)\(IsSecureEventInputEnabled() ? " (secure keyboard entry is on)" : "")")
            return controller.begin(mode: code == Key.tab ? .allApps : .currentApp, reverse: shift)
        }
        controller.advance(shift ? -1 : 1)
        return true
    }

    /// While an app has Secure Keyboard Entry on (password fields, Terminal's option, some browsers), macOS hides
    /// every keystroke from event taps, so the shortcut silently did nothing until focus moved elsewhere. Hot keys
    /// registered with the system are still delivered, so register the shortcut that way too. (Only the shortcut
    /// works in that state; the release of the modifier is picked up by the controller's key-state check.)
    func registerSystemHotKeys() {
        unregisterSystemHotKeys()
        if hotKeyHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKey = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { manager.systemHotKeyPressed(hotKey.id) }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        }
        let mod: UInt32
        switch Settings.shared.triggerModifier {
        case .command: mod = UInt32(cmdKey)
        case .option: mod = UInt32(optionKey)
        case .control: mod = UInt32(controlKey)
        }
        let shift = UInt32(shiftKey)
        let combos: [(id: UInt32, key: Int, mods: UInt32)] = [
            (1, kVK_Tab, mod), (2, kVK_Tab, mod | shift), (3, kVK_ANSI_Grave, mod), (4, kVK_ANSI_Grave, mod | shift),
        ]
        for c in combos {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x5768_736B), id: c.id)   // 'Whsk'
            if RegisterEventHotKey(UInt32(c.key), c.mods, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                hotKeyRefs.append(ref)
            } else {
                debugLog("could not register system hot key \(c.id)")
            }
        }
    }

    func unregisterSystemHotKeys() {
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
    }

    private func systemHotKeyPressed(_ id: UInt32) {
        handleShortcut(code: id <= 2 ? Key.tab : Key.backtick, shift: id == 2 || id == 4, via: "system hot key")
    }

    /// Lets go of the keyboard completely (the Accessibility permission was taken away): a tap without permission can
    /// hold up typing, and macOS should get its own ⌘Tab back.
    func uninstall() {
        controller.cancel()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        unregisterSystemHotKeys()
        restoreSystemShortcuts()
    }

    /// Called every second. macOS can switch a tap off (if a callback was ever slow) or invalidate it; either way
    /// the shortcut would silently stop working until Whisk was restarted. Turn it back on, or rebuild it.
    func ensureHealthy() {
        guard let tap else { return }
        if !CFMachPortIsValid(tap) {
            debugLog("event tap was invalidated: recreating it")
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
            self.tap = nil
            self.source = nil
            if install() { applySystemShortcutOverrides() }
        } else if !CGEvent.tapIsEnabled(tap: tap) {
            debugLog("event tap was disabled: re-enabling it")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        // Another copy of Whisk that quits hands ⌘Tab back to macOS, also when this one is using it.
        if Settings.shared.triggerModifier == .command, CGSIsSymbolicHotKeyEnabled(1) {
            debugLog("macOS had taken ⌘Tab back: taking it over again")
            applySystemShortcutOverrides()
        }
    }

    /// ⌘Tab / ⌘` are owned by the system; free them up while ⌘ is the chosen trigger.
    func applySystemShortcutOverrides() {
        let takeOver = Settings.shared.triggerModifier == .command
        for id: Int32 in [1, 2, 27] { _ = CGSSetSymbolicHotKeyEnabled(id, !takeOver) }
    }

    func restoreSystemShortcuts() {
        for id: Int32 in [1, 2, 27] { _ = CGSSetSymbolicHotKeyEnabled(id, true) }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            debugLog("event tap disabled by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input")): re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }

        let flags = event.flags
        let trigger = Settings.shared.triggerModifier.flag
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))

        switch type {
        case .flagsChanged:
            if controller.isActive, !flags.contains(trigger) { controller.commit() }
            return pass

        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !controller.isActive {
                guard code == Key.tab || code == Key.backtick, holdsOnlyTrigger(flags, trigger) else { return pass }
                return handleShortcut(code: code, shift: flags.contains(.maskShift), via: "event tap", isRepeat: isRepeat) ? nil : pass
            }
            switch code {
            case Key.tab, Key.backtick: handleShortcut(code: code, shift: flags.contains(.maskShift), via: "event tap", isRepeat: isRepeat)
            case Key.right: controller.advance(1)
            case Key.left: controller.advance(-1)
            case Key.down: controller.moveVertically(1)
            case Key.up: controller.moveVertically(-1)
            case Key.escape: controller.cancel()
            case Key.enter, Key.keypadEnter: controller.commit()
            case Key.q where !isRepeat: controller.quitSelectedApp()
            case Key.w where !isRepeat: controller.closeSelectedWindow()
            case Key.m where !isRepeat: controller.toggleMinimizeSelected()
            case Key.h where !isRepeat: controller.hideSelectedApp()
            default: break
            }
            return nil   // swallow every key while the switcher is open

        case .keyUp:
            return controller.isActive ? nil : pass

        default:
            return pass
        }
    }

    /// True when the trigger modifier is down and no other of ⌘ ⌃ ⌥ is (⇧ is allowed for reverse).
    private func holdsOnlyTrigger(_ flags: CGEventFlags, _ trigger: CGEventFlags) -> Bool {
        let relevant: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        return flags.intersection(relevant) == trigger
    }
}
