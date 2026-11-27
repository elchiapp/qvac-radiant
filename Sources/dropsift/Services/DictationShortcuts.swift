import Foundation

struct ShortcutModifiers: OptionSet, Codable, Equatable, Sendable {
    let rawValue: UInt32
    static let control = Self(rawValue: 1 << 0)
    static let option = Self(rawValue: 1 << 1)
    static let shift = Self(rawValue: 1 << 2)
    static let command = Self(rawValue: 1 << 3)

    var label: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "")
            + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
    }
}

struct GlobalShortcut: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case keyCombination, doubleCommand
        var id: String { rawValue }
        var title: String { self == .doubleCommand ? "Double-tap Command" : "Key combination" }
    }

    var kind: Kind = .keyCombination
    var keyCode: UInt32 = 49 // Physical Space key. Do not claim macOS's ⌥⌘D Dock shortcut.
    var modifiers: ShortcutModifiers = [.control, .shift]
    var keyLabel = "Space"

    static let dictation = Self(kind: .doubleCommand)
    static let showApp = Self()
    var label: String { kind == .doubleCommand ? "⌘ twice" : modifiers.label + keyLabel }
    var isValid: Bool {
        kind == .doubleCommand || (
            keyCode <= 127 && ![54, 55, 56, 57, 58, 59, 60, 61, 62, 63].contains(keyCode)
                && !modifiers.intersection([.control, .option, .command]).isEmpty
                && modifiers.subtracting([.control, .option, .shift, .command]).isEmpty
                && !keyLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    func matches(_ other: Self) -> Bool {
        kind == other.kind && (kind == .doubleCommand
            || (keyCode == other.keyCode && modifiers == other.modifiers))
    }
}

struct DictationShortcutPreferences: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case toggle, hold
        var id: String { rawValue }
        var title: String { self == .hold ? "Hold to talk" : "Press to start / stop" }
    }
    static let key = "dropsift.dictation.shortcuts.v1"
    var dictationEnabled = true
    var dictation = GlobalShortcut.dictation
    var mode: Mode = .toggle
    var showAppEnabled = true
    var showApp = GlobalShortcut.showApp

    var validationError: String? {
        if !dictation.isValid || !showApp.isValid {
            return "Choose a key with Command, Option, or Control."
        }
        if dictationEnabled && mode == .hold && dictation.kind == .doubleCommand {
            return "Double-tap Command uses press-to-start / stop. Choose a key combination for hold-to-talk."
        }
        if dictationEnabled && showAppEnabled && dictation.matches(showApp) {
            return "Dictation and Open app must use different shortcuts."
        }
        return nil
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.validationError == nil else { return Self() }
        // Move the old untouched defaults to the new gesture. A deliberately
        // customized binding is never replaced by an upgrade.
        if value == legacyDefaults { return Self() }
        return value
    }

    static var legacyDefaults: Self {
        var value = Self()
        value.dictation = GlobalShortcut()
        value.showApp = GlobalShortcut(kind: .doubleCommand)
        return value
    }

    func save(to defaults: UserDefaults = .standard) throws {
        try defaults.set(JSONEncoder().encode(self), forKey: Self.key)
    }
}

struct DictationOutputPreferences: Codable, Equatable, Sendable {
    static let key = "dropsift.dictation.outputs.v1"
    var saveToTimeline = true
    var insertIntoFocusedField = false
    var copyToClipboard = true

    var isValid: Bool { saveToTimeline || insertIntoFocusedField || copyToClipboard }
    var summary: String {
        [saveToTimeline ? "Timeline" : nil,
         insertIntoFocusedField ? "original text field" : nil,
         copyToClipboard ? "clipboard" : nil].compactMap { $0 }.joined(separator: " + ")
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return Self() }
        return value
    }

    func save(to defaults: UserDefaults = .standard) throws {
        try defaults.set(JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// Pure event logic. No timers, keyboard text retention, or OS permission calls.
struct ShortcutPressState {
    private(set) var isPressed = false

    mutating func press() -> Bool {
        guard !isPressed else { return false }
        isPressed = true
        return true
    }

    mutating func release() -> Bool {
        let wasPressed = isPressed
        isPressed = false
        return wasPressed
    }
}

struct DoubleCommandGesture {
    private var downAt: TimeInterval?
    private var firstUpAt: TimeInterval?
    private var side: UInt16?
    private var lastTriggeredAt: TimeInterval?

    mutating func reset() { downAt = nil; firstUpAt = nil; side = nil }

    /// Only two brief, clean taps count. Cmd+C, Cmd+Tab, mixed modifiers,
    /// a held Command key, and simultaneous left/right Command do not count.
    mutating func flagsChanged(
        keyCode: UInt16, commandDown: Bool, otherModifiers: Bool, at time: TimeInterval
    ) -> Bool {
        // Four taps must not start and immediately stop a capture. Require a
        // short pause before recognizing the next intentional double tap.
        if let lastTriggeredAt, time - lastTriggeredAt < 0.65 {
            reset()
            return false
        }
        guard [54, 55].contains(keyCode), !otherModifiers else {
            reset()
            return false
        }
        if commandDown {
            guard downAt == nil else { reset(); return false }
            if let side, side != keyCode { reset() }
            if let firstUpAt, time - firstUpAt > 0.35 { reset() }
            side = keyCode
            downAt = time
            return false
        }
        guard let downAt, side == keyCode, time >= downAt, time - downAt <= 0.3 else {
            reset()
            return false
        }
        self.downAt = nil
        if let firstUpAt, time >= firstUpAt, time - firstUpAt <= 0.65 {
            reset()
            lastTriggeredAt = time
            return true
        }
        firstUpAt = time
        return false
    }
}
