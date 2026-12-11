@testable import TildeUI
import TildeCore
import Testing

/// The checklist of a new install: what each row offers, and when Tilde opens it.
@MainActor
struct SetupTests {
    private final class Calls {
        var requested: [Permission] = []
        var allowed: Set<Permission> = []
        var restarts = 0
        var starts = 0
    }

    private func model(_ calls: Calls) throws -> SetupModel {
        SetupModel(
            setup: try Fixtures.agentSetup(), startShortcut: { "⌃⌃" },
            read: { calls.allowed.contains($0) }, request: { calls.requested.append($0) },
            onRestart: { calls.restarts += 1 }, onStart: { calls.starts += 1 }
        )
    }

    /// Nothing is asked of macOS until the user presses a row's button.
    @Test func eachPermissionIsAskedForByItsButtonOnly() throws {
        let calls = Calls()
        let model = try model(calls)
        #expect(model.accessibility == .action("Grant"))
        #expect(model.screenRecording == .action("Grant"))
        #expect(calls.requested.isEmpty)

        model.grantAccessibility()
        #expect(calls.requested == [.accessibility])
        calls.allowed = [.accessibility]
        model.refresh()
        #expect(model.accessibility == .ok)
    }

    /// macOS gives Screen Recording from the app's next start: after the question, the
    /// row's button restarts Tilde.
    @Test func screenRecordingOffersTheRestartAfterItsQuestion() throws {
        let calls = Calls()
        let model = try model(calls)
        model.grantScreenRecording()
        #expect(calls.requested == [.screenRecording])
        #expect(model.screenRecording == .action("Restart"))
        #expect(calls.restarts == 0)

        model.grantScreenRecording()
        #expect(calls.requested == [.screenRecording])
        #expect(calls.restarts == 1)

        calls.allowed = [.screenRecording]
        model.refresh()
        #expect(model.screenRecording == .ok)
    }

    @Test func theAgentsRowIsDoneWhenOneAppHasTilde() throws {
        let model = try model(Calls())
        #expect(model.agents == .ok)
        #expect(model.agentNames.contains("Claude"))
    }

    /// A new install has the checklist to do until it is closed; a user from before it,
    /// who has a saved mode, never gets it.
    @Test func onlyANewInstallHasTheChecklistToDo() {
        let new = MemoryDefaults()
        #expect(SetupModel.isPending(in: new))
        new.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        #expect(SetupModel.isPending(in: new))
        new.set(false, forKey: SetupModel.pendingKey)
        #expect(!SetupModel.isPending(in: new))

        let old = MemoryDefaults()
        old.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        #expect(!SetupModel.isPending(in: old))
    }
}
