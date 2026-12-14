import AppKit
import os
import ScreenCaptureKit

/// What a clip records.
enum RecordingSource: Equatable {
    case screen(CGDirectDisplayID)
    case area(ScreenArea)
    case window(ElementPicker.WindowInfo)
    case phone(Phone)

    /// The same while a window moves or resizes.
    var id: String {
        switch self {
        case .screen(let display): "screen-\(display)"
        case .area(let area): "area-\(area.displayID)"
        case .window(let window): "window-\(window.number)"
        case .phone(let phone): "phone-\(phone.id)"
        }
    }
}

/// The recording source picker under the HUD: the screens and a phone on a cable, and the
/// apps' windows, each with a picture taken when the picker opens.
@MainActor
final class SourcePickerModel: ObservableObject {
    enum Tab: Hashable {
        case screens
        case windows
    }

    struct Tile: Identifiable {
        let source: RecordingSource
        let title: String
        /// The smaller grey line under the title, such as the pixel size.
        let detail: String
        var picture: CGImage?

        var id: String { source.id }
    }

    struct App: Identifiable {
        let pid: pid_t
        let name: String
        let icon: NSImage?
        /// Front to back.
        var windows: [Tile]

        var id: pid_t { pid }
    }

    /// Where the list is: listing the sources, taking their pictures, done, or failed, such as
    /// without the Screen Recording permission.
    enum Phase: Equatable {
        case listing
        case picturing
        case done
        case failed
    }

    @Published private(set) var phase = Phase.listing
    /// The most room the picker has under the HUD's pill on its screen; the HUD sets it.
    @Published var space = CGSize(width: 780, height: 900)
    @Published var tab = Tab.screens
    /// The app whose windows are shown, or nil for the list of apps.
    @Published var openApp: pid_t?
    @Published private(set) var screens: [Tile] = []
    @Published private(set) var apps: [App] = []

    private static let log = Logger(subsystem: "dev.tilde.app", category: "picker")
    private var loading: Task<Void, Never>?
    /// Sources offered in place of the screen's, such as fixtures for pictures and tests; a
    /// load treats them as it treats the screen's.
    var injected: (screens: [Tile], apps: [App], phase: Phase)?

    /// Lists the sources on screen now, then takes their pictures, in place of a load still
    /// running. It lists a phone in both modes; the picker offers it only for recording.
    func load(browserWindow: Int?) {
        loading?.cancel()
        if let injected {
            screens = injected.screens
            apps = injected.apps
            phase = injected.phase
            return
        }
        phase = .listing
        loading = Task {
            await reload(browserWindow: browserWindow)
        }
    }

    /// The picker closed: a load still running writes nothing more.
    func stopLoading() {
        loading?.cancel()
        loading = nil
    }

    private func reload(browserWindow: Int?) async {
        var steps = StepTimer()
        // Also windows off screen: an app in full screen is on a Space of its own, which is off
        // screen while another Space shows.
        let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        steps.mark("content")
        guard !Task.isCancelled else {
            return
        }
        guard let content else {
            screens = []
            apps = []
            phase = .failed
            return
        }

        let displays = content.displays.map { display in
            Tile(source: .screen(display.displayID), title: Self.name(of: display.displayID), detail: Self.pixelSize(of: display.displayID))
        }
        steps.mark("displays")
        let listed = await Self.list(content.windows, displays: content.displays.map(\.frame), browserWindow: browserWindow)
        steps.mark("phones and apps")
        guard !Task.isCancelled else {
            return
        }
        let mayFilmPhones = listed.mayFilmPhones
        screens = displays + listed.phones
        apps = listed.apps

        // Tilde's browser is a window like any other; its other windows are left out.
        let tilde = content.applications.filter { $0.processID == getpid() }
        let browser = content.windows.filter { Int($0.windowID) == browserWindow }
        let displaysByID = Dictionary(uniqueKeysWithValues: content.displays.map { ($0.displayID, $0) })
        let windowsByID = Dictionary(uniqueKeysWithValues: content.windows.map { (Int($0.windowID), $0) })
        let screenIDs = Set(screens.map(\.id))
        let tiles = screens + apps.flatMap(\.windows)

        var jobs: [@Sendable () async -> (String, CGImage?)] = []
        jobs.reserveCapacity(tiles.count)
        for tile in tiles {
            switch tile.source {
            case .screen(let id):
                if let display = displaysByID[id] {
                    let filter = SCContentFilter(display: display, excludingApplications: tilde, exceptingWindows: browser)
                    let area = CGRect(origin: .zero, size: display.frame.size)
                    jobs.append { await (tile.id, Self.picture(of: filter, area: area)) }
                }
            case .area:
                break
            case .window(let info):
                guard let window = windowsByID[info.number] else {
                    continue
                }
                if !window.isOnScreen {
                    // A window in full screen on a Space that does not show: a capture of the
                    // display has only the wallpaper there. One screenshot of the window puts
                    // no window sharing window in its app, unlike a stream; macOS can give
                    // none for a hidden Space, and then the tile shows the app's icon.
                    let filter = SCContentFilter(desktopIndependentWindow: window)
                    let icon = window.owningApplication.flatMap { NSRunningApplication(processIdentifier: $0.processID)?.icon }
                    let iconPicture = icon?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    let area = CGRect(origin: .zero, size: window.frame.size)
                    jobs.append {
                        let picture = await Self.picture(of: filter, area: area)
                        return (tile.id, picture ?? iconPicture)
                    }
                } else if let (filter, display) = ScreenCapture.filter(showingAppOf: window, at: window.frame, content: content) {
                    let area = window.frame.intersection(display).offsetBy(dx: -display.minX, dy: -display.minY)
                    jobs.append { await (tile.id, Self.picture(of: filter, area: area)) }
                }
            case .phone(let phone):
                if mayFilmPhones {
                    jobs.append { await (tile.id, PhoneCapture.snapshot(of: phone)) }
                }
            }
        }

        let maxConcurrent = 6
        phase = .picturing
        await withTaskGroup(of: (String, CGImage?).self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrent, jobs.count) {
                let job = jobs[nextIndex]
                nextIndex += 1
                group.addTask { await job() }
            }
            var pending: [(String, CGImage?)] = []
            for await item in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                pending.append(item)
                if screenIDs.contains(item.0) || pending.count >= 4 {
                    applyPictures(pending)
                    pending.removeAll(keepingCapacity: true)
                }
                if nextIndex < jobs.count {
                    let job = jobs[nextIndex]
                    nextIndex += 1
                    group.addTask { await job() }
                }
            }
            if !pending.isEmpty, !Task.isCancelled {
                applyPictures(pending)
            }
        }
        steps.mark("pictures")
        if !Task.isCancelled {
            phase = .done
        }
        Self.log.notice("picker loaded: \(steps.summary, privacy: .public)")
    }

    private func applyPictures(_ updates: [(String, CGImage?)]) {
        var nextScreens = screens
        var nextApps = apps
        var screensChanged = false
        var appsChanged = false
        for (id, picture) in updates {
            if let index = nextScreens.firstIndex(where: { $0.id == id }) {
                nextScreens[index].picture = picture
                screensChanged = true
                continue
            }
            for appIndex in nextApps.indices {
                if let index = nextApps[appIndex].windows.firstIndex(where: { $0.id == id }) {
                    nextApps[appIndex].windows[index].picture = picture
                    appsChanged = true
                    break
                }
            }
        }
        if screensChanged {
            screens = nextScreens
        }
        if appsChanged {
            apps = nextApps
        }
    }

    /// The phones on a cable and the apps' windows. It runs off the main thread: the first
    /// time, listing phones loads AVFoundation's devices, and each app's icon is read from disk.
    nonisolated private static func list(_ windows: [SCWindow], displays: [CGRect], browserWindow: Int?) async -> (phones: [Tile], mayFilmPhones: Bool, apps: [App]) {
        // A phone's picture needs the Camera permission, which is asked for only when the user
        // chooses the phone to record.
        let mayFilmPhones = PhoneCapture.hasCameraAccess
        let phones = PhoneCapture.phones().map { Tile(source: .phone($0), title: $0.name, detail: mayFilmPhones ? "Cable" : "Needs Camera access") }
        return (phones, mayFilmPhones, apps(of: windows, displays: displays, browserWindow: browserWindow))
    }

    /// Apps with listed windows, front to back, then those in full screen on Spaces that do
    /// not show; Tilde's only with its browser.
    nonisolated private static func apps(of windows: [SCWindow], displays: [CGRect], browserWindow: Int?) -> [App] {
        let rawOrder = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        var orderRank: [Int: Int] = [:]
        orderRank.reserveCapacity(rawOrder.count)
        for (idx, num) in rawOrder.enumerated() where orderRank[num] == nil {
            orderRank[num] = idx
        }
        var runningApps: [pid_t: NSRunningApplication] = [:]
        func runningApp(_ pid: pid_t) -> NSRunningApplication? {
            if let cached = runningApps[pid] {
                return cached
            }
            if let app = NSRunningApplication(processIdentifier: pid) {
                runningApps[pid] = app
                return app
            }
            return nil
        }
        let ownPID = getpid()
        let shown = windows
            .filter { window in
                let pid = window.owningApplication?.processID
                if pid == ownPID, Int(window.windowID) != browserWindow {
                    return false
                }
                guard isListed(frame: window.frame, layer: window.windowLayer, isOnScreen: window.isOnScreen, isAppHidden: false, displays: displays) else {
                    return false
                }
                if !window.isOnScreen, let pid, runningApp(pid)?.isHidden == true {
                    return false
                }
                return true
            }
            .sorted { (orderRank[Int($0.windowID)] ?? .max) < (orderRank[Int($1.windowID)] ?? .max) }

        var apps: [App] = []
        var appIndices: [pid_t: Int] = [:]
        for window in shown {
            guard let owner = window.owningApplication else {
                continue
            }
            let info = ElementPicker.WindowInfo(
                number: Int(window.windowID), pid: owner.processID, app: owner.applicationName, title: window.title.flatMap { $0.isEmpty ? nil : $0 }, frame: window.frame
            )
            let tile = Tile(source: .window(info), title: info.title ?? owner.applicationName, detail: "\(Int(window.frame.width)) × \(Int(window.frame.height))")
            if let index = appIndices[owner.processID] {
                apps[index].windows.append(tile)
            } else {
                appIndices[owner.processID] = apps.count
                let icon = runningApp(owner.processID)?.icon
                apps.append(App(pid: owner.processID, name: owner.applicationName, icon: icon, windows: [tile]))
            }
        }
        return apps
    }

    /// Whether the picker lists a window: a normal or floating one on screen, or one in full
    /// screen on a Space that does not show. Minimized windows and those of hidden apps are off
    /// screen and not in full screen.
    nonisolated static func isListed(frame: CGRect, layer: Int, isOnScreen: Bool, isAppHidden: Bool, displays: [CGRect]) -> Bool {
        guard (0...Int(CGWindowLevelForKey(.floatingWindow))).contains(layer), frame.width >= 100, frame.height >= 60 else {
            return false
        }

        if isOnScreen {
            return true
        }

        return !isAppHidden && ElementPicker.isInFullScreen(frame: frame, layer: layer, displays: displays)
    }

    /// A small picture of `area` of what the filter shows, in the display's points.
    nonisolated private static func picture(of filter: SCContentFilter, area: CGRect) async -> CGImage? {
        let size = area.size
        guard size.width > 0, size.height > 0 else {
            return nil
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = area
        // Twice a tile's width, for Retina screens.
        let scale = min(1, 360 / max(size.width, size.height * 1.6))
        configuration.width = Int(size.width * scale)
        configuration.height = Int(size.height * scale)
        configuration.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    static func name(of display: CGDirectDisplayID) -> String {
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
        // A screen with no name, such as a headless Mac's, is "Display".
        guard let name = screen?.localizedName, !name.isEmpty else {
            return "Display"
        }
        return name
    }

    private static func pixelSize(of display: CGDirectDisplayID) -> String {
        guard let mode = CGDisplayCopyDisplayMode(display) else {
            return ""
        }
        return "\(mode.pixelWidth) × \(mode.pixelHeight)"
    }
}

/// The time of each step of a load, for the log.
private struct StepTimer {
    private var last = ContinuousClock.now
    private(set) var summary = ""

    mutating func mark(_ step: String) {
        let now = ContinuousClock.now
        let ms = (now - last).components.attoseconds / 1_000_000_000_000_000 + (now - last).components.seconds * 1000
        summary += "\(step) \(ms) ms, "
        last = now
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }
}
