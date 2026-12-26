import Foundation
@testable import PigeonKit
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CoreClientTests {
    let core = FakeCore()
    let client: CoreClient

    init() {
        client = CoreClient(transport: core)
    }

    @Test func sendsTheCommandWithItsIDAndSessionID() async throws {
        let reply = Task { try await client.request(.history(sessionID: "019a3d92")) }
        let request = try await core.nextRequest()
        #expect(request["id"] as? Int == 1)
        #expect(request["cmd"] as? String == "history")
        #expect(request["session_id"] as? String == "019a3d92")
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await reply.value
    }

    @Test(arguments: [
        (Command.close(sessionID: "s"), "close"),
        (.archive(sessionID: "s"), "archive"),
        (.restore(sessionID: "s"), "restore"),
        (.delete(sessionID: "s"), "delete"),
    ])
    func sendsTheSessionIDWithEachSessionCommand(_ command: Command, _ cmd: String) async throws {
        let reply = Task { try await client.request(command) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == cmd)
        #expect(request["session_id"] as? String == "s")
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await reply.value
    }

    @Test func sendsNoSessionIDForCommandsWithout() async throws {
        let reply = Task { try await client.request(.sessions) }
        let request = try await core.nextRequest()
        #expect(request.keys.sorted() == ["cmd", "id"])
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await reply.value
    }

    @Test func sendsTheDirectoryToStartIn() async throws {
        let reply = Task { try await client.request(.start(cwd: "/work/pigeon")) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "start")
        #expect(request["cwd"] as? String == "/work/pigeon")
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await reply.value
    }

    @Test func sendsThePromptTextToItsSessionWithoutImages() async throws {
        let reply = Task { try await client.request(.send(.prompt, sessionID: "019a3d92", text: "Run the tests.", images: [])) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "prompt")
        #expect(request["session_id"] as? String == "019a3d92")
        #expect(request["text"] as? String == "Run the tests.")
        #expect(request["images"] == nil)
        core.emit(#"{"id":1,"ok":true,"disposition":"started"}"#)
        _ = try await reply.value
    }

    @Test(arguments: [(Delivery.prompt, false, Delivery.prompt), (.prompt, true, .steer), (.followUp, true, .followUp)])
    func aPromptToPiAtWorkSteers(delivery: Delivery, busy: Bool, sent: Delivery) {
        #expect(delivery.when(busy: busy) == sent)
    }

    @Test(arguments: [(Delivery.prompt, "prompt"), (.steer, "steer"), (.followUp, "follow_up")])
    func sendsEachDeliveryAsItsCommandWithItsImagesInBase64(delivery: Delivery, command: String) async throws {
        let images = [Data([0x89, 0x50, 0x4E, 0x47]), Data([0xFF, 0xD8, 0xFF])]
        let reply = Task { try await client.request(.send(delivery, sessionID: "019a3d92", text: "Look.", images: images)) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == command)
        #expect(request["images"] as? [String] == ["iVBORw==", "/9j/"])
        core.emit(#"{"id":1,"ok":true,"disposition":"queued"}"#)
        _ = try await reply.value
    }

    @Test func answersADialogByItsIDWithExactlyOneChoice() async throws {
        let value = try await answer(.value("Allow"))
        #expect(value.keys.sorted() == ["cmd", "dialog_id", "id", "session_id", "value"])
        #expect(value["cmd"] as? String == "answer")
        #expect(value["dialog_id"] as? String == "9f2c")
        #expect(value["value"] as? String == "Allow")
        let confirmed = try await answer(.confirmed(false))
        #expect(confirmed.keys.sorted() == ["cmd", "confirmed", "dialog_id", "id", "session_id"])
        #expect(confirmed["confirmed"] as? Bool == false)
        let cancelled = try await answer(.cancelled)
        #expect(cancelled.keys.sorted() == ["cancelled", "cmd", "dialog_id", "id", "session_id"])
        #expect(cancelled["cancelled"] as? Bool == true)
    }

    private func answer(_ answer: Answer) async throws -> [String: Any] {
        let reply = Task { try await client.request(.answer(sessionID: "019a3d92", dialogID: "9f2c", answer)) }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        _ = try await reply.value
        return request
    }

    @Test func switchesTheModelByProviderAndID() async throws {
        let model = Model(provider: "anthropic", id: "claude-sonnet-4-5")
        let reply = Task { try await client.request(.setModel(sessionID: "019a3d92", model)) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "set_model")
        #expect(request["provider"] as? String == "anthropic")
        #expect(request["model_id"] as? String == "claude-sonnet-4-5")
        core.emit(#"{"id":1,"ok":true,"model":{"provider":"anthropic","id":"claude-sonnet-4-5"}}"#)
        _ = try await reply.value
    }

    @Test func compactsWithInstructionsOnlyWhenGiven() async throws {
        let plain = Task { try await client.request(.compact(sessionID: "019a3d92", instructions: nil)) }
        #expect(try await core.nextRequest().keys.sorted() == ["cmd", "id", "session_id"])
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await plain.value
        let focused = Task { try await client.request(.compact(sessionID: "019a3d92", instructions: "Keep the API")) }
        #expect(try await core.nextRequest()["instructions"] as? String == "Keep the API")
        core.emit(#"{"id":2,"ok":true}"#)
        _ = try await focused.value
    }

    @Test func runsAShellCommandInItsSession() async throws {
        let reply = Task { try await client.request(.bash(sessionID: "019a3d92", command: "git status")) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "bash")
        #expect(request["command"] as? String == "git status")
        core.emit(#"{"id":1,"ok":true,"output":"","exitCode":0,"cancelled":false,"truncated":false}"#)
        _ = try await reply.value
    }

    @Test func setsTheThinkingLevel() async throws {
        let reply = Task { try await client.request(.setThinkingLevel(sessionID: "019a3d92", level: "high")) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "set_thinking_level")
        #expect(request["level"] as? String == "high")
        core.emit(#"{"id":1,"ok":true}"#)
        _ = try await reply.value
    }

    @Test func sendsTheAudioToTranscribeInBase64WithoutASession() async throws {
        let reply = Task { try await client.request(.transcribe(audio: Data("RIFF".utf8))) }
        let request = try await core.nextRequest()
        #expect(request.keys.sorted() == ["audio", "cmd", "id"])
        #expect(request["cmd"] as? String == "transcribe")
        #expect(request["audio"] as? String == "UklGRg==")
        core.emit(#"{"id":1,"ok":true,"text":"hello"}"#)
        _ = try await reply.value
    }

    @Test func matchesRepliesToRequestsByIDInAnyOrder() async throws {
        let sessions = Task { try await client.request(.sessions, as: SessionsReply.self) }
        let sessionsID = try await core.nextRequest()["id"] as? Int
        let history = Task { try await client.request(.history(sessionID: "1"), as: HistoryReply.self) }
        let historyID = try await core.nextRequest()["id"] as? Int
        core.emit(#"{"id":\#(try #require(historyID)),"ok":true,"messages":[{"role":"user","content":"Hi"}]}"#)
        core.emit(#"{"id":\#(try #require(sessionsID)),"ok":true,"directories":[]}"#)
        #expect(try await history.value.messages.map(\.text) == ["Hi"])
        #expect(try await sessions.value.directories.isEmpty)
    }

    @Test func throwsTheCoreErrorWhenTheReplyIsNotOK() async throws {
        let reply = Task { try await client.request(.sessions) }
        _ = try await core.nextRequest()
        core.emit(#"{"id":1,"ok":false,"error":"session 019a3d92 is not open"}"#)
        await #expect(throws: CoreError("session 019a3d92 is not open")) { try await reply.value }
    }

    @Test func ignoresGarbageAndRepliesToNoPendingRequest() async throws {
        let reply = Task { try await client.request(.sessions) }
        _ = try await core.nextRequest()
        core.emit("garbage")
        core.emit(#"{"id":99,"ok":true}"#)
        core.emit(#"{"id":1,"ok":true,"directories":[]}"#)
        #expect(try await reply.value == Data(#"{"id":1,"ok":true,"directories":[]}"#.utf8))
    }

    @Test func deliversEventsWithTheirSessionAndPiRecord() async throws {
        var events: [Event] = []
        client.onEvent = { events.append($0) }
        core.emit(#"{"event":"pi","session_id":"019a3d92","pi":{"type":"agent_start"}}"#)
        core.emit(#"{"event":"closed","session_id":"019a3d92"}"#)
        #expect(events.map(\.event) == ["pi", "closed"])
        #expect(events.map(\.sessionId) == ["019a3d92", "019a3d92"])
        #expect(events.first?.pi?.type == "agent_start")
    }

    @Test func failsEveryPendingRequestWhenTheConnectionDrops() async throws {
        try await client.connect()
        let sessions = Task { try await client.request(.sessions) }
        let history = Task { try await client.request(.history(sessionID: "1")) }
        _ = try await core.nextRequest()
        _ = try await core.nextRequest()
        core.close()
        await #expect(throws: CoreError("connection lost")) { try await sessions.value }
        await #expect(throws: CoreError("connection lost")) { try await history.value }
    }

    @Test func failsAPendingRequestWithTheReasonTheConnectionDropped() async throws {
        try await client.connect()
        let sessions = Task { try await client.request(.sessions) }
        _ = try await core.nextRequest()
        core.drop(CoreError("App Transport Security blocked it"))
        await #expect(throws: CoreError("App Transport Security blocked it")) { try await sessions.value }
    }

    @Test func waitsForTheConnectionToDrop() async throws {
        try await client.connect()
        let dropped = Task { await client.untilDisconnected() }
        await Task.yield()
        core.close()
        #expect(await dropped.value == nil)
    }

    @Test func keepsWhyTheConnectionDroppedBeforeAnyoneWaited() async throws {
        try await client.connect()
        core.drop(CoreError("socket closed by pigeond"))

        #expect(await client.untilDisconnected() as? CoreError == CoreError("socket closed by pigeond"))
    }

    @Test func toldWhyTheConnectionDropped() async throws {
        try await client.connect()
        let dropped = Task { await client.untilDisconnected() }
        await Task.yield()
        core.drop(CoreError("socket closed by pigeond"))
        #expect(await dropped.value as? CoreError == CoreError("socket closed by pigeond"))
    }
}
