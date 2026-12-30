import Carbon.HIToolbox
import Foundation

struct HotkeyBinding: Sendable, Equatable {
    let id: UInt32
    let keyCode: UInt32
    let modifiers: UInt32
    let action: HotkeyAction
}

@MainActor
final class GlobalHotkeys: HotkeyService {
    static let signature: OSType = 0x494E_484B // 'INHK'

    static let defaultModifiers: UInt32 = UInt32(controlKey | optionKey | cmdKey)

    static let bindings: [HotkeyBinding] = [
        HotkeyBinding(
            id: 1,
            keyCode: UInt32(kVK_ANSI_O),
            modifiers: defaultModifiers,
            action: .toggleOverlay
        ),
        HotkeyBinding(
            id: 2,
            keyCode: UInt32(kVK_ANSI_A),
            modifiers: defaultModifiers,
            action: .toggleAnswer
        ),
        HotkeyBinding(
            id: 3,
            keyCode: UInt32(kVK_ANSI_F),
            modifiers: defaultModifiers,
            action: .openSearch
        ),
        HotkeyBinding(
            id: 4,
            keyCode: UInt32(kVK_ANSI_1),
            modifiers: defaultModifiers,
            action: .selectCandidate(1)
        ),
        HotkeyBinding(
            id: 5,
            keyCode: UInt32(kVK_ANSI_2),
            modifiers: defaultModifiers,
            action: .selectCandidate(2)
        ),
        HotkeyBinding(
            id: 6,
            keyCode: UInt32(kVK_ANSI_3),
            modifiers: defaultModifiers,
            action: .selectCandidate(3)
        ),
    ]

    private final class CallbackBox {
        let send: @MainActor (HotkeyAction) -> Void
        let actionsByID: [UInt32: HotkeyAction]

        init(
            send: @escaping @MainActor (HotkeyAction) -> Void,
            actionsByID: [UInt32: HotkeyAction]
        ) {
            self.send = send
            self.actionsByID = actionsByID
        }
    }

    private var registeredRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var callbackBox: CallbackBox?

    func register(_ send: @escaping @MainActor (HotkeyAction) -> Void) -> [HotkeyError] {
        unregister()

        guard let target = GetApplicationEventTarget() else {
            return Self.bindings.map { .failed($0.action) }
        }

        var actionsByID: [UInt32: HotkeyAction] = [:]
        actionsByID.reserveCapacity(Self.bindings.count)
        for binding in Self.bindings {
            actionsByID[binding.id] = binding.action
        }

        let box = CallbackBox(send: send, actionsByID: actionsByID)
        let userData = Unmanaged.passUnretained(box).toOpaque()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            target,
            Self.eventCallback,
            1,
            &eventSpec,
            userData,
            &handlerRef
        )

        guard installStatus == noErr, let handlerRef else {
            return Self.bindings.map { .failed($0.action) }
        }

        self.callbackBox = box
        self.eventHandlerRef = handlerRef

        var errors: [HotkeyError] = []
        for binding in Self.bindings {
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: binding.id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.keyCode,
                binding.modifiers,
                hotKeyID,
                target,
                0,
                &ref
            )

            if status == noErr, let ref {
                registeredRefs.append(ref)
            } else if status == OSStatus(eventHotKeyExistsErr) {
                errors.append(.collision(binding.action))
            } else {
                errors.append(.failed(binding.action))
            }
        }

        if registeredRefs.isEmpty {
            unregister()
        }

        return errors
    }

    func unregister() {
        for ref in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }

        callbackBox = nil
    }

    private static let eventCallback: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else {
            return OSStatus(eventNotHandledErr)
        }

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

        guard status == noErr, hotKeyID.signature == GlobalHotkeys.signature else {
            return OSStatus(eventNotHandledErr)
        }

        let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
        guard let action = box.actionsByID[hotKeyID.id] else {
            return OSStatus(eventNotHandledErr)
        }

        Task { @MainActor in
            box.send(action)
        }

        return noErr
    }
}
