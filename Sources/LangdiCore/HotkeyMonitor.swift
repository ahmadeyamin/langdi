import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import Foundation
import os

public enum HotkeyEvent: Equatable, Sendable {
    case pressed
    case released
    case cancel
}

public enum HotkeyMonitorStatus: Equatable, Sendable {
    case activeEventTap
    case activeCarbonAndTap
    case activeCarbonOnly
    case needsPermission
    case stopped

    public var isListening: Bool {
        switch self {
        case .activeEventTap, .activeCarbonAndTap, .activeCarbonOnly: true
        case .needsPermission, .stopped: false
        }
    }

    public var summary: String {
        switch self {
        case .activeEventTap: "Active (Event Tap)"
        case .activeCarbonAndTap: "Active (Carbon + Event Tap)"
        case .activeCarbonOnly: "Active (Carbon)"
        case .needsPermission: "Blocked — allow Accessibility / Input Monitoring"
        case .stopped: "Stopped"
        }
    }
}

public final class HotkeyMonitor: @unchecked Sendable {
    public typealias EventHandler = @Sendable (HotkeyEvent) -> Void

    private static let logger = Logger(subsystem: "com.langdi.app", category: "HotkeyMonitor")

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var carbonHotKeyRef: EventHotKeyRef?
    private var carbonHandlerRef: EventHandlerRef?
    private var choice: HotkeyChoice
    private var triggerMode: TriggerMode = .holdToTalk
    private let handler: EventHandler
    private var isHotkeyDown = false
    private var didEmitPressedForCurrentHold = false
    private var otherKeyPressedDuringHold = false
    private var holdStartedAt: ContinuousClock.Instant?
    private var pendingModifierPressWorkItem: DispatchWorkItem?
    private var isMonitoring = false
    private var isUsingCarbon = false
    private var isDefaultTap = false

    /// Enabled by `DictationController` only while listening/finalizing/downloading
    /// so idle Escape presses in other apps incur zero MainActor task overhead.
    public var isEscapeCancelEnabled = false

    // Common macOS virtual key codes
    private static let keyCodeRightOption: Int64 = 61
    private static let keyCodeRightCommand: Int64 = 54
    private static let keyCodeFunction: Int64 = 63
    private static let keyCodeF5: Int64 = Int64(kVK_F5)
    private static let keyCodeSpace: Int64 = Int64(kVK_Space)
    private static let keyCodeEscape: Int64 = Int64(kVK_Escape)
    private static let carbonHotKeySignature: OSType = 0x4C4E_4744 // 'LNGD'

    // Device-dependent modifier bitmasks (IOKit NX_DEVICE*KEYMASK) to distinguish Right vs Left modifiers.
    private static let deviceLeftOptionMask: UInt64 = 0x0000_0020
    private static let deviceRightOptionMask: UInt64 = 0x0000_0040
    private static let deviceLeftCommandMask: UInt64 = 0x0000_0008
    private static let deviceRightCommandMask: UInt64 = 0x0000_0010

    /// Short debounce before firing modifier-only hotkeys so chords like Right-Cmd+C
    /// never spin up CoreAudio / Bluetooth HFP or flash the overlay.
    private static let modifierChordDebounceMs: Int = 90

    public init(choice: HotkeyChoice, onEvent: @escaping EventHandler) {
        self.choice = choice
        self.handler = onEvent
    }

    deinit {
        stop()
    }

    public var status: HotkeyMonitorStatus {
        guard isMonitoring || eventTap != nil || carbonHotKeyRef != nil else { return .stopped }
        switch (isUsingCarbon, eventTap != nil) {
        case (true, true): return .activeCarbonAndTap
        case (true, false): return .activeCarbonOnly
        case (false, true): return .activeEventTap
        case (false, false): return .needsPermission
        }
    }

    public func updateTriggerMode(_ newMode: TriggerMode) {
        triggerMode = newMode
    }

    public func updateChoice(_ newChoice: HotkeyChoice) {
        guard choice != newChoice else { return }
        let wasActive = isHotkeyDown && didEmitPressedForCurrentHold
        cancelPendingModifierPress()
        choice = newChoice
        isHotkeyDown = false
        didEmitPressedForCurrentHold = false
        otherKeyPressedDuringHold = false
        holdStartedAt = nil
        if wasActive {
            handler(.cancel)
        }
        if isMonitoring {
            registerCarbonIfApplicable()
            if !isUsingCarbon && eventTap == nil {
                createEventTap()
            }
        }
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func isInputMonitoringGranted() -> Bool {
        CGPreflightListenEventAccess()
    }

    @discardableResult
    public static func requestInputMonitoringAccess() -> Bool {
        CGRequestListenEventAccess()
    }

    @discardableResult
    public func start() -> HotkeyMonitorStatus {
        isMonitoring = true
        registerCarbonIfApplicable()
        if eventTap == nil {
            createEventTap()
        }
        let current = status
        Self.logger.notice("HotkeyMonitor started choice=\(self.choice.rawValue, privacy: .public) status=\(current.summary, privacy: .public) ax=\(Self.isAccessibilityTrusted(), privacy: .public) listen=\(Self.isInputMonitoringGranted(), privacy: .public)")
        return current
    }

    public func stop() {
        cancelPendingModifierPress()
        unregisterCarbonHotKey()
        if let handlerRef = carbonHandlerRef {
            RemoveEventHandler(handlerRef)
            carbonHandlerRef = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        isDefaultTap = false
        isHotkeyDown = false
        didEmitPressedForCurrentHold = false
        otherKeyPressedDuringHold = false
        holdStartedAt = nil
        isMonitoring = false
    }

    private func cancelPendingModifierPress() {
        pendingModifierPressWorkItem?.cancel()
        pendingModifierPressWorkItem = nil
    }

    private func createEventTap() {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon -> Unmanaged<CGEvent>? in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            let shouldConsume = monitor.handle(type: type, event: event)
            return shouldConsume ? nil : Unmanaged.passUnretained(event)
        }

        // Prefer .defaultTap (gated by Accessibility, allows consuming matched shortcuts);
        // fall back to .listenOnly (Input Monitoring).
        var tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        )
        if tap != nil {
            isDefaultTap = true
        } else {
            isDefaultTap = false
            tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            )
        }

        guard let tap else {
            Self.logger.error("CGEvent.tapCreate returned nil (ax=\(Self.isAccessibilityTrusted(), privacy: .public), listen=\(Self.isInputMonitoringGranted(), privacy: .public))")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
    }

    private func registerCarbonIfApplicable() {
        unregisterCarbonHotKey()

        let spec: (keyCode: UInt32, modifiers: UInt32)? = switch choice {
        case .f5Key: (UInt32(kVK_F5), 0)
        case .optionSpace: (UInt32(kVK_Space), UInt32(optionKey))
        case .rightOption, .rightCommand, .fnGlobe: nil
        }
        guard let spec else { return }

        if carbonHandlerRef == nil {
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            let installStatus = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, eventRef, refcon -> OSStatus in
                    guard let refcon, let eventRef else { return OSStatus(eventNotHandledErr) }
                    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                    let kind = GetEventKind(eventRef)
                    if kind == UInt32(kEventHotKeyPressed) {
                        monitor.emitCarbon(.pressed)
                    } else if kind == UInt32(kEventHotKeyReleased) {
                        monitor.emitCarbon(.released)
                    }
                    return noErr
                },
                eventTypes.count,
                &eventTypes,
                userInfo,
                &carbonHandlerRef
            )
            if installStatus != noErr {
                Self.logger.error("InstallEventHandler failed: \(installStatus)")
                return
            }
        }

        let hotKeyID = EventHotKeyID(signature: Self.carbonHotKeySignature, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            carbonHotKeyRef = ref
            isUsingCarbon = true
            Self.logger.notice("Registered Carbon hotkey for \(self.choice.rawValue, privacy: .public)")
        } else {
            Self.logger.error("RegisterEventHotKey failed for \(self.choice.rawValue, privacy: .public): \(status)")
        }
    }

    private func unregisterCarbonHotKey() {
        if let ref = carbonHotKeyRef {
            UnregisterEventHotKey(ref)
            carbonHotKeyRef = nil
        }
        isUsingCarbon = false
    }

    private func emitCarbon(_ event: HotkeyEvent) {
        switch event {
        case .pressed:
            if !isHotkeyDown {
                isHotkeyDown = true
                didEmitPressedForCurrentHold = true
                Self.logger.info("Carbon hotkey pressed")
                handler(.pressed)
            }
        case .released:
            if isHotkeyDown {
                isHotkeyDown = false
                didEmitPressedForCurrentHold = false
                Self.logger.info("Carbon hotkey released")
                handler(.released)
            }
        case .cancel:
            isHotkeyDown = false
            didEmitPressedForCurrentHold = false
            handler(.cancel)
        }
    }

    /// Returns `true` when the event should be swallowed (only takes effect on `.defaultTap`).
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap, isMonitoring {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            reconcileStuckKeyAfterTapDisabled()
            return false
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        if type == .keyDown && keyCode == Self.keyCodeEscape {
            let hadHold = isHotkeyDown
            if hadHold {
                cancelPendingModifierPress()
                isHotkeyDown = false
                didEmitPressedForCurrentHold = false
                otherKeyPressedDuringHold = false
                holdStartedAt = nil
            }
            if hadHold || isEscapeCancelEnabled {
                handler(.cancel)
            }
            return false
        }

        // Carbon already handles F5 and Option+Space reliably (even without Input Monitoring).
        if isUsingCarbon && (choice == .f5Key || choice == .optionSpace) {
            return false
        }

        switch choice {
        case .rightOption:
            handleModifierKey(
                type: type,
                keyCode: keyCode,
                targetKeyCode: Self.keyCodeRightOption,
                isActive: Self.isRightOptionActive(flags)
            )
            return false
        case .rightCommand:
            handleModifierKey(
                type: type,
                keyCode: keyCode,
                targetKeyCode: Self.keyCodeRightCommand,
                isActive: Self.isRightCommandActive(flags)
            )
            return false
        case .fnGlobe:
            handleModifierKey(
                type: type,
                keyCode: keyCode,
                targetKeyCode: Self.keyCodeFunction,
                isActive: flags.contains(.maskSecondaryFn)
            )
            return false
        case .f5Key:
            return handleStandardKey(type: type, keyCode: keyCode, targetKeyCode: Self.keyCodeF5, event: event)
        case .optionSpace:
            let hasExtraModifiers = !flags.intersection([.maskCommand, .maskControl, .maskShift]).isEmpty
            if type == .keyDown, keyCode == Self.keyCodeSpace, flags.contains(.maskAlternate), !hasExtraModifiers {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat && !isHotkeyDown {
                    isHotkeyDown = true
                    didEmitPressedForCurrentHold = true
                    handler(.pressed)
                }
                return isDefaultTap
            } else if type == .keyUp, keyCode == Self.keyCodeSpace, isHotkeyDown {
                isHotkeyDown = false
                didEmitPressedForCurrentHold = false
                handler(.released)
                return isDefaultTap
            } else if type == .flagsChanged, isHotkeyDown, !flags.contains(.maskAlternate) {
                isHotkeyDown = false
                didEmitPressedForCurrentHold = false
                handler(.released)
                return false
            }
            return false
        }
    }

    private func reconcileStuckKeyAfterTapDisabled() {
        guard isHotkeyDown else { return }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let stillHeld: Bool = switch choice {
        case .rightOption:
            Self.isRightOptionActive(flags)
        case .rightCommand:
            Self.isRightCommandActive(flags)
        case .fnGlobe:
            flags.contains(.maskSecondaryFn)
        case .f5Key:
            CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_F5))
        case .optionSpace:
            flags.contains(.maskAlternate) &&
                CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Space))
        }
        guard !stillHeld else { return }

        let hadEmittedPress = didEmitPressedForCurrentHold
        cancelPendingModifierPress()
        isHotkeyDown = false
        didEmitPressedForCurrentHold = false
        otherKeyPressedDuringHold = false
        holdStartedAt = nil
        if hadEmittedPress {
            handler(.released)
        }
    }

    internal static func isRightOptionActive(_ flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        let hasDeviceBits = (raw & (deviceLeftOptionMask | deviceRightOptionMask)) != 0
        if hasDeviceBits {
            return (raw & deviceRightOptionMask) != 0
        }
        return flags.contains(.maskAlternate)
    }

    internal static func isRightCommandActive(_ flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        let hasDeviceBits = (raw & (deviceLeftCommandMask | deviceRightCommandMask)) != 0
        if hasDeviceBits {
            return (raw & deviceRightCommandMask) != 0
        }
        return flags.contains(.maskCommand)
    }

    private func handleModifierKey(
        type: CGEventType,
        keyCode: Int64,
        targetKeyCode: Int64,
        isActive: Bool
    ) {
        if type == .flagsChanged && keyCode == targetKeyCode {
            if isActive && !isHotkeyDown {
                isHotkeyDown = true
                didEmitPressedForCurrentHold = false
                otherKeyPressedDuringHold = false
                holdStartedAt = .now
                scheduleModifierPress()
            } else if !isActive && isHotkeyDown {
                let wasChord = otherKeyPressedDuringHold
                let emittedPress = didEmitPressedForCurrentHold
                cancelPendingModifierPress()
                isHotkeyDown = false
                didEmitPressedForCurrentHold = false
                otherKeyPressedDuringHold = false
                holdStartedAt = nil

                if wasChord {
                    // Already cancelled (or never started).
                    return
                }
                if emittedPress {
                    handler(.released)
                } else if triggerMode == .toggle {
                    // Quick tap (< 90ms) with no chord key in Toggle mode toggles immediately.
                    handler(.pressed)
                }
            }
        } else if isHotkeyDown && (type == .keyDown || (type == .flagsChanged && keyCode != targetKeyCode)) {
            if !didEmitPressedForCurrentHold {
                // Chord detected within debounce window — suppress start completely.
                cancelPendingModifierPress()
                otherKeyPressedDuringHold = true
            } else if type == .keyDown,
                      let started = holdStartedAt,
                      started.duration(to: .now) < .milliseconds(400) {
                if !otherKeyPressedDuringHold {
                    otherKeyPressedDuringHold = true
                    handler(.cancel)
                }
            }
        }
    }

    private func scheduleModifierPress() {
        cancelPendingModifierPress()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isHotkeyDown, !self.otherKeyPressedDuringHold else { return }
            self.pendingModifierPressWorkItem = nil
            self.didEmitPressedForCurrentHold = true
            self.handler(.pressed)
        }
        pendingModifierPressWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Self.modifierChordDebounceMs),
            execute: work
        )
    }

    private func handleStandardKey(
        type: CGEventType,
        keyCode: Int64,
        targetKeyCode: Int64,
        event: CGEvent
    ) -> Bool {
        guard keyCode == targetKeyCode else { return false }
        if type == .keyDown {
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !isRepeat && !isHotkeyDown {
                isHotkeyDown = true
                didEmitPressedForCurrentHold = true
                handler(.pressed)
            }
            return isDefaultTap
        } else if type == .keyUp && isHotkeyDown {
            isHotkeyDown = false
            didEmitPressedForCurrentHold = false
            handler(.released)
            return isDefaultTap
        }
        return false
    }
}
