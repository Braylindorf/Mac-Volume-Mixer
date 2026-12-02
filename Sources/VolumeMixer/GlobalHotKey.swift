import Carbon.HIToolbox
import Foundation

/// Registers a single system-wide keyboard shortcut via Carbon `RegisterEventHotKey`.
///
/// Carbon hot keys work globally without Accessibility or Input Monitoring permissions
/// and have zero idle overhead (delivered via the main event loop only when pressed).
@MainActor
final class GlobalHotKey {
    /// Human-readable label shown in the UI when registration succeeds (e.g. `"⌥⌘M"`).
    private(set) var displayString: String?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void

    private static let signature: OSType = 0x564D_4958 // 'VMIX'
    private static let hotKeyIDValue: UInt32 = 1

    /// Registers `⌥⌘M` by default.
    init(
        keyCode: UInt32 = UInt32(kVK_ANSI_M),
        modifiers: UInt32 = UInt32(optionKey | cmdKey),
        displayString: String = "⌥⌘M",
        onTrigger: @escaping @MainActor () -> Void
    ) {
        self.onTrigger = onTrigger
        register(keyCode: keyCode, modifiers: modifiers, displayString: displayString)
    }

    isolated deinit {
        unregister()
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        displayString = nil
    }

    private func register(keyCode: UInt32, modifiers: UInt32, displayString: String) {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        var handlerRef: EventHandlerRef?
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.carbonHotKeyCallback,
            1,
            &eventSpec,
            userData,
            &handlerRef
        )
        guard installStatus == noErr, let handlerRef else {
            self.displayString = nil
            return
        }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.hotKeyIDValue)
        var registeredHotKeyRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredHotKeyRef
        )
        guard registerStatus == noErr, let registeredHotKeyRef else {
            RemoveEventHandler(handlerRef)
            self.displayString = nil
            return
        }

        self.eventHandlerRef = handlerRef
        self.hotKeyRef = registeredHotKeyRef
        self.displayString = displayString
    }

    private func handleHotKeyMatch() {
        onTrigger()
    }

    private static let carbonHotKeyCallback: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard status == noErr,
              hotKeyID.signature == GlobalHotKey.signature,
              hotKeyID.id == GlobalHotKey.hotKeyIDValue else {
            return OSStatus(eventNotHandledErr)
        }

        let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
        // Carbon delivers application-target events on the main thread's event loop.
        MainActor.assumeIsolated {
            instance.handleHotKeyMatch()
        }
        return noErr
    }
}
