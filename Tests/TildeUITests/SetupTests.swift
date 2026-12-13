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
        var readings: [Permission: PermissionStep.Reading] = [:]
        var restarts = 0
        var starts = 0
        var grants = 0
    }

    private func model(_ calls: Calls) throws -> SetupModel {
        SetupModel(
            setup: try Fixtures.agentSetup(), startShortcut: { "⌃⌃" }, defaults: calls.defaults,
            read: { calls.readings[$0] == .allowed },
            isSwitchedOn: { calls.readings[.screenRecording] == .on },
            request: { permission, again in
                calls.requested.append(permission)
                calls.again.append(again)
            },
            onRestart: { calls.restarts += 1 }, onStart: { calls.starts += 1 },
            onGranted: { calls.grants += 1 }
        )
    }

    /// Nothing is asked of macOS until the user presses a row's button.
    @Test func eachPermissionIsAskedForByItsButtonOnly() async throws {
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
        calls.readings = [.accessibility: .allowed]
        await model.refresh()
        #expect(model.accessibility == .ok)
        // Given after the press: Tilde comes to the front, one time.
        #expect(calls.grants == 1)
        await model.refresh()
        #expect(calls.grants == 1)
    }

    /// macOS gives Screen Recording from the app's next start. The row waits with a spinner
    /// until the user turns it on in System Settings; only then its button restarts Tilde.
    @Test func screenRecordingOffersTheRestartWhenItIsOn() async throws {
        let calls = Calls()
        let model = try model(calls)
        model.grantScreenRecording()
        #expect(calls.requested == [.screenRecording])
        #expect(model.screenRecording == .working("Grant"))

        // A press while it waits shows the list again, for a user who closed it.
        model.grantScreenRecording()
        #expect(calls.requested == [.screenRecording, .screenRecording])
        #expect(calls.again == [false, true])
        #expect(calls.restarts == 0)

        calls.readings = [.screenRecording: .on]
        await model.refresh()
        #expect(model.screenRecording == .action("Restart"))
        #expect(calls.grants == 0)
        model.grantScreenRecording()
        #expect(calls.restarts == 1)

        calls.readings = [.screenRecording: .allowed]
        await model.refresh()
        #expect(model.screenRecording == .ok)
    }

    /// A restart under the question of macOS leaves the row at its start, and the button
    /// asks macOS again: the row never offers a restart for a permission that is off.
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
        var step = PermissionStep()
        #expect(step.handle(.read(.off)) == nil)
        #expect(step.state == .missing)
        #expect(step.handle(.press) == .request)
        #expect(step.state == .asked)
        #expect(step.handle(.read(.off)) == nil)
        #expect(step.handle(.press) == .request)
        #expect(step.state == .asked)

        #expect(step.handle(.read(.on)) == nil)
        #expect(step.state == .waitingForRestart)
        #expect(step.handle(.press) == .restart)
        // The user turned it off again.
        #expect(step.handle(.read(.off)) == nil)
        #expect(step.row == .action("Grant"))

        // On in System Settings with no press, such as from the list's own switch.
        #expect(step.handle(.read(.on)) == nil)
        #expect(step.row == .action("Restart"))
        #expect(step.handle(.read(.allowed)) == nil)
        #expect(step.state == .allowed)
        // Given after the press: the effect that brings Tilde to the front.
        var asked = PermissionStep()
        #expect(asked.handle(.press) == .request)
        #expect(asked.handle(.read(.allowed)) == .granted)
        #expect(asked.handle(.read(.allowed)) == nil)
        #expect(step.handle(.press) == nil)
        #expect(step.handle(.read(.off)) == nil)
        #expect(step.state == .missing)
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

    /// A relaunch with a prior asked key does not poll ScreenCaptureKit until the user clicks
    /// Grant in this launch, and quitting while asked does not reopen Tilde unexpectedly.
    @Test func reopenOnlyOnWaitingForRestartAndNoUnpromptedScreenCapturePoll() async throws {
        var polls = 0
        let defaults = MemoryDefaults()
        defaults.set(["screenRecording"], forKey: SetupModel.askedKey)
        let model = SetupModel(
            setup: try Fixtures.agentSetup(), startShortcut: { "⌃⌃" }, defaults: defaults,
            read: { _ in false },
            isSwitchedOn: {
                polls += 1
                return true
            },
            request: { _, _ in }
        )
        let window = SetupWindow(model: model, defaults: defaults)
        await model.refresh()
        #expect(polls == 0)
        #expect(!window.reopensAfterQuit)

        model.grantScreenRecording()
        #expect(!window.reopensAfterQuit)
        await model.refresh()
        #expect(polls == 1)
        #expect(model.screenRecording == .action("Restart"))
        // Quitting with ⌘Q while waiting for restart must not relaunch Tilde; only Restart does.
        #expect(!window.reopensAfterQuit)
    }
}
