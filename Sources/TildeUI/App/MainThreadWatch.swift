import Foundation
import os

/// Logs when the main thread does not answer for a noticeable time, with how long, from a
/// background queue: `log show --predicate "category == \"stall\""` gives the numbers.
/// It asks ten times a second, so it runs only while a session is on screen: an app with
/// nothing to do must not wake.
enum MainThreadWatch {
    private struct State {
        var timer: DispatchSourceTimer?
        var askedAt: Date?
        var generation = 0
    }

    private static let log = Logger(subsystem: "dev.tilde.app", category: "stall")
    private static let queue = DispatchQueue(label: "tilde.main-thread-watch", qos: .utility)
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func start() {
        queue.async {
            let source = state.withLock { state -> DispatchSourceTimer? in
                guard state.timer == nil else {
                    return nil
                }
                let created = DispatchSource.makeTimerSource(queue: queue)
                state.timer = created
                return created
            }
            guard let source else {
                return
            }
            source.schedule(deadline: .now() + 1, repeating: 0.25, leeway: .milliseconds(50))
            source.setEventHandler(handler: ask)
            source.resume()
        }
    }

    static func stop() {
        queue.async {
            let timer = state.withLock { state -> DispatchSourceTimer? in
                let old = state.timer
                state.timer = nil
                state.askedAt = nil
                state.generation += 1
                return old
            }
            timer?.cancel()
        }
    }

    private static func ask() {
        let asked = Date()
        let runGen = state.withLock { state -> Int? in
            guard state.timer != nil, state.askedAt == nil else {
                return nil
            }
            state.askedAt = asked
            return state.generation
        }
        guard let runGen else {
            return
        }
        DispatchQueue.main.async {
            let waited = Date().timeIntervalSince(asked)
            state.withLock { state in
                if state.generation == runGen {
                    state.askedAt = nil
                }
            }
            if waited > 0.1 {
                log.notice("main thread stalled \(Int(waited * 1000), privacy: .public) ms")
            }
        }
    }
}
