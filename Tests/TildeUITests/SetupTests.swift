@testable import TildeUI
import TildeCore
import Testing

/// The checklist of a new install: what each row offers, and when Tilde opens it.
@MainActor
struct SetupTests {
    private final class Calls {
        var requested: [Permission] = []
        var again: [Bool] = []
        let defaults = MemoryDefaults()
        var allowed: Set<Permission> = []
        var restarts = 0
        var starts = 0
    }

    private func model(_ calls: Calls) throws -> SetupModel {
        SetupModel(
            setup: try Fixtures.agentSetup(), startShortcut: { "⌃⌃" }, defaults: calls.defaults,
            read: { calls.allowed.contains($0) },
            request: { permission, again in
                calls.requested.append(permission)
                calls.again.append(again)
            },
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
        // One thing shows for a click: the question the first time, the list after that,
        // also in a later launch.
        #expect(calls.again == [false])
        try self.model(calls).grantAccessibility()
        #expect(calls.again == [false, true])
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

    /// A restart under the question of macOS leaves the row at its start, and the button
    /// asks macOS again: the row never offers a restart for a permission nobody asked for.
    @Test func aRestartBeforeTheAnswerStartsTheRowAgain() throws {
        let calls = Calls()
        try model(calls).grantScreenRecording()

        let later = try model(calls)
        #expect(later.screenRecording == .action("Grant"))
        later.grantScreenRecording()
        #expect(calls.requested == [.screenRecording, .screenRecording])
        #expect(calls.again == [false, true])
        #expect(calls.restarts == 0)
    }

    /// Every state has a result for every event.
    @Test func aPermissionStepHasNoDeadEnd() {
        var step = PermissionStep(needsRestart: true)
        #expect(step.handle(.read(isAllowed: false)) == nil)
        #expect(step.state == .missing)
        #expect(step.handle(.press) == .request)
        #expect(step.state == .asked)
        #expect(step.handle(.read(isAllowed: false)) == nil)
        #expect(step.handle(.press) == .restart)
        #expect(step.state == .asked)
        #expect(step.handle(.read(isAllowed: true)) == nil)
        #expect(step.state == .allowed)
        #expect(step.handle(.press) == nil)
        // The user turned it off in System Settings.
        #expect(step.handle(.read(isAllowed: false)) == nil)
        #expect(step.row == .action("Grant"))

        var plain = PermissionStep(needsRestart: false)
        #expect(plain.handle(.press) == .request)
        #expect(plain.handle(.press) == .request)
        #expect(plain.row == .action("Grant"))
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
