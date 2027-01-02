#if canImport(UIKit)
import Foundation
import PigeonKit
@testable import PigeonUI
import SnapshotTesting
import StandInCore
import SwiftUI
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct Screens {
    static let directory = URL(filePath: "../../build/screens", relativeTo: URL(filePath: #filePath))
    static let styles: [(String, UIUserInterfaceStyle)] = [("light", .light), ("dark", .dark)]

    init() {
        drawTitlesInTheLabelColourTheSnapshotCannotTint()
    }

    private func drawTitlesInTheLabelColourTheSnapshotCannotTint() {
        UINavigationBar.appearance().titleTextAttributes = [.foregroundColor: UIColor.label]
    }

    @Test func welcome() async throws {
        try await shoot("welcome", Welcome { _ in })
    }

    @Test func address() async throws {
        try await shoot("address", AddressForm { _ in })
    }

    @Test func computers() async throws {
        var pairings = Pairings()
        pairings.pair(Computer(pairing: URL(string: "pigeon://pair?address=100.101.102.104%3A8780&name=laptop")!)!)
        pairings.pair(Computer(pairing: URL(string: "pigeon://pair?address=100.101.102.103%3A8780&name=desktop")!)!)
        try await shoot("computers", ComputerList(pairings: .constant(pairings)))
    }

    @Test func sessions() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        var seen = try Seen(since: Date("2026-10-29T21:00:00Z", strategy: .iso8601))
        try seen.look(at: "compaction", at: Date("2026-10-29T21:10:00Z", strategy: .iso8601))
        try await shoot("sessions", SessionList(store: store, seen: seen) { _ in })
    }

    @Test func sessionsEmpty() async throws {
        let (store, running) = try await connected(to: StandInCore(empty: true))
        defer { running.cancel() }
        try await shoot("sessions-empty", SessionList(store: store, seen: Seen()) { _ in })
    }

    @Test func archived() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        try await shoot("archived", ArchivedList(store: store, seen: Seen()))
    }

    @Test func archivedEmpty() async throws {
        let (store, running) = try await connected(to: StandInCore(empty: true))
        defer { running.cancel() }
        try await shoot("archived-empty", ArchivedList(store: store, seen: Seen()))
    }

    @Test(arguments: [
        "streaming", "thinking", "tool-running", "tool-failed", "error", "compaction", "retrying", "photo", "tool-image",
        "select", "confirm", "input", "editor", "shell", "letters",
    ])
    func conversation(state: String) async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open(state)
        await store.refreshStatus(state)
        await store.loadPicture("sunset", in: state)
        try await shoot(state, ConversationView(store: store, id: state))
    }

    @Test(arguments: ["levels", "levels-running", "tool-image"], Display.Level.allCases)
    func displayLevels(state: String, level: Display.Level) async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open(state)
        await store.refreshStatus(state)
        await store.loadPicture("sunset", in: state)
        var display = Display()
        display.thinking = level
        display.tools = level
        display.letters = level
        let defaults = try #require(UserDefaults(suiteName: "\(state)-\(level.rawValue)"))
        defaults.set(display.rawValue, forKey: Display.key)
        try await shoot("\(state)-\(level.rawValue)", ConversationView(store: store, id: state).defaultAppStorage(defaults))
    }

    @Test func displaySettings() async throws {
        var display = Display()
        display.tools = .short
        display.letters = .hidden
        try await shoot("display-settings", DisplaySettings(display: .constant(display)))
    }

    @Test func asleep() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("019a3c51")
        await store.refreshStatus("019a3c51")
        try await shoot("asleep", ConversationView(store: store, id: "019a3c51"))
    }

    @Test func shellRunning() async throws {
        let (store, running) = try await connected(to: StandInCore(shellFinishes: false))
        defer { running.cancel() }
        await store.open("shell")
        Task { await store.bash("swift build", in: "shell") }
        try await until { store.conversations["shell"]?.shell?.output.isEmpty == false }
        try await shoot("shell-running", ConversationView(store: store, id: "shell"))
    }

    @Test func shellDraft() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("shell")
        let draft = Draft(text: "!git log --oneline -5", recorder: StandInRecorder()) { try await store.transcribe($0) }
        try await shoot("shell-draft", ConversationView(store: store, id: "shell", draft: draft))
    }

    @Test func commands() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("compaction")
        await store.loadCommands("compaction")
        let draft = Draft(text: "/", recorder: StandInRecorder()) { try await store.transcribe($0) }
        try await shoot("commands", ConversationView(store: store, id: "compaction", draft: draft))
    }

    @Test func composer() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("compaction")
        await store.loadCommands("compaction")
        await store.setModel(Model(provider: "ollama", id: "mistral-v4.1-small:cloud"), in: "compaction")
        await store.refreshStatus("compaction")
        try await shoot("composer", ConversationView(store: store, id: "compaction"))
    }

    @Test func sessionControls() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.loadModels("compaction")
        await store.refreshStatus("compaction")
        try await shoot("session-controls", SessionControls(store: store, id: "compaction"))
    }

    @Test func terminalSessionControls() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.refreshStatus("tool-running")
        try await shoot("session-controls-terminal", SessionControls(store: store, id: "tool-running"))
    }

    @Test func terminalShellDraft() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("tool-running")
        await store.refreshStatus("tool-running")
        let draft = Draft(text: "!git status", recorder: StandInRecorder()) { try await store.transcribe($0) }
        try await shoot("terminal-shell-draft", ConversationView(store: store, id: "tool-running", draft: draft))
    }

    @Test func steering() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("steering")
        let draft = Draft(text: "Skip the screenshots for now.", recorder: StandInRecorder()) { try await store.transcribe($0) }
        try await shoot("steering", ConversationView(store: store, id: "steering", draft: draft))
    }

    @Test func theConversationRedrawsWhenASteerQueuedDuringAToolCallIsDelivered() async throws {
        let core = StandInCore()
        let (store, running) = try await connected(to: core)
        defer { running.cancel() }
        await store.open("steering")
        let window = hosting(ConversationView(store: store, id: "steering"))
        core.emit([
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"swift test"}}],"stopReason":"toolUse","timestamp":1761769747000}}"#,
            #"{"type":"tool_execution_start","toolCallId":"call_1"}"#,
        ], in: "steering")
        try await until { store.conversations["steering"]?.running == ["call_1"] }
        window.layoutIfNeeded()
        core.emit([
            #"{"type":"tool_execution_end","toolCallId":"call_1"}"#,
            #"{"type":"message_end","message":{"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":"ok"}],"isError":false,"timestamp":1761769748000}}"#,
            #"{"type":"queue_update","steering":[],"followUp":["Then run the Kit tests."]}"#,
            #"{"type":"message_start","message":{"role":"user","content":"Mention the canImport guards too.","timestamp":1761769749000}}"#,
            #"{"type":"message_end","message":{"role":"user","content":"Mention the canImport guards too.","timestamp":1761769749000}}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[],"stopReason":"pending","timestamp":1761769750000}}"#,
        ], in: "steering")
        try await until { store.conversations["steering"]?.messages.count == 4 }
        window.layoutIfNeeded()
    }

    @Test func draftWithAttachments() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("compaction")
        let draft = Draft(
            text: "What is wrong with this screen?",
            images: [StandInCore.picture, StandInCore.picture],
            recorder: StandInRecorder()
        ) { try await store.transcribe($0) }
        try await shoot("draft-attachments", ConversationView(store: store, id: "compaction", draft: draft))
    }

    @Test func recording() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        await store.open("compaction")
        let draft = Draft(recorder: StandInRecorder()) { try await store.transcribe($0) }
        await draft.record()
        try await shoot("recording", ConversationView(store: store, id: "compaction", draft: draft))
    }

    @Test func transcribing() async throws {
        let (store, running) = try await connected(to: StandInCore(transcription: .pending))
        defer { running.cancel() }
        await store.open("compaction")
        let draft = Draft(recorder: StandInRecorder()) { try await store.transcribe($0) }
        await draft.record()
        Task { await draft.finish() }
        try await until { draft.voice == .transcribing }
        try await shoot("transcribing", ConversationView(store: store, id: "compaction", draft: draft))
    }

    @Test func transcriptionFailed() async throws {
        let core = StandInCore(transcription: .failure(
            "transcribing at http://127.0.0.1:8000/v1/audio/transcriptions: 500 CUDA out of memory"
        ))
        let (store, running) = try await connected(to: core)
        defer { running.cancel() }
        await store.open("compaction")
        let draft = Draft(recorder: StandInRecorder()) { try await store.transcribe($0) }
        await draft.record()
        await draft.finish()
        try await shoot("transcription-failed", ConversationView(store: store, id: "compaction", draft: draft))
    }

    @Test func lostConnection() async throws {
        let core = StandInCore()
        let (store, running) = try await connected(to: core)
        defer { running.cancel() }
        await store.open("tool-failed")
        core.reachable = false
        core.close()
        try await until { store.link == .offline && store.failure != nil }
        try await shoot("lost-connection", ConversationView(store: store, id: "tool-failed"))
    }

    @Test func mismatched() async throws {
        let store = Store(core: CoreClient(transport: StandInCore(speaks: CoreClient.protocolVersion + 1)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .mismatched }
        try await shoot("mismatched", SessionList(store: store, seen: Seen()) { _ in })
    }

    @Test func expiring() async throws {
        let (store, running) = try await connected(to: StandInCore())
        defer { running.cancel() }
        let provision = Provision(expires: .now + 1.5 * 86400)
        try await shoot("expiring", SessionList(store: store, seen: Seen()) { _ in }.environment(\.provision, provision))
    }

    @Test func expiringLostConnection() async throws {
        let core = StandInCore()
        let (store, running) = try await connected(to: core)
        defer { running.cancel() }
        await store.open("tool-failed")
        core.reachable = false
        core.close()
        try await until { store.link == .offline && store.failure != nil }
        let provision = Provision(expires: .now + 0.5 * 86400)
        try await shoot(
            "expiring-lost-connection",
            ConversationView(store: store, id: "tool-failed").environment(\.provision, provision)
        )
    }

    private func connected(to core: StandInCore) async throws -> (Store, Task<Void, Never>) {
        let store = Store(core: CoreClient(transport: core))
        let running = Task { await store.run() }
        try await until { store.link == .online }
        return (store, running)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "the condition never held")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func hosting(_ screen: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: NavigationStack { screen })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func shoot(_ name: String, _ screen: some View) async throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        for (suffix, style) in Self.styles {
            let image = await render(NavigationStack { screen }.tint(.pigeon), style)
            try #require(image.pngData()).write(to: Self.directory.appending(path: "\(name)-\(suffix).png"))
        }
    }

    private func render<Screen: View>(_ view: Screen, _ style: UIUserInterfaceStyle) async -> UIImage {
        let device = ViewImageConfig.iPhone13Pro
        let traits = device.traits.modifyingTraits { $0.userInterfaceStyle = style }
        let strategy = Snapshotting<Screen, UIImage>.image(layout: .device(config: device), traits: traits)
        return await withCheckedContinuation { continuation in
            strategy.snapshot(view).run { continuation.resume(returning: $0) }
        }
    }
}
#endif
