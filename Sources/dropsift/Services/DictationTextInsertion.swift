import AppKit
@preconcurrency import ApplicationServices

enum DictationInsertionError: LocalizedError {
    case permission, noEditableTarget, secureField, unsupported, targetChanged, insertionFailed

    var errorDescription: String? {
        switch self {
        case .permission: "Allow Accessibility access in Dictation settings to insert into another app."
        case .noEditableTarget: "Focus an editable text field in another app before starting dictation."
        case .secureField: "Dictation does not insert into password fields. Choose a regular text field."
        case .unsupported: "This text field does not support safe text insertion. Use Copy last transcript."
        case .targetChanged: "The original text field or its selection changed. Nothing was inserted. Use Copy last transcript."
        case .insertionFailed: "The text field rejected insertion. Use Copy last transcript."
        }
    }
}

/// In-memory target only. Never persist field contents, simulate paste, activate
/// another application, or rewrite an entire field to deliver a dictation.
@MainActor
struct DictationInsertionTarget {
    let insert: @MainActor (String) throws -> Void

    static func capture() throws -> Self {
        guard AXIsProcessTrusted() else { throw DictationInsertionError.permission }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.4)
        guard let app = element(system, kAXFocusedApplicationAttribute),
              let focused = element(app, kAXFocusedUIElementAttribute) else {
            throw DictationInsertionError.noEditableTarget
        }
        AXUIElementSetMessagingTimeout(app, 0.4)
        AXUIElementSetMessagingTimeout(focused, 0.4)
        var pid: pid_t = 0
        guard AXUIElementGetPid(app, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier else { throw DictationInsertionError.noEditableTarget }
        if string(focused, kAXSubroleAttribute) == kAXSecureTextFieldSubrole {
            throw DictationInsertionError.secureField
        }
        let role = string(focused, kAXRoleAttribute)
        guard role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole else {
            throw DictationInsertionError.noEditableTarget
        }
        var selectedTextSettable: DarwinBoolean = false
        var selectionSettable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &selectedTextSettable) == .success,
              selectedTextSettable.boolValue,
              AXUIElementIsAttributeSettable(focused, kAXSelectedTextRangeAttribute as CFString, &selectionSettable) == .success,
              selectionSettable.boolValue,
              let originalText = string(focused, kAXValueAttribute), let originalRange = range(focused),
              DictationInsertionPolicy.isValid(range: originalRange, text: originalText) else {
            throw DictationInsertionError.unsupported
        }

        return Self { text in
            guard AXIsProcessTrusted() else { throw DictationInsertionError.permission }
            guard let currentApp = element(system, kAXFocusedApplicationAttribute), CFEqual(app, currentApp),
                  let currentField = element(app, kAXFocusedUIElementAttribute), CFEqual(focused, currentField),
                  let currentText = string(focused, kAXValueAttribute), let currentRange = range(focused),
                  DictationInsertionPolicy.canInsert(originalText: originalText, originalRange: originalRange,
                      currentText: currentText, currentRange: currentRange) else {
                throw DictationInsertionError.targetChanged
            }
            // A selection is preserved, not replaced: place the caret after it.
            var insertionRange = CFRange(location: originalRange.location + originalRange.length, length: 0)
            guard let value = AXValueCreate(.cfRange, &insertionRange),
                  AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, value) == .success else {
                throw DictationInsertionError.insertionFailed
            }
            // Revalidate focus/value/range immediately before the one narrow
            // write. Never fall back to Cmd+V or replacing AXValue.
            guard let finalApp = element(system, kAXFocusedApplicationAttribute), CFEqual(app, finalApp),
                  let finalField = element(app, kAXFocusedUIElementAttribute), CFEqual(focused, finalField),
                  string(focused, kAXValueAttribute) == originalText,
                  let finalRange = range(focused), finalRange.location == insertionRange.location, finalRange.length == 0 else {
                throw DictationInsertionError.targetChanged
            }
            let insertion = DictationInsertionPolicy.textForInsertion(text, originalText: originalText, range: originalRange)
            guard AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, insertion as CFString) == .success else {
                throw DictationInsertionError.insertionFailed
            }
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    private static func element(_ source: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(source, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
    private static func string(_ source: AXUIElement, _ name: String) -> String? { attribute(source, name) as? String }
    private static func range(_ source: AXUIElement) -> CFRange? {
        guard let value = attribute(source, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let ax = unsafeBitCast(value, to: AXValue.self)
        var result = CFRange()
        guard AXValueGetType(ax) == .cfRange, AXValueGetValue(ax, .cfRange, &result) else { return nil }
        return result
    }
}

enum DictationInsertionPolicy {
    static func isValid(range: CFRange, text: String) -> Bool {
        let units = text.utf16
        guard range.location >= 0, range.length >= 0, range.location <= units.count,
              range.length <= units.count - range.location else { return false }
        func splitsSurrogate(at offset: Int) -> Bool {
            guard offset > 0, offset < units.count else { return false }
            let index = units.index(units.startIndex, offsetBy: offset)
            let previous = units[units.index(before: index)], next = units[index]
            return (0xD800...0xDBFF).contains(previous) && (0xDC00...0xDFFF).contains(next)
        }
        return !splitsSurrogate(at: range.location) && !splitsSurrogate(at: range.location + range.length)
    }

    static func canInsert(originalText: String, originalRange: CFRange, currentText: String, currentRange: CFRange) -> Bool {
        isValid(range: originalRange, text: originalText)
            && originalText == currentText && originalRange.location == currentRange.location
            && originalRange.length == currentRange.length
    }

    static func textForInsertion(_ text: String, originalText: String, range: CFRange) -> String {
        guard isValid(range: range, text: originalText) else { return text }
        let point = range.location + range.length
        let source = originalText as NSString
        let before = source.substring(to: point).last
        let after = source.substring(from: point).first
        func word(_ character: Character?) -> Bool {
            guard let character else { return false }
            // Han/kana do not use spaces to separate ordinary words.
            let unspaced = character.unicodeScalars.contains { scalar in
                (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value)
                    || (0xF900...0xFAFF).contains(scalar.value) || (0x20000...0x323AF).contains(scalar.value)
            }
            return !unspaced && (character.isLetter || character.isNumber)
        }
        let prefix = word(before) && word(text.first) ? " " : ""
        let suffix = word(after) && word(text.last) ? " " : ""
        return prefix + text + suffix
    }
}
