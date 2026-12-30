import AppKit
import SwiftUI

/// Floating indicator while annotating: status, tools, the bars and cards under the pill, and
/// the list of annotations. It sits at the top centre of the screen with the pointer, unless the user
/// dragged the pill somewhere else on that screen; the position is kept per screen.
///
/// The panel keeps one size and the content sits at its top. Resizing an NSHostingView
/// while SwiftUI changes its content re-centers the content for a frame, which makes the
/// pill jump. Transparent parts of the panel let mouse events through to the overlay.
@MainActor
final class HUDPanel {
    static let motion = Animation.spring(duration: 0.3, bounce: 0)

    let window: NSPanel
    private let hosting: FirstMouseHostingView<HUDView>
    private unowned let controller: AnnotationController
    /// Where the HUD was before choosing moved it home for the picker's room.
    private var placeBeforePicking: NSPoint?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private lazy var zoom = ZoomPresenter(panel: window) { [controller] isShown in
        controller.hud.isShown = isShown
    }
    /// Drags the pill, snapping it home, and remembers where it was dropped on each screen.
    private lazy var snapDrag = SnapDrag(window: window, outlineCornerRadius: PillMetrics.height / 2, positionsKey: "HUDPositions")
    /// The visible content (the pill and what shows under it) in the panel's SwiftUI coordinates, which
    /// have a top-left origin. The hosting view has no sizing options, so its fitting size
    /// is zero and cannot give this.
    private var contentFrame: CGRect = .zero
    private let monitors = EventMonitorBag()
    /// A press closed the list: the rest of it, up to its release, does nothing more.
    private var isSwallowingPress = false

    /// Room for the widest content (the source picker) and its shadow.
    private static let width: CGFloat = HUDAccessoryPicker.sizes.max.width + 2 * 16

    init(controller: AnnotationController) {
        self.controller = controller
        // Not key: clicks on the HUD leave keyboard focus with the overlay for Esc and ⌘↩.
        let panel = HUDChromePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window = panel
        window.configureBorderlessChrome(level: .screenSaver)
        var dragHandler: (() -> Void)?
        var frameHandler: ((CGRect) -> Void)?
        hosting = FirstMouseHostingView(rootView: HUDView(controller: controller) {
            dragHandler?()
        } onContentFrame: { frame in
            frameHandler?(frame)
        })
        hosting.sizingOptions = []
        window.contentView = hosting
        dragHandler = { [weak self] in
            self?.dragPill()
        }
        frameHandler = { [weak self] frame in
            self?.contentFrame = frame
        }
        // A click on the HUD gives Tilde the keyboard, for Esc and ↩.
        monitors.addLocal(matching: [.leftMouseDown, .leftMouseUp]) { [weak window, weak controller] event in
            let isDown = event.type == .leftMouseDown
            if event.window === window {
                MainActor.assumeIsolated {
                    if isDown {
                        controller?.hudPressed()
                    } else {
                        controller?.hudReleased()
                    }
                }
            }
            return event
        }
        // The list closes on a press outside it, as a popover does. A press on Tilde's overlay or
        // canvas only closes it: it starts no note or drawing. One on the rest of the HUD still
        // works; one in another app only closes it.
        monitors.addLocal(matching: [.leftMouseDown, .rightMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseUp]) { [weak self] event in
            let type = event.type
            let windowNumber = event.windowNumber
            let swallows = MainActor.assumeIsolated { self?.swallowsListPress(type, windowNumber: windowNumber) ?? false }
            return swallows ? nil : event
        }
        monitors.addGlobal(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.closeListOutside(at: NSEvent.mouseLocation)
            }
        }
        // A drag can take the HUD to another screen; Record and the picker follow it there.
        screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenChanged() }
        }
        snapDrag.moved = { [weak self] ended in
            self?.pillMoved(ended: ended)
        }
        panel.containsPoint = { [weak self] point in self?.contains(point) ?? false }
        controller.onboarding.showTours(beside: window)
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    /// Shows the HUD on the screen that has the pointer, or with its top centre at `top`.
    func show(top: NSPoint? = nil) {
        place(top: top)
        // Lays the collapsed pill out at its place now. The first time, the hosting view has
        // never been laid out, and its first layout inside the zoom would animate the pill in
        // from the window's left edge.
        hosting.layoutSubtreeIfNeeded()
        zoom.show()
    }

    /// Collapses the pill into its centre, then hides the panel.
    func hide() {
        isSwallowingPress = false
        snapDrag.cancel()
        zoom.hide()
    }

    /// Tells the source picker how much room it has under the pill (or, in Tilde's browser,
    /// under the panel's top) on the panel's screen, so it never leaves the screen. A HUD
    /// too low for the picker goes up to its home while choosing, and back after.
    func fitPicker() {
        guard let screen = screen ?? NSScreen.main else {
            return
        }
        if pickerRoom(on: screen).height < HUDAccessoryPicker.sizes.min.height, placeBeforePicking == nil {
            placeBeforePicking = window.frame.origin
            let home = Self.homeTop(screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
            window.setFrameOrigin(NSPoint(x: home.x - window.frame.width / 2, y: home.y - window.frame.height))
        }
        controller.sourcePicker.space = pickerRoom(on: screen)
    }

    /// Back where the HUD was before choosing moved it home.
    func endPicking() {
        if let place = placeBeforePicking {
            window.setFrameOrigin(place)
            placeBeforePicking = nil
        }
    }

    /// The picker's room under the pill where the panel is now.
    private func pickerRoom(on screen: NSScreen) -> CGSize {
        let pill = PillMetrics.height + HUDAccessory.gap
        return room(under: window.frame, pill: pill, in: screen.visibleFrame)
    }

    /// While choosing, the picker's room follows a drag of the pill; a drop too low for it
    /// moves the HUD home until choosing ends, then back to the drop.
    private func pillMoved(ended: Bool) {
        screenChanged()
        guard controller.isPickingWindow, !controller.isPickingArea, let screen else {
            return
        }
        if ended {
            fitPicker()
        } else {
            controller.sourcePicker.space = pickerRoom(on: screen)
        }
    }

    private func screenChanged() {
        if let display = screen?.displayID, display != controller.hud.display {
            controller.hud.display = display
        }
    }

    /// The screen with the pill. The clear panel is about a screen tall, so most of it can be
    /// on another screen, which `window.screen` would give.
    private var screen: NSScreen? {
        let screens = NSScreen.screens
        return Self.pillScreen(of: window.frame, among: screens.map(\.frame)).map { screens[$0] }
    }

    /// The index of the screen frame with the pill of a panel at `frame`.
    static func pillScreen(of frame: NSRect, among screens: [NSRect]) -> Int? {
        let pill = NSPoint(x: frame.midX, y: frame.maxY - 16 - PillMetrics.height / 2)
        return screens.firstIndex { $0.contains(pill) }
    }

    private func room(under frame: NSRect, pill: CGFloat, in visible: NSRect) -> CGSize {
        let top = frame.maxY - 16 - pill
        let halfWidth = min(frame.midX - visible.minX, visible.maxX - frame.midX) - 16
        return CGSize(width: 2 * halfWidth, height: top - visible.minY - 16)
    }

    /// Forgets the dragged positions and moves the HUD back to the top centre.
    func resetPosition() {
        snapDrag.forgetAll()
        if window.isVisible {
            place()
        }
    }

    /// Puts the panel on the screen with the pointer, at the saved position for that screen,
    /// or at `top`.
    private func place(top given: NSPoint? = nil) {
        placeBeforePicking = nil
        let point = given ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.screens.first else {
            return
        }

        let home = Self.homeTop(screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        let top = given ?? Self.clamped(snapDrag.savedTop(on: screen) ?? home, in: screen.visibleFrame)
        let height = screen.visibleFrame.height + 4
        window.setFrame(NSRect(x: top.x - Self.width / 2, y: top.y - height, width: Self.width, height: height), display: true)
        screenChanged()
    }

    /// Moves the panel with the pointer while the pill is dragged; it snaps to home within
    /// 40 pt, where the outline of the pill shows (below the 16 pt content padding).
    private func dragPill() {
        // The user puts it somewhere else: choosing no longer moves it back.
        placeBeforePicking = nil
        let height = window.frame.height
        snapDrag.begin { screen in
            let top = Self.homeTop(screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
            return NSRect(x: top.x - Self.width / 2, y: top.y - height, width: Self.width, height: height)
        } outlineFrame: { home in
            NSRect(x: home.midX - HUDView.width / 2, y: home.maxY - 16 - PillMetrics.height, width: HUDView.width, height: PillMetrics.height)
        } clamped: { top, visible in
            Self.clamped(top, in: visible)
        }
    }

    /// Top centre of the panel at home: the top centre of the screen's visible area.
    static func homeTop(screenFrame: NSRect, visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: screenFrame.midX, y: visibleFrame.maxY + 4)
    }

    /// Keeps the pill's top centre where the whole pill is inside the screen's visible area.
    static func clamped(_ top: NSPoint, in visible: NSRect) -> NSPoint {
        let halfWidth = HUDView.width / 2 + 16
        let x = min(max(top.x, visible.minX + halfWidth), visible.maxX - halfWidth)
        let y = min(max(top.y, visible.minY + PillMetrics.height + 32), visible.maxY + 4)
        return NSPoint(x: x, y: y)
    }

    /// Whether an AppKit screen point is over the visible HUD content.
    func contains(_ point: NSPoint) -> Bool {
        guard window.isVisible, controller.hud.isShown else {
            return false
        }
        return Self.screenRect(ofContent: contentFrame, inWindow: window.frame).contains(point)
    }

    /// Whether the event is part of a press that closed the list outside the HUD, which Tilde
    /// then ignores. Right-clicks still close the list but are never swallowed so right-click
    /// pass-through can reach apps beneath.
    private func swallowsListPress(_ type: NSEvent.EventType, windowNumber: Int) -> Bool {
        switch type {
        case .leftMouseDown:
            // Other windows of Tilde, such as the preview, take the press as usual.
            guard closeListOutside(at: NSEvent.mouseLocation), NSApp.window(withWindowNumber: windowNumber) is AnnotationSurface else {
                return false
            }
            isSwallowingPress = true
            return true
        case .rightMouseDown:
            _ = closeListOutside(at: NSEvent.mouseLocation)
            return false
        case .leftMouseUp:
            guard isSwallowingPress else {
                return false
            }
            isSwallowingPress = false
            return true
        case .rightMouseUp:
            return false
        default:
            return isSwallowingPress
        }
    }

    /// Closes the list for a press outside it and its button. True when it closed.
    private func closeListOutside(at point: NSPoint) -> Bool {
        let hud = controller.hud
        guard hud.showsList, hud.listFrame != .zero, window.isVisible else {
            return false
        }
        let list = Self.screenRect(ofContent: hud.listFrame, inWindow: window.frame)
        let button = Self.screenRect(ofContent: hud.listButtonFrame, inWindow: window.frame)
        guard !list.contains(point), !button.contains(point) else {
            return false
        }
        hud.showsList = false
        return true
    }

    /// Converts a frame in the panel's SwiftUI space (top-left origin) to AppKit screen
    /// coordinates.
    static func screenRect(ofContent content: CGRect, inWindow frame: NSRect) -> NSRect {
        NSRect(x: frame.minX + content.minX, y: frame.maxY - content.maxY, width: content.width, height: content.height)
    }
}

private final class HUDChromePanel: NSPanel, TildeChromeWindow {
    var containsPoint: (NSPoint) -> Bool = { _ in false }

    override var canBecomeKey: Bool { false }

    func containsChrome(_ point: NSPoint) -> Bool {
        containsPoint(point)
    }
}
