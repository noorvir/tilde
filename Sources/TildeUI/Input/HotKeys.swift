import AppKit
import Carbon.HIToolbox
import Combine

/// System-wide shortcuts. Carbon hot keys need no Accessibility or Input Monitoring permission.
/// They follow the `ShortcutStore` and are off while Settings records a new shortcut. While the
/// session holds the keyboard, Esc is one of them: no other app gets it, also one in full screen.
/// It is not one while a menu of Tilde is open, such as the wireframe bar's style menu, so that
/// the menu gets it and closes.
@MainActor
final class HotKeys {
    private let actions: [UInt32: () -> Void]
    private let shortcuts: ShortcutStore
    nonisolated(unsafe) private var references: [EventHotKeyRef] = []
    nonisolated(unsafe) private var handler: EventHandlerRef?
    nonisolated(unsafe) private var callbackBox: HotKeyCallbackBox?
    private var subscription: AnyCancellable?
    private var holdsKeyboard = false
    /// Menus of Tilde that are open: a submenu opens inside its menu.
    private var openMenus = 0
    nonisolated(unsafe) private var menuObservers: [NSObjectProtocol] = []

    init(controller: AnnotationController, shortcuts: ShortcutStore) {
        self.shortcuts = shortcuts
        actions = [
            1: { controller.dispatch(.startShortcut) },
            2: { controller.dispatch(.togglePause) },
            3: { controller.globalEscapePressed() },
        ]

        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let box = HotKeyCallbackBox(self)
        let context = Unmanaged.passRetained(box).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            guard let keys = Unmanaged<HotKeyCallbackBox>.fromOpaque(context).takeUnretainedValue().owner else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                keys.actions[hotKey.id]?()
            }
            return noErr
        }, 1, &event, context, &handler)
        if installStatus == noErr, handler != nil {
            callbackBox = box
        } else {
            Unmanaged.passUnretained(box).release()
        }

        subscription = shortcuts.$shortcuts.combineLatest(shortcuts.$isRecording, controller.$holdsKeyboard.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, holdsKeyboard in
                self?.holdsKeyboard = holdsKeyboard
                self?.registerAll()
            }
        // Posted on the main thread when a menu starts and stops tracking.
        menuObservers = [(NSMenu.didBeginTrackingNotification, 1), (NSMenu.didEndTrackingNotification, -1)].map { name, change in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else {
                        return
                    }
                    self.openMenus = max(self.openMenus + change, 0)
                    self.registerAll()
                }
            }
        }
    }

    deinit {
        let refs = references
        let eventHandler = handler
        let retainedBox = callbackBox
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        guard !refs.isEmpty || eventHandler != nil || retainedBox != nil else {
            return
        }
        let cleanup: @Sendable () -> Void = { [box = CarbonHotKeyBox(references: refs, handler: eventHandler, callbackBox: retainedBox)] in
            for reference in box.references {
                UnregisterEventHotKey(reference)
            }
            if let eventHandler = box.handler {
                RemoveEventHandler(eventHandler)
            }
            if let retained = box.callbackBox {
                Unmanaged.passUnretained(retained).release()
            }
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }

    private func registerAll() {
        for reference in references {
            UnregisterEventHotKey(reference)
        }
        references = []
        guard !shortcuts.isRecording else {
            return
        }

        let ids: [ShortcutStore.Action: UInt32] = [.startAnnotation: 1, .togglePause: 2]
        for (action, id) in ids {
            // Double taps are watched by the controller, not registered as hot keys.
            guard let shortcut = shortcuts.shortcut(for: action)?.combo else {
                continue
            }
            register(keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers, id: id)
        }
        if holdsKeyboard, openMenus == 0 {
            register(keyCode: UInt32(kVK_Escape), modifiers: 0, id: 3)
        }
    }

    private func register(keyCode: UInt32, modifiers: UInt32, id: UInt32) {
        var reference: EventHotKeyRef?
        let hotKey = EventHotKeyID(signature: OSType(0x544C_4445), id: id) // "TLDE"
        let status = RegisterEventHotKey(keyCode, modifiers, hotKey, GetApplicationEventTarget(), 0, &reference)
        if status == noErr, let reference {
            references.append(reference)
        }
    }
}

private final class HotKeyCallbackBox {
    weak var owner: HotKeys?
    init(_ owner: HotKeys) {
        self.owner = owner
    }
}

private struct CarbonHotKeyBox: @unchecked Sendable {
    let references: [EventHotKeyRef]
    let handler: EventHandlerRef?
    let callbackBox: HotKeyCallbackBox?
}
