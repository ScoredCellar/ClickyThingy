//
//  ComputerControlDriver.swift
//  leanring-buddy
//
//  Low-level helpers that let Clicky act on the user's Mac: clicking,
//  typing, pressing shortcuts, scrolling, pasting text into the focused
//  app, and reading what text is selected. Everything goes through
//  CGEvent / Accessibility, so it needs the Accessibility permission the
//  app already asks for during setup.
//
//  Coordinates passed in are global AppKit coordinates (bottom-left origin
//  of the primary display); they're converted to Quartz coordinates
//  (top-left origin) before posting events.
//

import AppKit
import ApplicationServices

enum ComputerControlDriver {

    // MARK: - Coordinates

    static func convertAppKitGlobalPointToQuartzPoint(_ appKitGlobalPoint: CGPoint) -> CGPoint {
        // NSScreen.screens.first is the primary display (the one with the menu bar),
        // whose top edge is y = 0 in Quartz space.
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: appKitGlobalPoint.x, y: primaryScreenHeight - appKitGlobalPoint.y)
    }

    // MARK: - Mouse

    enum MouseButtonChoice: String {
        case left
        case right
    }

    static func moveMouse(toAppKitGlobalPoint appKitGlobalPoint: CGPoint) {
        let quartzPoint = convertAppKitGlobalPointToQuartzPoint(appKitGlobalPoint)
        let eventSource = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: quartzPoint, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    static func click(atAppKitGlobalPoint appKitGlobalPoint: CGPoint, mouseButton: MouseButtonChoice = .left, clickCount: Int = 1) {
        let quartzPoint = convertAppKitGlobalPointToQuartzPoint(appKitGlobalPoint)
        let eventSource = CGEventSource(stateID: .hidSystemState)
        let quartzMouseButton: CGMouseButton = mouseButton == .right ? .right : .left
        let mouseDownType: CGEventType = mouseButton == .right ? .rightMouseDown : .leftMouseDown
        let mouseUpType: CGEventType = mouseButton == .right ? .rightMouseUp : .leftMouseUp

        // Move first so hover states and tooltips settle like a real click.
        CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: quartzPoint, mouseButton: quartzMouseButton)?
            .post(tap: .cghidEventTap)
        usleep(30_000)

        let effectiveClickCount = max(1, min(clickCount, 3))
        for clickIndex in 1...effectiveClickCount {
            let mouseDownEvent = CGEvent(mouseEventSource: eventSource, mouseType: mouseDownType, mouseCursorPosition: quartzPoint, mouseButton: quartzMouseButton)
            let mouseUpEvent = CGEvent(mouseEventSource: eventSource, mouseType: mouseUpType, mouseCursorPosition: quartzPoint, mouseButton: quartzMouseButton)
            mouseDownEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            mouseUpEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            mouseDownEvent?.post(tap: .cghidEventTap)
            usleep(15_000)
            mouseUpEvent?.post(tap: .cghidEventTap)
            usleep(40_000)
        }
    }

    static func drag(fromAppKitGlobalPoint startPoint: CGPoint, toAppKitGlobalPoint endPoint: CGPoint) {
        let quartzStartPoint = convertAppKitGlobalPointToQuartzPoint(startPoint)
        let quartzEndPoint = convertAppKitGlobalPointToQuartzPoint(endPoint)
        let eventSource = CGEventSource(stateID: .hidSystemState)

        CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: quartzStartPoint, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        let dragStepCount = 20
        for dragStepIndex in 1...dragStepCount {
            let progress = CGFloat(dragStepIndex) / CGFloat(dragStepCount)
            let intermediatePoint = CGPoint(
                x: quartzStartPoint.x + (quartzEndPoint.x - quartzStartPoint.x) * progress,
                y: quartzStartPoint.y + (quartzEndPoint.y - quartzStartPoint.y) * progress
            )
            CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: intermediatePoint, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(12_000)
        }
        CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: quartzEndPoint, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    /// Positive deltaY scrolls content up (like moving a wheel away from you).
    static func scroll(atAppKitGlobalPoint appKitGlobalPoint: CGPoint, deltaX: Int, deltaY: Int) {
        moveMouse(toAppKitGlobalPoint: appKitGlobalPoint)
        usleep(20_000)
        let eventSource = CGEventSource(stateID: .hidSystemState)
        CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .line,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        )?.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard

    /// Types text by sending Unicode keyboard events, without touching the clipboard.
    static func typeText(_ textToType: String) {
        let eventSource = CGEventSource(stateID: .hidSystemState)
        let textLines = textToType.components(separatedBy: "\n")

        for (lineIndex, textLine) in textLines.enumerated() {
            let utf16CodeUnits = Array(textLine.utf16)
            var chunkStartIndex = 0
            // CGEvent carries at most ~20 UTF-16 units per event reliably.
            while chunkStartIndex < utf16CodeUnits.count {
                let chunkEndIndex = min(chunkStartIndex + 16, utf16CodeUnits.count)
                var chunkCodeUnits = Array(utf16CodeUnits[chunkStartIndex..<chunkEndIndex])
                let keyDownEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true)
                let keyUpEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false)
                keyDownEvent?.keyboardSetUnicodeString(stringLength: chunkCodeUnits.count, unicodeString: &chunkCodeUnits)
                keyUpEvent?.keyboardSetUnicodeString(stringLength: chunkCodeUnits.count, unicodeString: &chunkCodeUnits)
                keyDownEvent?.post(tap: .cghidEventTap)
                keyUpEvent?.post(tap: .cghidEventTap)
                usleep(8_000)
                chunkStartIndex = chunkEndIndex
            }

            if lineIndex < textLines.count - 1 {
                _ = pressKeyCombination("return")
            }
        }
    }

    private static let virtualKeyCodesByName: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]

    /// Presses a shortcut written like "cmd+shift+t", "ctrl+a", "enter" or "down".
    /// Returns false if a key name wasn't recognized.
    @discardableResult
    static func pressKeyCombination(_ keyCombinationDescription: String) -> Bool {
        let keyNames = keyCombinationDescription
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)
        guard let mainKeyName = keyNames.last,
              let mainVirtualKeyCode = virtualKeyCodesByName[mainKeyName] else {
            print("⚠️ ComputerControl: unknown key in \"\(keyCombinationDescription)\"")
            return false
        }

        var modifierFlags: CGEventFlags = []
        for modifierName in keyNames.dropLast() {
            switch modifierName {
            case "cmd", "command", "⌘": modifierFlags.insert(.maskCommand)
            case "shift", "⇧": modifierFlags.insert(.maskShift)
            case "opt", "option", "alt", "⌥": modifierFlags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": modifierFlags.insert(.maskControl)
            case "fn", "function": modifierFlags.insert(.maskSecondaryFn)
            default:
                print("⚠️ ComputerControl: unknown modifier \"\(modifierName)\"")
                return false
            }
        }

        let eventSource = CGEventSource(stateID: .hidSystemState)
        let keyDownEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: mainVirtualKeyCode, keyDown: true)
        let keyUpEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: mainVirtualKeyCode, keyDown: false)
        keyDownEvent?.flags = modifierFlags
        keyUpEvent?.flags = modifierFlags
        keyDownEvent?.post(tap: .cghidEventTap)
        usleep(12_000)
        keyUpEvent?.post(tap: .cghidEventTap)
        return true
    }

    // MARK: - Clipboard Paste

    /// Inserts text into whatever field has keyboard focus by pasting it, then
    /// restores the user's clipboard. Pasting is far more reliable than
    /// synthetic typing for long text, emoji and non-Latin keyboard layouts.
    static func pasteTextIntoFocusedApp(_ textToPaste: String) async {
        let generalPasteboard = NSPasteboard.general

        // Snapshot every representation of every item so nothing on the clipboard is lost.
        var savedPasteboardItems: [[NSPasteboard.PasteboardType: Data]] = []
        for pasteboardItem in generalPasteboard.pasteboardItems ?? [] {
            var savedRepresentations: [NSPasteboard.PasteboardType: Data] = [:]
            for pasteboardType in pasteboardItem.types {
                if let representationData = pasteboardItem.data(forType: pasteboardType) {
                    savedRepresentations[pasteboardType] = representationData
                }
            }
            savedPasteboardItems.append(savedRepresentations)
        }

        generalPasteboard.clearContents()
        generalPasteboard.setString(textToPaste, forType: .string)

        pressKeyCombination("cmd+v")

        // Give the target app time to read the clipboard before restoring it.
        try? await Task.sleep(nanoseconds: 450_000_000)

        generalPasteboard.clearContents()
        let restoredPasteboardItems: [NSPasteboardItem] = savedPasteboardItems.map { savedRepresentations in
            let restoredItem = NSPasteboardItem()
            for (pasteboardType, representationData) in savedRepresentations {
                restoredItem.setData(representationData, forType: pasteboardType)
            }
            return restoredItem
        }
        if !restoredPasteboardItems.isEmpty {
            generalPasteboard.writeObjects(restoredPasteboardItems)
        }
    }
}

// MARK: - Focused App Context

/// What the user is looking at in the frontmost app, read via Accessibility.
struct FocusedApplicationContext {
    let applicationName: String?
    let applicationBundleIdentifier: String?
    let focusedWindowTitle: String?
    let selectedText: String?
    let isEditableTextFieldFocused: Bool

    /// A few lines for the system prompt so the model knows where the user is.
    var promptDescription: String {
        var descriptionLines: [String] = []
        if let applicationName {
            descriptionLines.append("frontmost app: \(applicationName)")
        }
        if let focusedWindowTitle, !focusedWindowTitle.isEmpty {
            descriptionLines.append("focused window title: \(focusedWindowTitle)")
        }
        if isEditableTextFieldFocused {
            descriptionLines.append("a text field has keyboard focus, so [TYPE] would insert text there")
        }
        if let selectedText, !selectedText.isEmpty {
            descriptionLines.append("the user currently has this text selected (use [REPLACE_SELECTION] to rewrite it in place):\n\"\"\"\n\(selectedText)\n\"\"\"")
        }
        return descriptionLines.joined(separator: "\n")
    }
}

enum FocusedApplicationContextReader {
    private static let editableTextRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    static func readCurrentContext() -> FocusedApplicationContext {
        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        let systemWideElement = AXUIElementCreateSystemWide()
        // This runs on the hotkey press, so never let a slow or hung app stall
        // Clicky for the default six-second Accessibility timeout.
        AXUIElementSetMessagingTimeout(systemWideElement, 0.3)

        var focusedWindowTitle: String?
        if let frontmostApplication {
            let applicationElement = AXUIElementCreateApplication(frontmostApplication.processIdentifier)
            AXUIElementSetMessagingTimeout(applicationElement, 0.3)
            if let focusedWindowElement = copyElementAttribute(applicationElement, attributeName: kAXFocusedWindowAttribute as String) {
                focusedWindowTitle = copyStringAttribute(focusedWindowElement, attributeName: kAXTitleAttribute as String)
            }
        }

        var selectedText: String?
        var isEditableTextFieldFocused = false
        if let focusedElement = copyElementAttribute(systemWideElement, attributeName: kAXFocusedUIElementAttribute as String) {
            if let focusedElementSelectedText = copyStringAttribute(focusedElement, attributeName: kAXSelectedTextAttribute as String) {
                let trimmedSelectedText = focusedElementSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedSelectedText.isEmpty {
                    selectedText = String(trimmedSelectedText.prefix(6000))
                }
            }
            if let focusedElementRole = copyStringAttribute(focusedElement, attributeName: kAXRoleAttribute as String) {
                isEditableTextFieldFocused = editableTextRoles.contains(focusedElementRole)
            }
            if !isEditableTextFieldFocused {
                var isValueSettable: DarwinBoolean = false
                if AXUIElementIsAttributeSettable(focusedElement, kAXValueAttribute as CFString, &isValueSettable) == .success {
                    isEditableTextFieldFocused = isValueSettable.boolValue
                }
            }
        }

        return FocusedApplicationContext(
            applicationName: frontmostApplication?.localizedName,
            applicationBundleIdentifier: frontmostApplication?.bundleIdentifier,
            focusedWindowTitle: focusedWindowTitle,
            selectedText: selectedText,
            isEditableTextFieldFocused: isEditableTextFieldFocused
        )
    }

    private static func copyElementAttribute(_ element: AXUIElement, attributeName: String) -> AXUIElement? {
        var attributeValue: CFTypeRef?
        let copyResult = AXUIElementCopyAttributeValue(element, attributeName as CFString, &attributeValue)
        guard copyResult == .success, let attributeValue else { return nil }
        guard CFGetTypeID(attributeValue) == AXUIElementGetTypeID() else { return nil }
        return (attributeValue as! AXUIElement)
    }

    private static func copyStringAttribute(_ element: AXUIElement, attributeName: String) -> String? {
        var attributeValue: CFTypeRef?
        let copyResult = AXUIElementCopyAttributeValue(element, attributeName as CFString, &attributeValue)
        guard copyResult == .success else { return nil }
        return attributeValue as? String
    }
}

// MARK: - Approval Prompts

enum UserApprovalDecision {
    case allowOnce
    case alwaysAllow
    case notNow
}

/// Native "Allow once / Always allow / Not now" prompt shown before Clicky
/// does anything with side effects (clicking for you, running a shell
/// command, letting an agent drive the computer).
enum UserApprovalPrompt {
    static func requestDecision(title: String, detail: String) -> UserApprovalDecision {
        let previouslyFrontmostApplication = NSWorkspace.shared.frontmostApplication

        NSApp.activate()
        let approvalAlert = NSAlert()
        approvalAlert.messageText = title
        approvalAlert.informativeText = detail
        approvalAlert.alertStyle = .warning
        approvalAlert.addButton(withTitle: "Allow once")
        approvalAlert.addButton(withTitle: "Always allow")
        approvalAlert.addButton(withTitle: "Not now")
        let alertResponse = approvalAlert.runModal()

        // Hand focus back to whatever the user was working in.
        if let previouslyFrontmostApplication,
           previouslyFrontmostApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
            previouslyFrontmostApplication.activate()
        }

        switch alertResponse {
        case .alertFirstButtonReturn:
            return .allowOnce
        case .alertSecondButtonReturn:
            return .alwaysAllow
        default:
            return .notNow
        }
    }

    /// Applies a settings policy, prompting only when the policy says to ask.
    /// `persistAlwaysAllow` is called when the user picks "Always allow".
    static func isActionApproved(
        policy: ToolApprovalPolicy,
        title: String,
        detail: String,
        persistAlwaysAllow: () -> Void
    ) -> Bool {
        switch policy {
        case .alwaysAllow:
            return true
        case .neverAllow:
            return false
        case .askEveryTime:
            switch requestDecision(title: title, detail: detail) {
            case .allowOnce:
                return true
            case .alwaysAllow:
                persistAlwaysAllow()
                return true
            case .notNow:
                return false
            }
        }
    }
}
