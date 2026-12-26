import Foundation
import PigeonKit
import StandInCore
import Testing

@MainActor
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["PIGEOND_URL"] != nil, "needs a running pigeond in PIGEOND_URL"),
    .timeLimit(.minutes(1))
)
struct LiveCoreTests {
    let environment = ProcessInfo.processInfo.environment

    @Test func drivesASessionThroughPigeondAndRebuildsItAfterTheConnectionDrops() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let prompt = environment["PIGEON_PROMPT"] ?? String(repeating: "A prompt longer than one WebSocket chunk. ", count: 300)
        let socket = Socket(url: url)
        let clock = TestClock()
        let store = Store(core: CoreClient(transport: socket), clock: clock)
        let running = Task { await store.run() }
        defer { running.cancel() }

        try await until { store.link == .online }
        #expect(store.error == nil)

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        await store.send(prompt, to: id)
        try await until({ store.conversations[id]?.messages.last?.role == .assistant && store.conversations[id]?.busy == false }, seconds: 50)
        await store.loadSessions()
        #expect(store.session(id)?.live == true)

        await store.send(environment["PIGEON_LONG_PROMPT"] ?? "wait", to: id)
        try await until { store.conversations[id]?.busy == true }
        await store.stop(id)
        try await until { store.conversations[id]?.busy == false }
        #expect(store.error == nil)
        #expect(store.conversations[id]?.messages.last?.stopReason == "aborted")

        let followed = try #require(store.conversations[id]?.snapshot)
        socket.close()
        try await until { store.link == .offline }
        _ = try await clock.advance()
        try await until { store.link == .online }
        #expect(store.error == nil)
        #expect(store.conversations[id]?.snapshot == followed)

        let fresh = Store(core: CoreClient(transport: Socket(url: url)))
        let reading = Task { await fresh.run() }
        defer { reading.cancel() }
        try await until { fresh.link == .online }
        await fresh.open(id)
        #expect(fresh.conversations[id]?.snapshot == followed)
    }

    @Test func startsASessionInAFolderUnderHomeGivenWithATilde() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let name = "pigeon-\(UUID().uuidString)"
        let folder = URL(fileURLWithPath: try #require(environment["HOME"])).appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let id = try #require(await store.start(in: "~/\(name)"), "\(store.error ?? "")")
        await store.loadSessions()
        let directory = store.directories.first { $0.sessions.contains { $0.id == id } }
        #expect(directory?.cwd == folder.resolvingSymlinksInPath().path)
    }

    @Test func opensAStoredSessionAsleepAndWakesItWithThePrompt() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let sessions = try #require(environment["PIGEON_SESSIONS"])
        let id = UUID().uuidString.lowercased()
        let file = [
            #"{"type":"session","version":3,"id":"\#(id)","timestamp":"2026-10-29T10:00:00.000Z","cwd":"\#(project)"}"#,
            #"{"type":"message","id":"a1","parentId":null,"timestamp":"2026-10-29T10:00:00.000Z","message":{"role":"user","content":"earlier","timestamp":1}}"#,
        ]
        try (file.joined(separator: "\n") + "\n").write(
            to: URL(fileURLWithPath: sessions).appending(path: "2026-10-29T10-00-00-000Z_\(id).jsonl"),
            atomically: true, encoding: .utf8
        )
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        await store.open(id)
        await store.loadSessions()
        #expect(store.error == nil)
        #expect(store.session(id)?.live == false)
        #expect(store.conversations[id]?.messages.map(\.text) == ["earlier"])

        await store.send("hello", to: id)
        try await until({ store.conversations[id]?.messages.last?.role == .assistant && store.conversations[id]?.busy == false }, seconds: 50)
        try await until { store.session(id)?.live == true }
        #expect(store.conversations[id]?.messages.map(\.text) == ["earlier", "hello", "echo: hello"])
    }

    @Test(arguments: ["wait", "run a tool"])
    func aReconnectMidRunWithASteerAndAFollowUpQueuedShowsWhatThePhoneThatStayedShows(_ prompt: String) async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let socket = Socket(url: url)
        let clock = TestClock()
        let store = Store(core: CoreClient(transport: socket), clock: clock)
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        await store.send(prompt, to: id)
        try await until { store.conversations[id]?.draft?.text == "Waiting" || store.conversations[id]?.running.isEmpty == false }
        await store.send("this instead", to: id, as: .steer)
        await store.send("then this", to: id, as: .followUp)
        try await until { store.conversations[id]?.steering == ["this instead"] && store.conversations[id]?.followUp == ["then this"] }

        let followed = try #require(store.conversations[id]?.snapshot)
        socket.close()
        try await until { store.link == .offline }
        _ = try await clock.advance()
        try await until { store.link == .online }
        #expect(store.conversations[id]?.snapshot == followed)

        let fresh = Store(core: CoreClient(transport: Socket(url: url)))
        let reading = Task { await fresh.run() }
        defer { reading.cancel() }
        try await until { fresh.link == .online }
        await fresh.open(id)
        #expect(fresh.conversations[id]?.snapshot == followed)
        await store.stop(id)
    }

    @Test func sendsAnImageThatComesBackInTheHistory() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        #expect(await store.send("Where is this?", images: [StandInCore.picture], to: id), "\(store.error ?? "")")
        try await until({ store.conversations[id]?.messages.last?.role == .assistant && store.conversations[id]?.busy == false }, seconds: 50)
        let sent = try #require(store.conversations[id]?.messages.first?.images.first?.reference)
        #expect(store.pictures[sent] == StandInCore.picture)

        let fresh = Store(core: CoreClient(transport: Socket(url: url)))
        let reading = Task { await fresh.run() }
        defer { reading.cancel() }
        try await until { fresh.link == .online }
        await fresh.open(id)
        #expect(fresh.conversations[id]?.messages.first?.images.map(\.reference) == [sent])
        await fresh.loadPicture(sent, in: id)
        #expect(fresh.pictures[sent] == StandInCore.picture)
    }

    @Test func anEditsDiffArrivesLiveAndInTheHistoryReadFromDisk() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        await store.send("edit a file", to: id)
        try await until({ store.conversations[id]?.messages.last?.text == "Edited" && store.conversations[id]?.busy == false }, seconds: 50)
        #expect(store.conversations[id]?.results["call-1"]?.diff?.lines.map(\.text) == [" 1 a", "-2 b", "+2 c"])

        await store.perform(.close, on: id)
        try await until { store.session(id)?.live == false }
        let fresh = Store(core: CoreClient(transport: Socket(url: url)))
        let reading = Task { await fresh.run() }
        defer { reading.cancel() }
        try await until { fresh.link == .online }
        await fresh.open(id)
        #expect(fresh.conversations[id]?.results["call-1"]?.diff?.lines.map(\.text) == [" 1 a", "-2 b", "+2 c"])
    }

    @Test func answersPisDialogsAcrossAReconnectAndRunsAShellCommand() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let socket = Socket(url: url)
        let clock = TestClock()
        let store = Store(core: CoreClient(transport: socket), clock: clock)
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        await store.send("ask", to: id)
        try await until { store.conversations[id]?.dialogs.first?.kind == .select }
        let select = try #require(store.conversations[id]?.dialogs.first)
        await store.answer(select.id, in: id, with: .value("b"))
        try await until({ store.conversations[id]?.messages.last?.text == "echo: b" && store.conversations[id]?.busy == false }, seconds: 50)
        #expect(store.conversations[id]?.dialogs.isEmpty == true)
        #expect(store.error == nil)

        await store.send("ask confirm", to: id)
        try await until { store.conversations[id]?.dialogs.first?.kind == .confirm }
        let confirm = try #require(store.conversations[id]?.dialogs.first)
        await store.answer(confirm.id, in: id, with: .confirmed(true))
        try await until({ store.conversations[id]?.messages.last?.text == "echo: confirmed true" && store.conversations[id]?.busy == false }, seconds: 50)

        await store.send("ask input", to: id)
        try await until { store.conversations[id]?.dialogs.first?.kind == .input }
        socket.close()
        try await until { store.link == .offline }
        _ = try await clock.advance()
        try await until { store.link == .online }
        let input = try #require(store.conversations[id]?.dialogs.first)
        #expect(input.placeholder == "a name")
        await store.answer(input.id, in: id, with: .cancelled)
        try await until({ store.conversations[id]?.messages.last?.text == "echo: cancelled" }, seconds: 50)
        #expect(store.conversations[id]?.dialogs.isEmpty == true)

        #expect(await store.bash("echo pigeon", in: id), "\(store.error ?? "")")
        let shell = try #require(store.conversations[id]?.messages.last)
        #expect(shell.role == .bashExecution)
        #expect(shell.command == "echo pigeon")
        #expect(shell.output == "pigeon\n")
        #expect(shell.exitCode == 0)
        #expect(store.conversations[id]?.shell == nil)
    }

    @Test func readsTheStatusAndCommandsAndSwitchesTheModelAndThinkingThroughPigeond() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }
        let id = try #require(await store.start(in: project), "\(store.error ?? "")")

        await store.refreshStatus(id)
        #expect(store.statuses[id]?.model?.id == "stand-in")
        #expect(store.statuses[id]?.thinkingLevel == "off")
        #expect(store.statuses[id]?.cost == 0.25)
        #expect(store.statuses[id]?.contextPercent == 30)

        await store.loadModels(id)
        #expect(store.statuses[id]?.levels == ["off", "low", "high"])
        let text = try #require(store.statuses[id]?.models.first { $0.id == "stand-in-text" })
        await store.setModel(text, in: id)
        await store.setThinkingLevel("high", in: id)
        await store.refreshStatus(id)
        #expect(store.statuses[id]?.model == text)
        #expect(store.statuses[id]?.thinkingLevel == "high")

        await store.loadCommands(id)
        #expect(store.commands[id]?.map(\.name) == ["skill:review", "fix-tests", "gate"])
        await store.compact(id, instructions: "keep the tests")
        #expect(store.error == nil)
    }

    @Test func closesArchivesRestoresAndDeletesASession() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let project = try #require(environment["PIGEON_PROJECT"])
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }
        let archived = { store.directories(archived: true).flatMap(\.sessions).map(\.id).contains($0) }
        let listed = { store.directories(archived: false).flatMap(\.sessions).map(\.id).contains($0) }

        let id = try #require(await store.start(in: project), "\(store.error ?? "")")
        await store.open(id)
        let answered = { store.conversations[id]?.messages.last?.role == .assistant && store.conversations[id]?.busy == false }
        await store.send("hello", to: id)
        try await until(answered, seconds: 50)

        await store.perform(.close, on: id)
        try await until { store.session(id)?.live == false }

        await store.send("wait", to: id)
        try await until { store.conversations[id]?.busy == true }
        await store.perform(.archive, on: id)
        #expect(store.error?.contains("finish or stop it first") == true)
        #expect(listed(id))
        await store.stop(id)
        try await until { store.conversations[id]?.busy == false }

        await store.perform(.archive, on: id)
        #expect(archived(id))
        #expect(!listed(id))
        try await until { store.session(id)?.live == false }

        await store.perform(.restore, on: id)
        #expect(listed(id))
        #expect(!archived(id))

        await store.perform(.archive, on: id)
        await store.send("hello again", to: id)
        try await until(answered, seconds: 50)
        await store.loadSessions()
        #expect(store.session(id)?.live == true)
        await store.perform(.delete, on: id)
        #expect(store.error == nil)
        try await until { store.session(id) == nil }
    }

    @Test func transcribesARecording() async throws {
        let url = try #require(URL(pigeond: environment["PIGEOND_URL"] ?? ""))
        let store = Store(core: CoreClient(transport: Socket(url: url)))
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await until { store.link == .online }

        let speech = URL(filePath: "../../../core/stand-in/whisper/speech.wav", relativeTo: URL(filePath: #filePath))
        #expect(try await !store.transcribe(Data(contentsOf: speech)).isEmpty)
    }
}
