import PigeonKit
import StandInCore
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StoreTests {
    let core = StandInCore()
    let clock = TestClock()
    let store: Store

    init() {
        store = Store(core: CoreClient(transport: core), clock: clock)
    }

    @Test func staysOfflineAndSaysWhyWhilePigeondIsUnreachable() async throws {
        core.reachable = false
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.failure != nil }
        #expect(store.failure == "pigeond is unreachable")
        #expect(store.link == .offline)
        await store.send("hello", to: "streaming")
        #expect(store.error == "not connected")
        #expect(store.directories.isEmpty)
    }

    @Test func tellsToUpdatePigeondWhenItPredatesTheHandshake() async throws {
        core.speaks = nil
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .mismatched }
        #expect(store.failure == "pigeond is older than this app: it speaks protocol 0, this app speaks 1. Update pigeond on the computer.")
        #expect(store.directories.isEmpty)
    }

    @Test func tellsToUpdateTheAppWhenPigeondIsNewer() async throws {
        core.speaks = CoreClient.protocolVersion + 1
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .mismatched }
        #expect(store.failure == "pigeond is newer than this app: it speaks protocol 2, this app speaks 1. Update the app.")
        #expect(store.directories.isEmpty)
    }

    @Test func connectsOnceTheProtocolsMatchAgain() async throws {
        core.speaks = CoreClient.protocolVersion + 1
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .mismatched }
        core.speaks = CoreClient.protocolVersion
        _ = try await clock.advance()
        try await until { store.link == .online }
        #expect(store.failure == nil)
    }

    @Test func forgetsWhyItWasOfflineOnceConnected() async throws {
        core.reachable = false
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.failure != nil }
        core.reachable = true
        _ = try await clock.advance()
        try await until { store.link == .online }
        #expect(store.failure == nil)
    }
}

@MainActor
func until(
    _ condition: () -> Bool, seconds: Double = 10, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "the condition never held", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(20))
    }
}
