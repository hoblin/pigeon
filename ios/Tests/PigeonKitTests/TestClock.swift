import Synchronization

final class TestClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleeper: (deadline: Instant, wake: CheckedContinuation<Void, Error>)?
        var watcher: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                let (cancelled, watcher) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
                    guard !Task.isCancelled else { return (true, nil) }
                    precondition(state.sleeper == nil, "TestClock holds one sleeper at a time")
                    state.sleeper = (deadline, wake)
                    let watcher = state.watcher
                    state.watcher = nil
                    return (false, watcher)
                }
                if cancelled { wake.resume(throwing: CancellationError()) }
                watcher?.resume()
            }
        } onCancel: {
            let wake = state.withLock { state -> CheckedContinuation<Void, Error>? in
                let wake = state.sleeper?.wake
                state.sleeper = nil
                return wake
            }
            wake?.resume(throwing: CancellationError())
        }
    }

    func advance() async throws -> Duration {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (watcher: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { state -> Bool in
                    guard state.sleeper == nil, !Task.isCancelled else { return true }
                    state.watcher = watcher
                    return false
                }
                if ready { watcher.resume() }
            }
        } onCancel: {
            let watcher = state.withLock { state -> CheckedContinuation<Void, Never>? in
                let watcher = state.watcher
                state.watcher = nil
                return watcher
            }
            watcher?.resume()
        }
        let woken = state.withLock { state -> (Duration, CheckedContinuation<Void, Error>)? in
            guard let sleeper = state.sleeper else { return nil }
            let pause = state.now.duration(to: sleeper.deadline)
            state.now = sleeper.deadline
            state.sleeper = nil
            return (pause, sleeper.wake)
        }
        guard let (pause, wake) = woken else { throw CancellationError() }
        wake.resume()
        return pause
    }
}
