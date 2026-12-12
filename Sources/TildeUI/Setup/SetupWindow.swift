import AppKit
import SwiftUI
import TildeInstaller

/// A permission of macOS that Tilde needs.
enum Permission {
    case screenRecording, accessibility

    /// Tilde has it. macOS gives Screen Recording to a process from its start only.
    var isAllowed: Bool {
        switch self {
        case .screenRecording: ScreenCapture.isAllowed
        case .accessibility: AXIsProcessTrusted()
        }
    }

    /// Shows the question of macOS, which puts Tilde in the permission's list and has its
    /// own button to System Settings. macOS shows the one of Screen Recording one time only.
    func ask() {
        switch self {
        case .screenRecording:
            CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
        }
    }

    /// Opens the permission's list in System Settings.
    func openSettings() {
        let pane = self == .screenRecording ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    /// The question and the list at once, for a menu item, which shows nothing else.
    func request() {
        ask()
        openSettings()
    }

    /// What a press on the permission's row in the checklist shows: the question the first
    /// time, the list after that.
    ///
    /// Screen Recording asks again with its list. Only the question puts Tilde in that list,
    /// and macOS keeps no entry when the question got no answer, such as when Tilde
    /// restarted under it. The call shows nothing when Tilde is in the list.
    func show(again: Bool) {
        if !again {
            ask()
        } else if self == .screenRecording {
            request()
        } else {
            openSettings()
        }
    }
}

/// A permission's row in the checklist, as a state machine. Every state has a result for
/// every event, so no order of presses, restarts and changes in System Settings leaves
/// the row without a next step.
struct PermissionStep: Equatable {
    enum State: Equatable {
        /// Off, and not asked for in this launch.
        case missing
        /// Asked for in this launch, and still off.
        case asked
        /// On in System Settings; macOS gives it to Tilde from its next start.
        case waitingForRestart
        /// Tilde has it.
        case allowed
    }

    /// What macOS says of the permission.
    enum Reading: Equatable {
        case off
        /// On in System Settings, but this process does not have it.
        case on
        case allowed
    }

    enum Event: Equatable {
        /// The user pressed the row's button.
        case press
        case read(Reading)
    }

    enum Effect: Equatable {
        /// Show the question of macOS or its list.
        case request
        case restart
        /// The user gave the permission that the row asked for.
        case granted
    }

    private(set) var state = State.missing

    mutating func handle(_ event: Event) -> Effect? {
        switch (state, event) {
        case (.asked, .read(.allowed)):
            state = .allowed
            return .granted
        case (_, .read(.allowed)):
            state = .allowed
            return nil
        case (.asked, .read(.on)):
            state = .waitingForRestart
            return .granted
        case (_, .read(.on)):
            state = .waitingForRestart
            return nil
        case (.allowed, .read(.off)), (.waitingForRestart, .read(.off)):
            // The user turned it off again.
            state = .missing
            return nil
        case (.missing, .read(.off)), (.asked, .read(.off)), (.allowed, .press):
            return nil
        case (.missing, .press), (.asked, .press):
            state = .asked
            return .request
        case (.waitingForRestart, .press):
            return .restart
        }
    }

    var row: SetupState {
        switch state {
        case .allowed: .ok
        case .missing: .action("Grant")
        case .asked: .working("Grant")
        case .waitingForRestart: .action("Restart")
        }
    }
}

/// The checklist of a new install: the two permissions, the agents and the first session.
/// macOS asks for nothing until the user presses a row's button.
@MainActor
final class SetupModel: ObservableObject {
    /// True from a new install until the user starts the first session from the checklist,
    /// or closes it. Tilde opens the checklist at launch while it is true.
    static let pendingKey = "SetupPending"

    /// Marks a new install, which has no saved mode, as one that has the checklist to do.
    static func isPending(in defaults: UserDefaults) -> Bool {
        if defaults.object(forKey: "LastMode") == nil, defaults.object(forKey: pendingKey) == nil {
            defaults.set(true, forKey: pendingKey)
        }
        return defaults.bool(forKey: pendingKey)
    }

    @Published private(set) var steps: [Permission: PermissionStep] = [
        .accessibility: PermissionStep(),
        .screenRecording: PermissionStep(),
    ]
    let setup: AgentSetup
    /// The start shortcut as key caps, such as "⌃⌃".
    let startShortcut: () -> String
    private let read: (Permission) -> Bool
    /// Whether Screen Recording is on in System Settings now: `ScreenCapture.isSwitchedOn`.
    private let isSwitchedOn: () async -> Bool
    /// Shows the question of macOS or the list in System Settings: `Permission.show`.
    private let request: (Permission, _ again: Bool) -> Void
    private let defaults: UserDefaults
    /// The permissions that the user asked for from the checklist, by name.
    static let askedKey = "SetupAskedPermissions"
    private let onResult: (InstallResult) -> Void
    private let onRestart: () -> Void
    private let onStart: () -> Void
    /// Brings the checklist back to the front.
    private let onGranted: () -> Void

    init(
        setup: AgentSetup, startShortcut: @escaping () -> String,
        defaults: UserDefaults, read: @escaping (Permission) -> Bool = \.isAllowed,
        isSwitchedOn: @escaping () async -> Bool = ScreenCapture.isSwitchedOn,
        request: @escaping (Permission, Bool) -> Void = { permission, again in permission.show(again: again) },
        onResult: @escaping (InstallResult) -> Void = { _ in }, onRestart: @escaping () -> Void = {}, onStart: @escaping () -> Void = {},
        onGranted: @escaping () -> Void = {}
    ) {
        self.setup = setup
        self.startShortcut = startShortcut
        self.read = read
        self.isSwitchedOn = isSwitchedOn
        self.request = request
        self.defaults = defaults
        self.onResult = onResult
        self.onRestart = onRestart
        self.onStart = onStart
        self.onGranted = onGranted
        // The rows of the permissions that Tilde has are done from the first frame.
        for permission in [Permission.accessibility, .screenRecording] where read(permission) {
            send(.read(.allowed), to: permission)
        }
    }

    /// Reads the permissions again: macOS does not say when the user changes one.
    func refresh() async {
        send(.read(read(.accessibility) ? .allowed : .off), to: .accessibility)
        send(.read(await screenRecordingReading()), to: .screenRecording)
    }

    private func screenRecordingReading() async -> PermissionStep.Reading {
        if read(.screenRecording) {
            return .allowed
        }
        // ScreenCaptureKit only after the question of macOS: before it, the call can show
        // the question itself.
        let hasAsked = defaults.stringArray(forKey: Self.askedKey)?.contains(String(describing: Permission.screenRecording)) == true
        guard hasAsked, await isSwitchedOn() else {
            return .off
        }
        return .on
    }

    var accessibility: SetupState {
        steps[.accessibility]!.row
    }

    var screenRecording: SetupState {
        steps[.screenRecording]!.row
    }

    /// The user asked for Screen Recording or turned it on in this launch: a quit now is
    /// the restart that gives it to Tilde.
    var awaitsScreenRecording: Bool {
        let state = steps[.screenRecording]!.state
        return state == .asked || state == .waitingForRestart
    }

    /// Done when one agent app has Tilde; the user can go on without.
    var agents: SetupState {
        let rows = setup.foundRows
        if rows.isEmpty {
            return .notApplicable("None found")
        }
        return rows.contains { setup.status(of: $0) == .installed } ? .ok : .action("Connect")
    }

    var agentNames: String {
        let names = setup.foundRows.map(\.name)
        return names.isEmpty ? "No agent apps on this Mac" : names.joined(separator: ", ")
    }

    func grantAccessibility() {
        send(.press, to: .accessibility)
    }

    func grantScreenRecording() {
        send(.press, to: .screenRecording)
    }

    private func send(_ event: PermissionStep.Event, to permission: Permission) {
        var step = steps[permission]!
        let effect = step.handle(event)
        if step != steps[permission] {
            steps[permission] = step
        }

        switch effect {
        case .request: ask(for: permission)
        case .restart: onRestart()
        // The user is in System Settings: Tilde comes back with the next step.
        case .granted: onGranted()
        case nil: break
        }
    }

    private func ask(for permission: Permission) {
        let name = String(describing: permission)
        let asked = defaults.stringArray(forKey: Self.askedKey) ?? []
        request(permission, asked.contains(name))
        if !asked.contains(name) {
            defaults.set(asked + [name], forKey: Self.askedKey)
        }
    }

    func connectAgents() {
        onResult(setup.install(setup.foundRows))
    }

    func start() {
        onStart()
    }
}

/// The checklist: Tilde's icon and a title over four rows, flat on the window, with no card.
/// Every row's status has the same width, so the buttons are one size and in one column.
struct SetupView: View {
    @ObservedObject var model: SetupModel
    @ObservedObject private var setup: AgentSetup
    private let icon: NSImage

    /// `icon`: the app's.
    init(model: SetupModel, icon: NSImage = NSApp.applicationIconImage) {
        self.model = model
        self.icon = icon
        setup = model.setup
    }

    static let width: CGFloat = 480

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            Text("Set up Tilde")
                .font(.system(size: 20, weight: .semibold))
                .padding(.top, 10)
                .padding(.bottom, 18)

            row("Accessibility", "Element details in native apps", model.accessibility, model.grantAccessibility)
            SettingsDivider()
            row("Screen Recording", "Screenshots of any app. Needs a restart of Tilde.", model.screenRecording, model.grantScreenRecording)
            SettingsDivider()
            row("Agents", model.agentNames, model.agents, model.connectAgents)
            SettingsDivider()
            row("First session", "Press \(model.startShortcut()) in any app. The HUD offers a short tour.", .action("Start"), model.start)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(width: Self.width)
        // The colour goes under the title bar too; the rows stay below it.
        .background(SettingsColors.card.ignoresSafeArea())
        // The buttons of Settings.
        .buttonStyle(SettingsButtonStyle())
        .buttonBorderShape(.roundedRectangle(radius: 8))
        .controlSize(.large)
        .task {
            await setup.load()
        }
    }

    private func row(_ title: String, _ subtitle: String, _ state: SetupState, _ action: @escaping () -> Void) -> some View {
        SettingsRow(title: title, subtitle: subtitle) {
            status(state, action)
                .frame(width: 88)
        }
    }

    @ViewBuilder
    private func status(_ state: SetupState, _ action: @escaping () -> Void) -> some View {
        switch state {
        case .action(let title):
            Button(action: action) {
                Text(title)
                    .frame(maxWidth: .infinity)
            }
        case .working(let title):
            // A press shows the question or the list again, for a user who closed it.
            Button(action: action) {
                ZStack {
                    Text(title).opacity(0)
                    ProgressView().controlSize(.small)
                }
                .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(title)
        case .ok, .error, .notApplicable:
            SetupStatus(state: state, action: action)
        }
    }
}

/// The window of the checklist.
@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
    private let model: SetupModel
    private let defaults: UserDefaults
    private var window: NSWindow?
    private var refreshTask: Task<Void, Never>?
    /// The user closed the checklist or started the first session from it in this launch:
    /// it does not open by itself again before the next launch.
    private(set) var wasDismissed = false

    init(model: SetupModel, defaults: UserDefaults) {
        self.model = model
        self.defaults = defaults
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        startPolling()
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startPolling() {
        guard refreshTask == nil else {
            return
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.model.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The checklist is done with when the user closes it: by its close button here, or by
    /// Start. A quit closes the window too and leaves the checklist to do, so that Tilde
    /// opens it again after the restart that Screen Recording needs.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismiss()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        NSApp.titledWindowWillClose(window)
    }

    /// Start: the checklist is done with, and closes.
    func finish() {
        dismiss()
        window?.close()
    }

    private func dismiss() {
        wasDismissed = true
        defaults.set(false, forKey: SetupModel.pendingKey)
    }

    /// The user asked for Screen Recording in this launch and has the checklist to do: a
    /// quit now is the restart that macOS asks for, from Tilde's button or from the
    /// "Quit & Reopen" of System Settings, which does not always open the app again.
    var reopensAfterQuit: Bool {
        model.awaitsScreenRecording && !wasDismissed && defaults.bool(forKey: SetupModel.pendingKey)
    }

    /// Opens Tilde again when this process has ended. An app that macOS has opened again by
    /// then only comes to the front.
    static func reopenAfterQuit() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier)]
        try? task.run()
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingView(rootView: SetupView(model: model))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false
        )
        // The view is laid out below the title bar, which is part of the content here.
        let titleBar = window.frame.height - window.contentLayoutRect.height
        window.setContentSize(NSSize(width: hosting.fittingSize.width, height: hosting.fittingSize.height + titleBar))
        window.title = "Set up Tilde"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = hosting
        window.center()
        return window
    }
}
