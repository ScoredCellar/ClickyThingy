//
//  GlobalPushToTalkShortcutMonitor.swift
//  leanring-buddy
//
//  Captures Clicky's global hotkeys while the app runs in the background:
//  push-to-talk, dictation, the double-tap that opens the text box, and
//  Escape. Uses a listen-only CGEvent tap so modifier-only shortcuts like
//  ctrl + option behave like a real system-wide voice tool. The actual
//  recognition logic lives in ClickyHotkeyRecognizer (ClickyHotkeys.swift).
//

import AppKit
import Combine
import CoreGraphics
import Foundation

final class GlobalPushToTalkShortcutMonitor: ObservableObject {
    /// Every recognized hotkey action (push-to-talk, dictation, text box, escape).
    let hotkeyEventPublisher = PassthroughSubject<ClickyHotkeyEvent, Never>()

    private let hotkeyRecognizer = ClickyHotkeyRecognizer(configuration: ClickySettings.shared.hotkeyConfiguration)

    private var globalEventTap: CFMachPort?
    private var globalEventTapRunLoopSource: CFRunLoopSource?
    /// Mutated exclusively from the CGEvent tap callback, which runs on
    /// `CFRunLoopGetMain()` and therefore always executes on the main thread.
    /// Published so the overlay can hide immediately on key release without
    /// waiting for the async dictation state pipeline to catch up.
    @Published private(set) var isShortcutCurrentlyPressed = false

    deinit {
        stop()
    }

    func start() {
        // If the event tap is already running, don't restart it.
        // Restarting resets isShortcutCurrentlyPressed, which would kill
        // the waveform overlay mid-press when the permission poller calls
        // refreshAllPermissions → start() every few seconds.
        guard globalEventTap == nil else { return }

        let monitoredEventTypes: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        let eventMask = monitoredEventTypes.reduce(CGEventMask(0)) { currentMask, eventType in
            currentMask | (CGEventMask(1) << eventType.rawValue)
        }

        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                .fromOpaque(userInfo)
                .takeUnretainedValue()

            return globalPushToTalkShortcutMonitor.handleGlobalEventTap(
                eventType: eventType,
                event: event
            )
        }

        guard let globalEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("⚠️ Global push-to-talk: couldn't create CGEvent tap")
            return
        }

        guard let globalEventTapRunLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            globalEventTap,
            0
        ) else {
            CFMachPortInvalidate(globalEventTap)
            print("⚠️ Global push-to-talk: couldn't create event tap run loop source")
            return
        }

        self.globalEventTap = globalEventTap
        self.globalEventTapRunLoopSource = globalEventTapRunLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: globalEventTap, enable: true)
    }

    func stop() {
        isShortcutCurrentlyPressed = false

        if let globalEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
            self.globalEventTapRunLoopSource = nil
        }

        if let globalEventTap {
            CFMachPortInvalidate(globalEventTap)
            self.globalEventTap = nil
        }
    }

    private func handleGlobalEventTap(
        eventType: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if let globalEventTap {
                CGEvent.tapEnable(tap: globalEventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Pick up hotkey changes from Settings immediately.
        hotkeyRecognizer.configuration = ClickySettings.shared.hotkeyConfiguration

        let eventTimestamp = ProcessInfo.processInfo.systemUptime
        let recognizedHotkeyEvents: [ClickyHotkeyEvent]
        switch eventType {
        case .flagsChanged:
            recognizedHotkeyEvents = hotkeyRecognizer.handleModifierFlagsChanged(
                modifierFlagsRawValue: event.flags.rawValue,
                timestamp: eventTimestamp
            )
        case .keyDown:
            recognizedHotkeyEvents = hotkeyRecognizer.handleKeyDown(
                keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                modifierFlagsRawValue: event.flags.rawValue,
                timestamp: eventTimestamp
            )
        default:
            recognizedHotkeyEvents = []
        }

        for recognizedHotkeyEvent in recognizedHotkeyEvents {
            switch recognizedHotkeyEvent {
            case .pushToTalkPressed:
                isShortcutCurrentlyPressed = true
            case .pushToTalkReleased:
                isShortcutCurrentlyPressed = false
            default:
                break
            }
            hotkeyEventPublisher.send(recognizedHotkeyEvent)
        }

        return Unmanaged.passUnretained(event)
    }
}
