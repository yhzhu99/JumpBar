import AppKit
import Carbon
import Foundation
import JumpBarCore

/// Dynamic Carbon global hotkey manager active ONLY while a macOS Open/Save dialog is visible,
/// ensuring shortcuts like `⌃G` never interfere with terminals, editors, or browsers otherwise.
@MainActor
final class HotkeyManager {
    enum Action: UInt32 {
        case primaryQuickSwitch = 1
        case focusSearch = 2
    }

    var onAction: ((Action) -> Void)?
    var onRegistrationErrorChanged: ((String?) -> Void)?

    private var eventHandlerRef: EventHandlerRef?
    private var registeredRefs: [EventHotKeyRef] = []
    private var isActive = false
    private var primarySpec: HotkeySpec
    private var searchSpec: HotkeySpec
    private(set) var lastRegistrationFailureMessage: String?

    private static let signature: OSType = 0x4A4D5042 // 'JMPB'

    init(primarySpec: HotkeySpec = .defaultPrimary, searchSpec: HotkeySpec = .defaultSearch) {
        self.primarySpec = primarySpec
        self.searchSpec = searchSpec
        installEventHandler()
    }

    func updateSpecs(primary: HotkeySpec, search: HotkeySpec) {
        guard primary != primarySpec || search != searchSpec else { return }
        self.primarySpec = primary
        self.searchSpec = search
        if isActive {
            unregisterAll()
            registerAll()
        } else if lastRegistrationFailureMessage != nil {
            updateFailureMessage(nil)
        }
    }

    func setDialogActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            registerAll()
        } else {
            unregisterAll()
        }
    }

    func shutdown() {
        unregisterAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard err == noErr, hotKeyID.signature == HotkeyManager.signature else {
                return noErr
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            if let action = Action(rawValue: hotKeyID.id) {
                Task { @MainActor in
                    manager.onAction?(action)
                }
            }
            return noErr
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, refcon, &eventHandlerRef)
        if status != noErr {
            JumpBarLog.hotkey.error("InstallEventHandler failed (OSStatus=\(status, privacy: .public))")
        }
    }

    private func registerAll() {
        var failedLabels: [String] = []
        if !register(spec: primarySpec, id: Action.primaryQuickSwitch.rawValue) {
            failedLabels.append(primarySpec.displayString)
        }
        if searchSpec != primarySpec {
            if !register(spec: searchSpec, id: Action.focusSearch.rawValue) {
                failedLabels.append(searchSpec.displayString)
            }
        }
        if failedLabels.isEmpty {
            updateFailureMessage(nil)
        } else {
            let joined = failedLabels.joined(separator: ", ")
            updateFailureMessage("Shortcut conflict: \(joined) could not be registered")
        }
    }

    @discardableResult
    private func register(spec: HotkeySpec, id: UInt32) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            spec.keyCode,
            carbonModifiers(from: spec.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            registeredRefs.append(ref)
            return true
        }
        JumpBarLog.hotkey.warning(
            "RegisterEventHotKey failed for \(spec.displayString, privacy: .public) (keyCode=\(spec.keyCode, privacy: .public), OSStatus=\(status, privacy: .public))"
        )
        return false
    }

    private func updateFailureMessage(_ message: String?) {
        guard lastRegistrationFailureMessage != message else { return }
        lastRegistrationFailureMessage = message
        onRegistrationErrorChanged?(message)
    }

    private func unregisterAll() {
        for ref in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
    }

    private func carbonModifiers(from mask: UInt32) -> UInt32 {
        var result: UInt32 = 0
        if (mask & HotkeySpec.cmdMask) != 0 { result |= UInt32(cmdKey) }
        if (mask & HotkeySpec.optionMask) != 0 { result |= UInt32(optionKey) }
        if (mask & HotkeySpec.controlMask) != 0 { result |= UInt32(controlKey) }
        if (mask & HotkeySpec.shiftMask) != 0 { result |= UInt32(shiftKey) }
        return result
    }
}
