import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI

// ── Types ───────────────────────────────────────────────────────────────

/// A key plus Carbon modifier flags, stored in config as "ctrl+option+space".
struct HotKeyCombo: Equatable {
    let keyCode: Int
    let modifiers: Int

    init(keyCode: Int, modifiers: Int) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init?(config: String) {
        let parts = config.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, let code = keyNames.first(where: { $0.value == key })?.key else { return nil }
        keyCode = code
        modifiers = parts.dropLast().compactMap { modifierNames[$0] }.reduce(0, |)
    }

    init?(event: NSEvent) {
        guard keyNames[Int(event.keyCode)] != nil else { return nil }
        keyCode = Int(event.keyCode)
        modifiers = carbonFlags(event)
    }

    /// A modifier pressed on its own, like Right ⌃. Carbon can't register these, so ModifierKeyMonitor handles them.
    var isModifierOnly: Bool { soloModifiers[keyCode] != nil && modifiers == 0 }

    var configString: String {
        let mods = modifierOrder.filter { modifiers & $0.flag != 0 }.map(\.name)
        return (mods + [keyNames[keyCode] ?? "?"]).joined(separator: "+")
    }

    var display: String {
        if isModifierOnly, let solo = soloModifiers[keyCode] { return solo.display }
        return modifierOrder.filter { modifiers & $0.flag != 0 }.map(\.symbol).joined() + keyDisplay(keyCode)
    }

    /// Any key is allowed, but a bare typing key (no ⌘⌃⌥, not a function key) fires whenever the user types it.
    var firesWhileTyping: Bool {
        !isModifierOnly && modifiers & (cmdKey | controlKey | optionKey) == 0 && !functionKeys.contains(keyCode)
            && !navigationKeys.contains(keyCode)
    }
}

struct HotKeyConflict: Identifiable {
    enum Severity { case system, appMenu, typing }
    let id = UUID()
    let severity: Severity
    let message: String
}

// ── Constants ───────────────────────────────────────────────────────────

private let keyNames: [Int: String] = {
    var names: [Int: String] = [
        kVK_Space: "space", kVK_Return: "return", kVK_Tab: "tab", kVK_Delete: "delete",
        kVK_ForwardDelete: "forwarddelete", kVK_LeftArrow: "left", kVK_RightArrow: "right", kVK_UpArrow: "up",
        kVK_DownArrow: "down", kVK_Home: "home", kVK_End: "end", kVK_PageUp: "pageup", kVK_PageDown: "pagedown",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Slash: "/", kVK_ANSI_Period: ".",
        kVK_ANSI_Comma: ",", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\", kVK_ANSI_Grave: "`",
    ]
    let letters: [(String, Int)] = [
        ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
        ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
        ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
        ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
        ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
        ("z", kVK_ANSI_Z), ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3),
        ("4", kVK_ANSI_4), ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8),
        ("9", kVK_ANSI_9),
    ]
    for (name, code) in letters { names[code] = name }
    for (i, code) in functionKeyCodes.enumerated() { names[code] = "f\(i + 1)" }
    for (code, solo) in soloModifiers { names[code] = solo.name }
    return names
}()

/// Modifier keys that can be a shortcut on their own. `deviceMask` is the NX_DEVICE* bit macOS sets in an
/// event's flags while that physical key is down, which is how left and right are told apart.
private let soloModifiers: [Int: (name: String, display: String, deviceMask: UInt64)] = [
    kVK_RightControl: ("rightctrl", "Right ⌃", 0x2000), kVK_Control: ("leftctrl", "Left ⌃", 0x0001),
    kVK_RightOption: ("rightoption", "Right ⌥", 0x0040), kVK_Option: ("leftoption", "Left ⌥", 0x0020),
    kVK_RightCommand: ("rightcmd", "Right ⌘", 0x0010), kVK_Command: ("leftcmd", "Left ⌘", 0x0008),
    kVK_RightShift: ("rightshift", "Right ⇧", 0x0004), kVK_Shift: ("leftshift", "Left ⇧", 0x0002),
    kVK_Function: ("fn", "fn", 0x80_0000),
]

/// How long a solo modifier must be held alone before Vohyce reacts. Shorter than a chord like ⌃C takes to type,
/// so normal shortcuts using that key never flash the HUD.
private let soloModifierDelay: TimeInterval = 0.15

private let functionKeyCodes = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                                kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19]
private let functionKeys = Set(functionKeyCodes)
private let navigationKeys: Set<Int> = [kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete]

private let keySymbols: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
    kVK_PageUp: "⇞", kVK_PageDown: "⇟",
]

private let modifierOrder: [(flag: Int, name: String, symbol: String)] = [
    (controlKey, "ctrl", "⌃"), (optionKey, "option", "⌥"), (shiftKey, "shift", "⇧"), (cmdKey, "cmd", "⌘"),
]

private let modifierNames: [String: Int] = [
    "cmd": cmdKey, "command": cmdKey, "opt": optionKey, "option": optionKey, "alt": optionKey,
    "ctrl": controlKey, "control": controlKey, "shift": shiftKey,
]

/// CopySymbolicHotKeys says a shortcut is taken but not by what. These are the IDs macOS uses in
/// com.apple.symbolichotkeys for the shortcuts people are most likely to collide with.
private let symbolicHotKeyNames: [Int: String] = [
    64: "Spotlight", 65: "Finder search window", 60: "Select previous input source",
    61: "Select next input source", 32: "Mission Control", 33: "Application windows", 36: "Show Desktop",
    28: "Screenshot to file", 29: "Screenshot to clipboard", 30: "Screenshot area to file",
    31: "Screenshot area to clipboard", 184: "Screenshot options", 79: "Move left a space",
    81: "Move right a space", 162: "Show Launchpad", 52: "Turn Dock hiding on/off", 7: "Move focus to menu bar",
    98: "Show Help menu", 160: "Show Launchpad", 190: "Quick Note", 164: "Dictation",
]

/// macOS only writes a symbolic hot key to its prefs once the user changes it, so the defaults
/// (Spotlight's ⌘Space and friends) need naming from Apple's documented shortcut list.
private let defaultSymbolicHotKeys: [(keyCode: Int, modifiers: Int, name: String)] = [
    (kVK_Space, cmdKey, "Spotlight"), (kVK_Space, cmdKey | optionKey, "Finder search window"),
    (kVK_Space, controlKey, "Select previous input source"),
    (kVK_Space, controlKey | optionKey, "Select next input source"),
    (kVK_ANSI_3, cmdKey | shiftKey, "Screenshot"), (kVK_ANSI_3, cmdKey | shiftKey | controlKey, "Screenshot to clipboard"),
    (kVK_ANSI_4, cmdKey | shiftKey, "Screenshot of area"),
    (kVK_ANSI_4, cmdKey | shiftKey | controlKey, "Screenshot of area to clipboard"),
    (kVK_ANSI_5, cmdKey | shiftKey, "Screenshot options"), (kVK_UpArrow, controlKey, "Mission Control"),
    (kVK_DownArrow, controlKey, "Application windows"), (kVK_LeftArrow, controlKey, "Move left a space"),
    (kVK_RightArrow, controlKey, "Move right a space"), (kVK_F2, controlKey, "Move focus to menu bar"),
    (kVK_ANSI_Slash, cmdKey | shiftKey, "Show Help menu"),
]

private let axTimeoutSeconds: Float = 0.25

// ── Display ─────────────────────────────────────────────────────────────

private func keyDisplay(_ code: Int) -> String {
    keySymbols[code] ?? (keyNames[code] ?? "?").uppercased()
}

// ── Conflicts ───────────────────────────────────────────────────────────

/// macOS's own shortcuts (Spotlight, input sources, screenshots, Mission Control...).
func systemConflicts(_ combo: HotKeyCombo) -> [HotKeyConflict] {
    if combo.isModifierOnly { return soloModifierConflicts(combo) }
    var array: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&array) == noErr, let list = array?.takeRetainedValue() as? [[String: Any]] else { return [] }
    let taken = list.contains { entry in
        (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true
            && (entry[kHISymbolicHotKeyCode as String] as? Int) == combo.keyCode
            && (entry[kHISymbolicHotKeyModifiers as String] as? Int) == combo.modifiers
    }
    guard taken else { return [] }
    let name = symbolicHotKeyName(combo)
        ?? defaultSymbolicHotKeys.first { $0.keyCode == combo.keyCode && $0.modifiers == combo.modifiers }?.name
        ?? "a macOS keyboard shortcut"
    return [HotKeyConflict(severity: .system, message: "macOS uses \(combo.display) for \(name)")]
}

private func soloModifierConflicts(_ combo: HotKeyCombo) -> [HotKeyConflict] {
    guard combo.keyCode == kVK_Function else { return [] }
    // System Settings > Keyboard > "Press 🌐 key to".
    // The key is absent until the user changes the setting; macOS's default is Show Emoji & Symbols.
    let prefs = UserDefaults(suiteName: "com.apple.HIToolbox")
    let usage = prefs?.object(forKey: "AppleFnUsageType") == nil ? 2 : prefs?.integer(forKey: "AppleFnUsageType") ?? 0
    let actions = [1: "Change input source", 2: "Show Emoji & Symbols", 3: "Start Dictation"]
    guard let action = actions[usage] else { return [] }
    return [HotKeyConflict(severity: .system, message: "macOS uses fn for \(action) (Keyboard settings, \"Press fn key to\")")]
}

/// Looks the combo up in the symbolic hot key prefs, which store NSEvent modifier flags, not Carbon ones.
private func symbolicHotKeyName(_ combo: HotKeyCombo) -> String? {
    guard let prefs = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
        .dictionary(forKey: "AppleSymbolicHotKeys") as? [String: [String: Any]] else { return nil }
    var nsFlags = 0
    if combo.modifiers & cmdKey != 0 { nsFlags |= Int(NSEvent.ModifierFlags.command.rawValue) }
    if combo.modifiers & shiftKey != 0 { nsFlags |= Int(NSEvent.ModifierFlags.shift.rawValue) }
    if combo.modifiers & optionKey != 0 { nsFlags |= Int(NSEvent.ModifierFlags.option.rawValue) }
    if combo.modifiers & controlKey != 0 { nsFlags |= Int(NSEvent.ModifierFlags.control.rawValue) }
    for (id, entry) in prefs {
        guard let value = entry["value"] as? [String: Any], let params = value["parameters"] as? [Int], params.count == 3,
              params[1] == combo.keyCode, params[2] & 0x1E0000 == nsFlags,
              let name = Int(id).flatMap({ symbolicHotKeyNames[$0] }) else { continue }
        return name
    }
    return nil
}

/// Menu shortcuts in running apps. Vohyce's global hotkey would win, so that app loses the shortcut while Vohyce runs.
/// Needs Accessibility permission; without it this returns nothing.
func appMenuConflicts(_ combo: HotKeyCombo) async -> [HotKeyConflict] {
    guard AXIsProcessTrusted(), !combo.isModifierOnly else { return [] }
    let apps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
        .map { ($0.processIdentifier, $0.localizedName ?? "An app") }
    return await Task.detached(priority: .userInitiated) {
        apps.flatMap { pid, name in
            menuItemTitles(pid: pid, matching: combo).map {
                HotKeyConflict(severity: .appMenu,
                               message: "\(stripDirectionMarks(name)) uses \(combo.display) for \"\(stripDirectionMarks($0))\"")
            }
        }
    }.value
}

/// Some apps (WhatsApp) prefix names with invisible left-to-right marks.
private func stripDirectionMarks(_ s: String) -> String {
    s.filter { !["\u{200E}", "\u{200F}", "\u{202A}", "\u{202C}"].contains($0) }
}

private func menuItemTitles(pid: pid_t, matching combo: HotKeyCombo) -> [String] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)
    guard let menuBar: AXUIElement = axValue(app, kAXMenuBarAttribute) else { return [] }
    var titles: [String] = []
    // Menu bar > top-level menu > AXMenu > items, plus one level of submenus.
    func walk(_ element: AXUIElement, depth: Int) {
        guard depth < 5, let children: [AXUIElement] = axValue(element, kAXChildrenAttribute) else { return }
        for child in children {
            if menuItem(child, matches: combo), let title: String = axValue(child, kAXTitleAttribute) { titles.append(title) }
            walk(child, depth: depth + 1)
        }
    }
    walk(menuBar, depth: 0)
    return titles
}

private func menuItem(_ item: AXUIElement, matches combo: HotKeyCombo) -> Bool {
    let axMods: Int = axValue(item, kAXMenuItemCmdModifiersAttribute) ?? 0
    // AX encodes modifiers as: bit0 shift, bit1 option, bit2 control, bit3 "no command key".
    var mods = axMods & 8 == 0 ? cmdKey : 0
    if axMods & 1 != 0 { mods |= shiftKey }
    if axMods & 2 != 0 { mods |= optionKey }
    if axMods & 4 != 0 { mods |= controlKey }
    guard mods == combo.modifiers else { return false }
    if let code: Int = axValue(item, kAXMenuItemCmdVirtualKeyAttribute), code == combo.keyCode { return true }
    guard let char: String = axValue(item, kAXMenuItemCmdCharAttribute), let name = keyNames[combo.keyCode] else { return false }
    return char.lowercased() == name || (char == " " && combo.keyCode == kVK_Space)
}

func axValue<T>(_ element: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? T
}

// ── Carbon bridge ───────────────────────────────────────────────────────

/// Carbon's hot key API needs a C callback; this forwards it to a Swift closure.
/// Carbon is used because it needs no Accessibility permission, unlike a CGEvent tap.
final class HotKeyBridge {
    static let shared = HotKeyBridge()
    var handler: ((Bool) -> Void)?
    private var installed = false
    private var ref: EventHotKeyRef?

    /// Fires when a solo modifier turns out to be part of a chord after Vohyce already reacted to it.
    var chordHandler: (() -> Void)?

    func register(_ combo: HotKeyCombo) -> Bool {
        installIfNeeded()
        unregister()
        if combo.isModifierOnly {
            ModifierKeyMonitor.shared.start(keyCode: combo.keyCode)
            return true
        }
        let id = EventHotKeyID(signature: OSType(0x4355_4521), id: 1)
        return RegisterEventHotKey(UInt32(combo.keyCode), UInt32(combo.modifiers), id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        ModifierKeyMonitor.shared.stop()
    }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            HotKeyBridge.shared.handler?(pressed)
            return noErr
        }, 2, &types, nil, nil)
    }
}

// ── Solo modifier monitor ───────────────────────────────────────────────

/// Watches one modifier key (e.g. Right ⌃). Press and release map to hot key down and up, so tap-to-toggle
/// and hold-to-talk both work.
///
/// The tap listens to modifier changes only. Adding key presses would make macOS demand Input Monitoring,
/// so chords like ⌃C are spotted with the system-wide key-down counter instead, which needs no permission.
final class ModifierKeyMonitor {
    static let shared = ModifierKeyMonitor()

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var keyCode = 0
    private var held = false
    private var chorded = false
    private var emittedPress = false
    private var pendingPress: DispatchWorkItem?
    private var keyDownsAtPress: UInt32 = 0
    private var globalMonitor: Any?
    private var localMonitor: Any?

    var isRunning: Bool { tap != nil || globalMonitor != nil }

    func start(keyCode: Int) {
        self.keyCode = keyCode
        held = false
        if tap == nil { install() }
    }

    func stop() {
        pendingPress?.cancel()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        held = false
    }

    private func install() {
        // NSEvent's global monitor gets modifier changes without Input Monitoring; a CGEvent tap is created
        // without complaint but macOS silently withholds its events. The global monitor misses Vohyce's own
        // windows, hence the local one.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.flagsChanged(keyCode: Int(event.keyCode), flags: UInt64(event.modifierFlags.rawValue))
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.flagsChanged(keyCode: Int(event.keyCode), flags: UInt64(event.modifierFlags.rawValue))
            return event
        }
        vohyceLog("modifier key monitor running (NSEvent)")
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .flagsChanged:
            flagsChanged(keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags.rawValue)
        default:
            break
        }
    }

    private func flagsChanged(keyCode code: Int, flags: UInt64) {
        guard code == keyCode, let solo = soloModifiers[code] else {
            // Another modifier joined while ours is held, e.g. Right ⌃ + ⇧.
            if held { markChord() }
            return
        }
        let down = flags & solo.deviceMask != 0
        if down && !held { pressed() } else if !down && held { released() }
    }

    private func otherKeyPressedSincePress() -> Bool {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) != keyDownsAtPress
    }

    private func pressed() {
        held = true
        chorded = false
        emittedPress = false
        keyDownsAtPress = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.held, !self.chorded else { return }
            if self.otherKeyPressedSincePress() {
                self.markChord()
                return
            }
            self.emittedPress = true
            vohyceLog("solo modifier pressed")
            HotKeyBridge.shared.handler?(true)
        }
        pendingPress = item
        DispatchQueue.main.asyncAfter(deadline: .now() + soloModifierDelay, execute: item)
    }

    private func released() {
        held = false
        if otherKeyPressedSincePress() { markChord() }
        guard !chorded else { return }
        if emittedPress {
            HotKeyBridge.shared.handler?(false)
        } else {
            // A quick tap released before the delay: still a tap, so toggle.
            vohyceLog("solo modifier tapped")
            pendingPress?.cancel()
            HotKeyBridge.shared.handler?(true)
            HotKeyBridge.shared.handler?(false)
        }
        pendingPress = nil
    }

    private func markChord() {
        guard !chorded else { return }
        vohyceLog("solo modifier used in a shortcut, ignored")
        chorded = true
        pendingPress?.cancel()
        if emittedPress { HotKeyBridge.shared.chordHandler?() }
    }
}

private let modifierTapCallback: CGEventTapCallBack = { _, type, event, _ in
    ModifierKeyMonitor.shared.handle(type: type, event: event)
    return Unmanaged.passUnretained(event)
}

// ── Settings window ─────────────────────────────────────────────────────

@MainActor
final class SettingsModel: ObservableObject {
    enum RecorderState: Equatable { case idle, recording, testing, confirmed }

    @Published var combo: HotKeyCombo
    @Published var state: RecorderState = .idle
    @Published var heldModifiers = ""
    @Published var conflicts: [HotKeyConflict] = []
    @Published var notice = ""
    @Published var checking = false
    private var recordingMonitor: Any?
    /// The modifier currently held alone while recording; -1 once a second key joins it.
    var soloCandidate: Int?
    /// A combo waiting on "Use anyway" because macOS already uses it.
    @Published var pending: HotKeyCombo?

    /// Saves the combo and re-registers it. Returns false if Carbon refused it.
    var apply: (HotKeyCombo) -> Bool = { _ in false }
    var pause: () -> Void = {}
    var resume: () -> Void = {}

    init(combo: HotKeyCombo) { self.combo = combo }

    var axTrusted: Bool { AXIsProcessTrusted() }

    /// Records a modifier as the shortcut when it is pressed and released with nothing else in between.
    func modifierFlagsChanged(_ event: NSEvent) {
        let code = Int(event.keyCode)
        guard let solo = soloModifiers[code] else { return }
        let down = UInt64(event.modifierFlags.rawValue) & solo.deviceMask != 0
        if down {
            soloCandidate = soloCandidate == nil ? code : -1
        } else if soloCandidate == code {
            soloCandidate = nil
            captured(HotKeyCombo(keyCode: code, modifiers: 0))
        } else if event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty {
            soloCandidate = nil
        }
    }

    func startRecording() {
        pause()
        soloCandidate = nil
        state = .recording
        notice = ""
        conflicts = []
        pending = nil
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                self.modifierFlagsChanged(event)
                guard self.state == .recording else { return nil }
                let probe = HotKeyCombo(keyCode: kVK_Space, modifiers: carbonFlags(event))
                self.heldModifiers = String(probe.display.dropLast("Space".count))
                return nil
            }
            self.soloCandidate = -1
            if event.keyCode == UInt16(kVK_Escape) && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                self.cancelRecording()
                return nil
            }
            if let combo = HotKeyCombo(event: event) {
                self.captured(combo)
            } else {
                self.notice = "That key isn't supported"
            }
            return nil
        }
    }

    func cancelRecording() {
        guard state == .recording else { return }
        stopRecordingMonitor()
        state = .idle
        heldModifiers = ""
        resume()
    }

    func captured(_ candidate: HotKeyCombo) {
        stopRecordingMonitor()
        heldModifiers = ""
        state = .idle
        checking = true
        Task {
            let system = systemConflicts(candidate)
            let menus = await appMenuConflicts(candidate)
            checking = false
            let typing = candidate.firesWhileTyping
                ? [HotKeyConflict(severity: .typing,
                                  message: "\(candidate.display) on its own fires every time you type it, in every app")]
                : []
            conflicts = system + menus + typing
            if system.isEmpty { save(candidate) } else {
                pending = candidate
                resume()
            }
        }
    }

    func useAnyway() {
        guard let pending else { return }
        save(pending)
    }

    func resetToDefault() {
        stopRecordingMonitor()
        heldModifiers = ""
        if state == .recording { state = .idle }
        conflicts = []
        save(HotKeyCombo(config: Config().hotkey)!)
    }

    /// Other apps' global hotkeys can't be detected (macOS lets two apps register the same one),
    /// so the only real check is whether Vohyce receives the press.
    func hotKeyFired() -> Bool {
        guard state == .testing else { return false }
        state = .confirmed
        return true
    }

    private func save(_ candidate: HotKeyCombo) {
        pending = nil
        if apply(candidate) {
            combo = candidate
            state = .testing
            notice = ""
        } else {
            notice = "macOS refused \(candidate.display). Pick another."
            resume()
        }
    }

    private func stopRecordingMonitor() {
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
        recordingMonitor = nil
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Listen shortcut").font(.headline)
            HStack(spacing: 10) {
                ShortcutField(model: model)
                Button("Reset") { model.resetToDefault() }
            }
            Text("Tap it to start, tap again to send. Or hold it while you talk.")
                .font(.callout).foregroundStyle(.secondary)
            statusArea
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 440, height: 300, alignment: .topLeading)
    }

    @ViewBuilder private var statusArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.checking {
                Label("Checking for conflicts…", systemImage: "magnifyingglass").foregroundStyle(.secondary)
            }
            ForEach(model.conflicts) { conflict in
                Label(conflict.message, systemImage: conflict.severity == .system ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(conflict.severity == .system ? .orange : .secondary)
            }
            if let pending = model.pending {
                HStack {
                    Button("Use \(pending.display) anyway") { model.useAnyway() }
                    Text("or click the field to pick another").font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
            switch model.state {
            case .testing:
                Label("Saved. Press \(model.combo.display) once to check Vohyce receives it.", systemImage: "hand.tap")
                    .foregroundStyle(.blue)
                Text("If nothing happens, another app (Raycast, Alfred, ChatGPT...) has it.")
                    .font(.callout).foregroundStyle(.secondary)
            case .confirmed:
                Label("\(model.combo.display) works", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            default:
                EmptyView()
            }
            if !model.axTrusted && model.state != .recording {
                HStack(spacing: 4) {
                    Text("Allow Accessibility to also check other apps' menu shortcuts.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Allow…") {
                        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                        AXIsProcessTrustedWithOptions(options)
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }
}

/// Click to record, then press the combo. Esc cancels.
struct ShortcutField: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Button(action: toggle) {
            Text(label)
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .foregroundStyle(model.state == .recording ? .secondary : .primary)
                .frame(width: 220, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(model.state == .recording ? Color.accentColor : Color.secondary.opacity(0.3),
                                  lineWidth: model.state == .recording ? 2 : 1))
        }
        .buttonStyle(.plain)
        // Only a click should start recording; a focused button would also fire on Space or Return.
        .focusable(false)
        .onDisappear {
            model.cancelRecording()
        }
    }

    private var label: String {
        guard model.state == .recording else { return model.combo.display }
        return model.heldModifiers.isEmpty ? "Press a key or shortcut…" : model.heldModifiers + "…"
    }

    private func toggle() {
        if model.state == .recording {
            model.cancelRecording()
            return
        }
        model.startRecording()
    }
}

private func carbonFlags(_ event: NSEvent) -> Int {
    let flags = event.modifierFlags
    return (flags.contains(.command) ? cmdKey : 0) | (flags.contains(.shift) ? shiftKey : 0)
        | (flags.contains(.option) ? optionKey : 0) | (flags.contains(.control) ? controlKey : 0)
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show(model: SettingsModel) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Vohyce Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(model: model))
            window.center()
            self.window = window
        }
        // Vohyce is a menu-bar app with no Dock icon; it must activate or the window opens behind everything.
        model.cancelRecording()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
