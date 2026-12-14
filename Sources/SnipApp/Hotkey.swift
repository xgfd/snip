import AppKit
import Carbon.HIToolbox

/// Global hotkey via the Carbon API. NSEvent global monitors cannot swallow the
/// keystroke, RegisterEventHotKey can, which matters for a chord the front app
/// might also use.
@MainActor
final class Hotkey {

    private nonisolated(unsafe) var ref: EventHotKeyRef?
    private nonisolated(unsafe) var handler: EventHandlerRef?
    private nonisolated let id: EventHotKeyID
    private var action: (@MainActor () -> Void)?

    init(id: UInt32 = 1) {
        self.id = EventHotKeyID(signature: OSType(0x534E4950), id: id) // 'SNIP'
    }

    /// Default chord: ⌥⌘S
    func register(keyCode: UInt32 = UInt32(kVK_ANSI_S),
                  modifiers: UInt32 = UInt32(optionKey | cmdKey),
                  action: @escaping @MainActor () -> Void) {
        unregister()
        self.action = action

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))

        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            var fired = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &fired)
            let rawPtr = UInt(bitPattern: userData)
            return MainActor.assumeIsolated {
                guard let ptr = UnsafeRawPointer(bitPattern: rawPtr) else {
                    return OSStatus(eventNotHandledErr)
                }
                let me = Unmanaged<Hotkey>.fromOpaque(ptr).takeUnretainedValue()
                if fired.signature == me.id.signature && fired.id == me.id.id {
                    Task { @MainActor in me.action?() }
                    return noErr
                }
                return OSStatus(eventNotHandledErr)
            }
        }

        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec,
                            Unmanaged.passUnretained(self).toOpaque(), &handler)
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    nonisolated func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        ref = nil
        handler = nil
    }

    deinit {
        unregister()
    }
}
