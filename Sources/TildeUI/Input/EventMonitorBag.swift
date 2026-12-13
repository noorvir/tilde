import AppKit

/// Owns AppKit global and local `NSEvent` monitors and removes every one on `clear()` or `deinit`.
@MainActor
final class EventMonitorBag {
    nonisolated(unsafe) private var monitors: [Any] = []

    var isEmpty: Bool {
        monitors.isEmpty
    }

    func addGlobal(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) {
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) {
            monitors.append(monitor)
        }
    }

    func addLocal(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> NSEvent?) {
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler) {
            monitors.append(monitor)
        }
    }

    /// Registers global and local monitors for the same mask, passing local events through.
    func addBoth(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) {
        addGlobal(matching: mask, handler: handler)
        addLocal(matching: mask) { event in
            handler(event)
            return event
        }
    }

    func clear() {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll(keepingCapacity: false)
    }

    deinit {
        let toRemove = monitors
        guard !toRemove.isEmpty else {
            return
        }
        if Thread.isMainThread {
            for monitor in toRemove {
                NSEvent.removeMonitor(monitor)
            }
        } else {
            let box = MonitorBox(items: toRemove)
            DispatchQueue.main.async {
                for monitor in box.items {
                    NSEvent.removeMonitor(monitor)
                }
            }
        }
    }
}

private struct MonitorBox: @unchecked Sendable {
    let items: [Any]
}
