//
//  ClickyHotkeys.swift
//  leanring-buddy
//
//  Pure hotkey recognition logic, separated from the CGEvent tap so it can
//  be reasoned about (and tested) without AppKit. The global event tap in
//  GlobalPushToTalkShortcutMonitor feeds raw modifier flags and key codes
//  in, and this recognizer turns them into Clicky actions:
//
//    • push-to-talk chord held   → talk to Clicky (default ctrl + option)
//    • dictation chord held      → dictate into the focused app (default fn + ctrl)
//    • modifier double-tap       → open the "type a question" box (default double-tap control)
//    • escape                    → stop walkthroughs / computer control
//

import Foundation

/// Raw CGEventFlags bit masks. Kept as plain numbers so this file only needs Foundation.
nonisolated enum ModifierFlagMasks {
    static let shift: UInt64 = 0x0002_0000
    static let control: UInt64 = 0x0004_0000
    static let option: UInt64 = 0x0008_0000
    static let command: UInt64 = 0x0010_0000
    static let function: UInt64 = 0x0080_0000

    /// Only these modifiers participate in Clicky's hotkeys. Caps Lock and
    /// device-specific bits are ignored so Caps Lock never breaks a shortcut.
    static let relevantModifiers: UInt64 = shift | control | option | command | function
}

/// A set of modifier keys held together (no regular key), like ctrl + option.
nonisolated enum ModifierChordOption: String, CaseIterable, Identifiable, Codable {
    case off
    case controlOption
    case optionCommand
    case controlCommand
    case shiftControl
    case shiftOption
    case functionControl
    case functionOption
    case functionShift

    var id: String { rawValue }

    var displayText: String {
        switch self {
        case .off: return "off"
        case .controlOption: return "ctrl + option"
        case .optionCommand: return "option + cmd"
        case .controlCommand: return "ctrl + cmd"
        case .shiftControl: return "shift + ctrl"
        case .shiftOption: return "shift + option"
        case .functionControl: return "fn + ctrl"
        case .functionOption: return "fn + option"
        case .functionShift: return "fn + shift"
        }
    }

    var keyCapsuleLabels: [String] {
        displayText.components(separatedBy: " + ")
    }

    var requiredModifierFlags: UInt64 {
        switch self {
        case .off: return 0
        case .controlOption: return ModifierFlagMasks.control | ModifierFlagMasks.option
        case .optionCommand: return ModifierFlagMasks.option | ModifierFlagMasks.command
        case .controlCommand: return ModifierFlagMasks.control | ModifierFlagMasks.command
        case .shiftControl: return ModifierFlagMasks.shift | ModifierFlagMasks.control
        case .shiftOption: return ModifierFlagMasks.shift | ModifierFlagMasks.option
        case .functionControl: return ModifierFlagMasks.function | ModifierFlagMasks.control
        case .functionOption: return ModifierFlagMasks.function | ModifierFlagMasks.option
        case .functionShift: return ModifierFlagMasks.function | ModifierFlagMasks.shift
        }
    }
}

/// Which modifier, tapped twice quickly on its own, opens the text box.
nonisolated enum DoubleTapTriggerOption: String, CaseIterable, Identifiable, Codable {
    case off
    case doubleTapControl
    case doubleTapOption
    case doubleTapCommand
    case doubleTapShift

    var id: String { rawValue }

    var displayText: String {
        switch self {
        case .off: return "off"
        case .doubleTapControl: return "double-tap control"
        case .doubleTapOption: return "double-tap option"
        case .doubleTapCommand: return "double-tap cmd"
        case .doubleTapShift: return "double-tap shift"
        }
    }

    var modifierFlag: UInt64 {
        switch self {
        case .off: return 0
        case .doubleTapControl: return ModifierFlagMasks.control
        case .doubleTapOption: return ModifierFlagMasks.option
        case .doubleTapCommand: return ModifierFlagMasks.command
        case .doubleTapShift: return ModifierFlagMasks.shift
        }
    }
}

nonisolated enum ClickyHotkeyEvent: Equatable {
    case pushToTalkPressed
    case pushToTalkReleased
    case dictationPressed
    case dictationReleased
    case textInputRequested
    case escapePressed
}

nonisolated struct ClickyHotkeyConfiguration: Equatable {
    var pushToTalkChord: ModifierChordOption
    var dictationChord: ModifierChordOption
    var textInputTrigger: DoubleTapTriggerOption
}

/// Stateful recognizer. Feed it every flagsChanged / keyDown event in order.
nonisolated final class ClickyHotkeyRecognizer {
    static let escapeKeyCode: UInt16 = 53

    /// A tap must be released this quickly to count as a tap (not a hold).
    private static let maximumTapHoldDurationSeconds: TimeInterval = 0.30
    /// The second tap must finish within this window after the first.
    private static let maximumGapBetweenTapsSeconds: TimeInterval = 0.45

    var configuration: ClickyHotkeyConfiguration {
        didSet {
            if configuration != oldValue {
                resetTapTracking()
            }
        }
    }

    private(set) var isPushToTalkChordHeld = false
    private(set) var isDictationChordHeld = false

    private var previousRelevantModifierFlags: UInt64 = 0
    private var soloModifierPressStartTimestamp: TimeInterval?
    private var lastCompletedSoloTapTimestamp: TimeInterval?

    init(configuration: ClickyHotkeyConfiguration) {
        self.configuration = configuration
    }

    func handleModifierFlagsChanged(modifierFlagsRawValue: UInt64, timestamp: TimeInterval) -> [ClickyHotkeyEvent] {
        let relevantModifierFlags = modifierFlagsRawValue & ModifierFlagMasks.relevantModifiers
        var recognizedEvents: [ClickyHotkeyEvent] = []

        // Push-to-talk chord: starts only on an exact match (so fn + ctrl + option
        // doesn't trigger both chords), then stays held while the chord's keys stay down.
        let pushToTalkRequiredFlags = configuration.pushToTalkChord.requiredModifierFlags
        if configuration.pushToTalkChord != .off {
            if !isPushToTalkChordHeld && relevantModifierFlags == pushToTalkRequiredFlags && !isDictationChordHeld {
                isPushToTalkChordHeld = true
                recognizedEvents.append(.pushToTalkPressed)
            } else if isPushToTalkChordHeld && (relevantModifierFlags & pushToTalkRequiredFlags) != pushToTalkRequiredFlags {
                isPushToTalkChordHeld = false
                recognizedEvents.append(.pushToTalkReleased)
            }
        }

        let dictationRequiredFlags = configuration.dictationChord.requiredModifierFlags
        if configuration.dictationChord != .off && configuration.dictationChord != configuration.pushToTalkChord {
            if !isDictationChordHeld && relevantModifierFlags == dictationRequiredFlags && !isPushToTalkChordHeld {
                isDictationChordHeld = true
                recognizedEvents.append(.dictationPressed)
            } else if isDictationChordHeld && (relevantModifierFlags & dictationRequiredFlags) != dictationRequiredFlags {
                isDictationChordHeld = false
                recognizedEvents.append(.dictationReleased)
            }
        }

        if detectCompletedDoubleTap(relevantModifierFlags: relevantModifierFlags, timestamp: timestamp) {
            recognizedEvents.append(.textInputRequested)
        }

        previousRelevantModifierFlags = relevantModifierFlags
        return recognizedEvents
    }

    func handleKeyDown(keyCode: UInt16, modifierFlagsRawValue: UInt64, timestamp: TimeInterval) -> [ClickyHotkeyEvent] {
        // Any real key press means the modifier was used for a shortcut
        // (like ctrl + c), so it can't be part of a double-tap.
        resetTapTracking()

        if keyCode == Self.escapeKeyCode {
            return [.escapePressed]
        }
        return []
    }

    private func detectCompletedDoubleTap(relevantModifierFlags: UInt64, timestamp: TimeInterval) -> Bool {
        let triggerModifierFlag = configuration.textInputTrigger.modifierFlag
        guard triggerModifierFlag != 0 else { return false }

        let wasNothingHeldBefore = previousRelevantModifierFlags == 0
        let wasOnlyTriggerHeldBefore = previousRelevantModifierFlags == triggerModifierFlag
        let isOnlyTriggerHeldNow = relevantModifierFlags == triggerModifierFlag
        let isNothingHeldNow = relevantModifierFlags == 0

        if wasNothingHeldBefore && isOnlyTriggerHeldNow {
            soloModifierPressStartTimestamp = timestamp
            if let lastCompletedSoloTapTimestamp,
               timestamp - lastCompletedSoloTapTimestamp > Self.maximumGapBetweenTapsSeconds {
                self.lastCompletedSoloTapTimestamp = nil
            }
            return false
        }

        if wasOnlyTriggerHeldBefore && isNothingHeldNow {
            defer { soloModifierPressStartTimestamp = nil }
            guard let soloModifierPressStartTimestamp,
                  timestamp - soloModifierPressStartTimestamp <= Self.maximumTapHoldDurationSeconds else {
                lastCompletedSoloTapTimestamp = nil
                return false
            }

            if let lastCompletedSoloTapTimestamp,
               timestamp - lastCompletedSoloTapTimestamp <= Self.maximumGapBetweenTapsSeconds {
                self.lastCompletedSoloTapTimestamp = nil
                return true
            }

            lastCompletedSoloTapTimestamp = timestamp
            return false
        }

        // Any other modifier combination breaks the double-tap sequence.
        if !isNothingHeldNow && !isOnlyTriggerHeldNow {
            resetTapTracking()
        }
        return false
    }

    private func resetTapTracking() {
        soloModifierPressStartTimestamp = nil
        lastCompletedSoloTapTimestamp = nil
    }
}
