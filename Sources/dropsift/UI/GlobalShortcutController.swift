import AppKit
@preconcurrency import ApplicationServices
import Carbon
import Combine

/// Carbon registers only the chosen key combinations. Only the optional
/// double-Command gesture observes key events, and it never stores their text.
@MainActor
final class GlobalShortcutController: ObservableObject {
    @Published private(set) var preferences: DictationShortcutPreferences
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var error: String?
    @Published private(set) var isCapturingShortcut = false
    var onDictationPressed: (() -> Void)?
    var onDictationReleased: (() -> Void)?
    var onShowApp: (() -> Void)?

    private var hotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var gesture = DoubleCommandGesture()
    private var press = ShortcutPressState()
    private var running = false
    private let defaults: UserDefaults
    private static let signature: OSType = 0x52514443 // RQDC

    init(preferences: DictationShortcutPreferences? = nil, defaults: UserDefaults = .standard) {
        self.preferences = preferences ?? .load(from: defaults)
        self.defaults = defaults
    }

    var needsAccessibility: Bool {
        (preferences.showAppEnabled && preferences.showApp.kind == .doubleCommand)
            || (preferences.dictationEnabled && preferences.dictation.kind == .doubleCommand)
    }

    func start() {
        guard !running else { return }
        running = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshPermission() } })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.releaseHeldShortcut() }
            })
        }
        refreshPermission()
        register()
    }

    func stop() {
        running = false
        unregister()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
    }

    func set(_ value: DictationShortcutPreferences) {
        guard let problem = value.validationError else {
            do {
                try value.save(to: defaults)
                unregister() // Release a held microphone before changing its shortcut.
                preferences = value
                error = nil
                if running { register() }
            } catch { self.error = "Couldn’t save shortcuts: \(error.localizedDescription)" }
            return
        }
        error = problem
    }

    func setCapturingShortcut(_ capturing: Bool) {
        guard isCapturingShortcut != capturing else { return }
        isCapturingShortcut = capturing
        capturing ? unregister() : register()
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermission()
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )!)
    }

    func refreshPermission() {
        let granted = AXIsProcessTrusted()
        guard accessibilityGranted != granted else { return }
        accessibilityGranted = granted
        if running { unregister(); register() }
    }

    private func register() {
        guard running, !isCapturingShortcut, handler == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                Unmanaged<GlobalShortcutController>.fromOpaque(context).takeUnretainedValue().receive(event)
            }
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { error = "Couldn’t register keyboard shortcuts (\(result))."; return }
        error = nil
        if preferences.dictationEnabled { registerKey(preferences.dictation, id: 1) }
        if preferences.showAppEnabled { registerKey(preferences.showApp, id: 2) }
        guard needsAccessibility, accessibilityGranted else { return }
        let gestureEvents: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: gestureEvents) {
            [weak self] event in MainActor.assumeIsolated { self?.observe(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: gestureEvents) {
            [weak self] event in MainActor.assumeIsolated { self?.observe(event) }; return event
        }
    }

    private func registerKey(_ shortcut: GlobalShortcut, id: UInt32) {
        guard shortcut.kind == .keyCombination else { return }
        var ref: EventHotKeyRef?
        var modifiers: UInt32 = 0
        if shortcut.modifiers.contains(.command) { modifiers |= UInt32(cmdKey) }
        if shortcut.modifiers.contains(.option) { modifiers |= UInt32(optionKey) }
        if shortcut.modifiers.contains(.control) { modifiers |= UInt32(controlKey) }
        if shortcut.modifiers.contains(.shift) { modifiers |= UInt32(shiftKey) }
        let result = RegisterEventHotKey(shortcut.keyCode, modifiers,
            EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), 0, &ref)
        if result == noErr, let ref { hotkeys.append(ref) }
        else { error = "\(shortcut.label) is unavailable (\(result)). Choose a different shortcut." }
    }

    private func unregister() {
        releaseHeldShortcut()
        for hotkey in hotkeys { UnregisterEventHotKey(hotkey) }
        hotkeys.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func receive(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
            id.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
        let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        gesture.reset() // A real key combination is never a modifier-only tap.
        if id.id == 1 {
            if down, press.press() { onDictationPressed?() }
            else if !down, press.release(), preferences.mode == .hold { onDictationReleased?() }
        } else if id.id == 2, down { onShowApp?() }
        return noErr
    }

    private func observe(_ event: NSEvent) {
        if event.type != .flagsChanged { gesture.reset(); return }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        guard gesture.flagsChanged(keyCode: event.keyCode, commandDown: flags.contains(.command),
            otherModifiers: !flags.subtracting(.command).isEmpty, at: event.timestamp) else { return }
        if preferences.dictationEnabled && preferences.dictation.kind == .doubleCommand { onDictationPressed?() }
        else if preferences.showAppEnabled && preferences.showApp.kind == .doubleCommand { onShowApp?() }
    }

    private func releaseHeldShortcut() {
        gesture.reset()
        if press.release(), preferences.mode == .hold { onDictationReleased?() }
    }
}
