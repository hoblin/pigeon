import Foundation
import Observation
import PigeonKit
import Synchronization
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StoreEventTests {
    let core = FakeCore()
    let clock = TestClock()
    let store: Store

    init() {
        store = Store(core: CoreClient(transport: core), clock: clock)
    }

    @Test func aCompactionInAnOpenSessionReloadsItsHistory() async throws {
        try await open("s", messages: #"[{"role":"user","content":"Hi"}]"#)
        core.emit(pi("s", #"{"type":"compaction_end","reason":"threshold","aborted":false,"willRetry":false}"#))
        try await core.answer("resume", with: session("s"))
        try await core.answer("history", with: history(#"[{"role":"compactionSummary","summary":"Earlier."}]"#))
        try await until { store.conversations["s"]?.messages.first?.role == .compactionSummary }
    }

    @Test func anOpenedHistoryPairsToolCallsWithTheirResults() async throws {
        try await open("s", messages: #"[{"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":"boom"}],"isError":true}]"#)
        #expect(store.conversations["s"]?.results["call_1"]?.isError == true)
    }

    @Test func aCompactionInASessionNobodyOpenedOpensNothing() async throws {
        core.emit(pi("elsewhere", #"{"type":"compaction_end","reason":"threshold","aborted":false,"willRetry":false}"#))
        try await aMarkerCameBack()
        #expect(store.conversations.isEmpty)
    }

    @Test func leavingASessionStopsReopeningItButKeepsItsTranscript() async throws {
        try await open("s", messages: #"[{"role":"user","content":"Hi"}]"#)
        store.leave("s")
        core.emit(pi("s", #"{"type":"compaction_end","reason":"threshold","aborted":false,"willRetry":false}"#))
        try await aMarkerCameBack()
        #expect(store.conversations["s"]?.messages.map(\.text) == ["Hi"])
    }

    @Test func leavingRightAfterACompactionReopensNothing() async throws {
        try await open("s", messages: "[]")
        core.emit(pi("s", #"{"type":"compaction_end","reason":"threshold","aborted":false,"willRetry":false}"#))
        store.leave("s")
        try await aMarkerCameBack()
    }

    @Test func stoppingTheRunClosesTheConnectionWhileARequestWaits() async throws {
        let running = Task { await store.run() }
        _ = try await core.nextRequest()
        running.cancel()
        await running.value
        #expect(core.closed)
        #expect(store.link == .offline)
    }

    @Test func anArchivedSessionMovesToTheArchivedList() async throws {
        try await list(#"{"id":"s","live":false,"terminal":false},{"id":"t","live":false,"terminal":false}"#)

        let archiving = Task { await store.perform(.archive, on: "s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "archive")
        #expect(request["session_id"] as? String == "s")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"s","live":false,"terminal":false,"archived":true},{"id":"t","live":false,"terminal":false}]}]"#)
        #expect(await archiving.value)

        #expect(store.directories(archived: false).flatMap(\.sessions).map(\.id) == ["t"])
        #expect(store.directories(archived: true).flatMap(\.sessions).map(\.id) == ["s"])
    }

    @Test func aDirectoryWithNothingArchivedIsNotInTheArchivedList() async throws {
        try await list(#"{"id":"s","live":false,"terminal":false}"#)

        #expect(store.directories(archived: true).isEmpty)
        #expect(store.directories(archived: false).map(\.cwd) == ["/work"])
    }

    @Test func aRefusedDeleteSaysWhyAndKeepsTheList() async throws {
        try await list(#"{"id":"s","live":true,"terminal":true,"archived":true}"#)

        let deleting = Task { await store.perform(.delete, on: "s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "delete")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"session s runs in a terminal"}"#)
        #expect(await deleting.value == false)

        #expect(store.error == "session s runs in a terminal")
        #expect(core.sentNothing)
        #expect(store.directories(archived: true).flatMap(\.sessions).map(\.id) == ["s"])
    }

    @Test func aRestoredSessionMovesBackToTheMainList() async throws {
        try await list(#"{"id":"s","live":false,"terminal":false,"archived":true}"#)

        let restoring = Task { await store.perform(.restore, on: "s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "restore")
        #expect(request["session_id"] as? String == "s")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"s","live":false,"terminal":false}]}]"#)
        #expect(await restoring.value)

        #expect(store.directories(archived: false).flatMap(\.sessions).map(\.id) == ["s"])
        #expect(store.directories(archived: true).isEmpty)
    }

    @Test func closingASessionAsksPigeondAndLeavesTheReloadToTheClosedEvent() async throws {
        try await list(#"{"id":"s","live":true,"terminal":false}"#)

        let closing = Task { await store.perform(.close, on: "s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "close")
        #expect(request["session_id"] as? String == "s")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        #expect(await closing.value)

        #expect(core.sentNothing)
    }

    @Test func aClosedSessionStopsRunningAndTheListReloads() async throws {
        try await open("s", messages: "[]", streaming: true)
        #expect(store.conversations["s"]?.busy == true)
        core.emit(#"{"event":"closed","session_id":"s"}"#)
        #expect(store.conversations["s"]?.busy == false)
        try await core.answer("sessions", with: #""directories":[]"#)
    }

    @Test func aSecondOpenWhileTheFirstLoadsKeepsTheEventsThatArrive() async throws {
        let first = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        await store.open("s")
        core.emit(pi("s", #"{"type":"agent_start"}"#))
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]"))}"#)
        await first.value
        #expect(core.sentNothing)
        #expect(store.conversations["s"]?.busy == true)
    }

    @Test func aSessionHasNoConversationWhileItsHistoryLoads() async throws {
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        #expect(store.conversations["s"] == nil)
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]"))}"#)
        await opening.value
    }

    @Test func leavingWhileTheHistoryLoadsKeepsNoConversation() async throws {
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        store.leave("s")
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]"))}"#)
        await opening.value
        #expect(store.conversations["s"] == nil)
    }

    @Test func aSessionClosedWhileItsHistoryLoadsEndsUpStopped() async throws {
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        core.emit(#"{"event":"closed","session_id":"s"}"#)
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]", streaming: true))}"#)
        await opening.value
        #expect(store.conversations["s"]?.busy == false)
    }

    @Test func aPromptPigeondRefusesReportsFailure() async throws {
        let sending = Task { await store.send("hello", to: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"Agent is already processing"}"#)
        #expect(await sending.value == false)
        #expect(store.error == "Agent is already processing")
    }

    @Test func transcribingReturnsTheTextPigeondHeard() async throws {
        let transcribing = Task { try await store.transcribe(Data("RIFF".utf8)) }
        try await core.answer("transcribe", with: #""text":"Run the tests.""#)
        #expect(try await transcribing.value == "Run the tests.")
    }

    @Test func aFailedTranscriptionThrowsWithoutTouchingTheBanner() async throws {
        let transcribing = Task { try await store.transcribe(Data("RIFF".utf8)) }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"the audio must be 16 kHz mono 16-bit WAV"}"#)
        await #expect(throws: CoreError("the audio must be 16 kHz mono 16-bit WAV")) { try await transcribing.value }
        #expect(store.error == nil)
    }

    @Test func aDialogClosedElsewhereDisappears() async throws {
        try await open("s", messages: "[]", dialogs: "[\(select)]")
        #expect(store.conversations["s"]?.dialogs.map(\.id) == ["d1"])
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        #expect(store.conversations["s"]?.dialogs.isEmpty == true)
    }

    @Test func aDialogClosedWhileTheHistoryLoadsStaysClosed() async throws {
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]", dialogs: "[\(select)]"))}"#)
        await opening.value
        #expect(store.conversations["s"]?.dialogs.isEmpty == true)
    }

    @Test func aDialogRaisedWhileTheHistoryLoadsShowsOnce() async throws {
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        core.emit(pi("s", select))
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,\#(self.history("[]", dialogs: "[\(select)]"))}"#)
        await opening.value
        #expect(store.conversations["s"]?.dialogs.map(\.id) == ["d1"])
    }

    @Test func answeringSendsTheChoiceAndTheDialogMayCloseBeforeTheReply() async throws {
        try await open("s", messages: "[]", dialogs: "[\(select)]")
        let answering = Task { await store.answer("d1", in: "s", with: .value("b")) }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "answer")
        #expect(request["dialog_id"] as? String == "d1")
        #expect(request["value"] as? String == "b")
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        await answering.value
        #expect(store.conversations["s"]?.dialogs.isEmpty == true)
        #expect(store.error == nil)
    }

    @Test func anAnswerToADialogAlreadyGoneDropsItAndSaysWhy() async throws {
        try await open("s", messages: "[]", dialogs: "[\(select)]")
        let answering = Task { await store.answer("d1", in: "s", with: .cancelled) }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"no open dialog d1"}"#)
        await answering.value
        #expect(store.conversations["s"]?.dialogs.isEmpty == true)
        #expect(store.error == "no open dialog d1")
    }

    @Test func aShellCommandStreamsUntilTheHistoryHoldsItsResult() async throws {
        try await open("s", messages: "[]")
        let running = Task { await store.bash("ls", in: "s") }
        let request = try await core.nextRequest()
        #expect(request["command"] as? String == "ls")
        #expect(store.conversations["s"]?.shell?.command == "ls")
        core.emit(pi("s", #"{"type":"bash_execution_update","id":"3","delta":"README.md\n"}"#))
        #expect(store.conversations["s"]?.shell?.output == "README.md\n")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"output":"README.md\n","exitCode":0,"cancelled":false,"truncated":false}"#)
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0.5"#)
        #expect(await running.value)
        #expect(store.conversations["s"]?.shell == nil)
        #expect(store.conversations["s"]?.messages.map(\.command) == ["ls"])
        #expect(store.conversations["s"]?.messages.map(\.output) == ["README.md\n"])
        #expect(store.statuses["s"]?.spent == "$0.50")
    }

    @Test func aStreamedTokenChangesTheDraftAndNothingElseAViewReads() async throws {
        try await open("s", messages: #"[{"role":"user","content":"Hi"}]"#, streaming: true)
        let conversation = try #require(store.conversations["s"])
        core.emit(pi("s", #"{"type":"message_start","message":{"role":"assistant","content":[],"stopReason":"pending"}}"#))
        try await until { conversation.draft != nil }
        let (rest, draft) = (Flag(), Flag())
        withObservationTracking {
            _ = (store.conversations, conversation.messages, conversation.busy, conversation.entries(Display()))
        } onChange: { rest.raise() }
        withObservationTracking { _ = conversation.draft } onChange: { draft.raise() }
        core.emit(pi("s", #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Half"}}"#))
        try await until { conversation.draft?.text == "Half" }
        #expect(!rest.raised)
        #expect(draft.raised)
    }

    @Test func aShellCommandFinishingMidRunKeepsTheReplyStreaming() async throws {
        try await open("s", messages: "[]", streaming: true)
        core.emit(pi("s", #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Half"}}"#))
        let running = Task { await store.bash("ls", in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"output":"","exitCode":0,"cancelled":false,"truncated":false}"#)
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0"#)
        await running.value
        #expect(store.conversations["s"]?.draft?.text == "Half")
        #expect(store.conversations["s"]?.busy == true)
    }

    @Test func aShellCommandKeepsRunningThroughAHistoryReload() async throws {
        try await open("s", messages: "[]")
        let running = Task { await store.bash("ls", in: "s") }
        let request = try await core.nextRequest()
        core.emit(pi("s", #"{"type":"bash_execution_update","id":"3","delta":"a\n"}"#, seq: 1))
        core.emit(pi("s", #"{"type":"compaction_end","reason":"threshold","aborted":false,"willRetry":false}"#, seq: 2))
        try await core.answer("resume", with: session("s"))
        core.emit(pi("s", #"{"type":"bash_execution_update","id":"3","delta":"b\n"}"#, seq: 3))
        try await core.answer("history", with: history(#"[{"role":"compactionSummary","summary":"Earlier."}]"#) + #","seq":3"#)
        try await until { store.conversations["s"]?.messages.first?.role == .compactionSummary }
        #expect(store.conversations["s"]?.shell?.command == "ls")
        #expect(store.conversations["s"]?.shell?.output == "a\nb\n")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"output":"README.md\n","exitCode":0,"cancelled":false,"truncated":false}"#)
        for _ in 0 ..< 4 {
            let status = try await core.nextRequest()
            core.emit(#"{"id":\#(try #require(status["id"] as? Int)),"ok":true}"#)
        }
        await running.value
        #expect(store.conversations["s"]?.messages.map(\.role) == [.compactionSummary, .bashExecution])
    }

    @Test func aSecondShellCommandWaitsForTheFirstToFinish() async throws {
        try await open("s", messages: "[]")
        let first = Task { await store.bash("swift build", in: "s") }
        let request = try await core.nextRequest()
        #expect(await store.bash("ls", in: "s") == false)
        #expect(store.error == "A shell command is already running here.")
        #expect(store.conversations["s"]?.shell?.command == "swift build")
        #expect(core.sentNothing)
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"output":"","exitCode":0,"cancelled":false,"truncated":false}"#)
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0"#)
        #expect(await first.value)
        #expect(store.conversations["s"]?.messages.map(\.command) == ["swift build"])
    }

    @Test func stoppingAShellCommandAsksPigeondToAbortIt() async throws {
        let stopping = Task { await store.stopBash("s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "abort_bash")
        #expect(request["session_id"] as? String == "s")
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        await stopping.value
        #expect(store.error == nil)
    }

    @Test func aShellCommandPigeondRefusesLeavesNoShell() async throws {
        try await open("s", messages: "[]")
        let running = Task { await store.bash("ls", in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"session s is not open"}"#)
        #expect(await running.value == false)
        #expect(store.conversations["s"]?.shell == nil)
        #expect(store.error == "session s is not open")
    }

    @Test func refreshingReadsTheModelThinkingLevelCostAndContextFill() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        try await answerStatus(
            state: #""model":{"provider":"deepseek","id":"deepseek-chat","name":"DeepSeek"},"thinkingLevel":"low","isStreaming":false"#,
            stats: #""cost":0.4512,"contextUsage":{"tokens":3047,"contextWindow":200000,"percent":1.5238}"#
        )
        await refreshing.value
        let status = try #require(store.statuses["s"])
        #expect(status.model?.name == "DeepSeek")
        #expect(status.thinkingLevel == "low")
        #expect(status.contextFill == "2%")
        #expect(status.spent == "$0.45")
    }

    @Test func aStatusRightAfterCompactionHasNoContextFill() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0,"contextUsage":{"tokens":null,"contextWindow":200000,"percent":null}"#)
        await refreshing.value
        #expect(store.statuses["s"]?.contextFill == nil)
    }

    @Test func aTerminalSessionShowsItsModelWithoutCostOrContext() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        for _ in 0 ..< 2 {
            let request = try await core.nextRequest()
            let id = try #require(request["id"] as? Int)
            if request["cmd"] as? String == "state" {
                core.emit(#"{"id":\#(id),"ok":true,"model":{"provider":"anthropic","id":"claude-sonnet-4-5"},"thinkingLevel":"high"}"#)
            } else {
                core.emit(#"{"id":\#(id),"ok":false,"error":"Unknown command: get_session_stats"}"#)
            }
        }
        await refreshing.value
        #expect(store.statuses["s"]?.model?.id == "claude-sonnet-4-5")
        #expect(store.statuses["s"]?.thinkingLevel == "high")
        #expect(store.statuses["s"]?.spent == nil)
        #expect(store.error == nil)
    }

    @Test func aStatusPigeondCannotGiveLeavesTheBannerAlone() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        for _ in 0 ..< 2 {
            let request = try await core.nextRequest()
            core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"session s is not open"}"#)
        }
        await refreshing.value
        #expect(store.statuses["s"] == nil)
        #expect(store.error == nil)
    }

    @Test func settlingARunRefreshesTheStatusOfAnOpenSession() async throws {
        try await open("s", messages: "[]", streaming: true)
        core.emit(pi("s", #"{"type":"agent_settled","aborted":false}"#))
        try await answerStatus(state: #""thinkingLevel":"high""#, stats: #""cost":1.2"#)
        try await until { store.statuses["s"]?.spent == "$1.20" }
    }

    @Test func settlingARunLoadsTheCommandsOfAnOpenSessionThatHasNone() async throws {
        try await open("s", messages: "[]")
        core.emit(pi("s", #"{"type":"agent_settled","aborted":false}"#))
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0"#)
        try await core.answer("commands", with: #""commands":[{"name":"skill:review","source":"skill"}]"#)
        try await until { store.commands["s"]?.map(\.name) == ["skill:review"] }
    }

    @Test func aCompactionRefreshesTheContextFillAfterReloadingTheHistory() async throws {
        try await open("s", messages: "[]")
        core.emit(pi("s", #"{"type":"compaction_end","reason":"manual","aborted":false,"willRetry":false}"#))
        try await core.answer("resume", with: session("s"))
        try await core.answer("history", with: history("[]"))
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":1,"contextUsage":{"tokens":9000,"contextWindow":200000,"percent":4.5}"#)
        try await until { store.statuses["s"]?.contextFill == "5%" }
    }

    @Test func loadingTheModelsListsThemWithTheirThinkingLevels() async throws {
        let loading = Task { await store.loadModels("s") }
        try await answerBoth(
            "models", #""models":[{"provider":"anthropic","id":"claude-sonnet-4-5"},{"provider":"openai","id":"claude-sonnet-4-5"}]"#,
            "thinking_levels", #""levels":["off","high"]"#
        )
        await loading.value
        #expect(store.statuses["s"]?.models.map(\.provider) == ["anthropic", "openai"])
        #expect(store.statuses["s"]?.levels == ["off", "high"])
    }

    @Test func loadingTheModelsOfAnAsleepSessionWakesItInTheListWithItsCommands() async throws {
        try await list(#"{"id":"s","name":null,"live":false,"terminal":false,"working":false,"dialogs":[]}"#)
        let loading = Task { await store.loadModels("s") }
        try await answerBoth("models", #""models":[]"#, "thinking_levels", #""levels":[]"#)
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"s","name":null,"live":true,"terminal":false,"working":false,"dialogs":[]}]}]"#)
        try await core.answer("commands", with: #""commands":[{"name":"skill:review","source":"skill"}]"#)
        await loading.value
        #expect(store.session("s")?.activity == .ready)
        #expect(store.commands["s"]?.map(\.name) == ["skill:review"])
    }

    @Test func theModelsPigeondCannotListAreReported() async throws {
        let loading = Task { await store.loadModels("s") }
        for _ in 0 ..< 2 {
            let request = try await core.nextRequest()
            core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"session s is not open"}"#)
        }
        await loading.value
        #expect(store.error == "session s is not open")
        #expect(store.statuses["s"]?.models.isEmpty != false)
    }

    @Test func aThinkingLevelPiAcceptsShows() async throws {
        let setting = Task { await store.setThinkingLevel("high", in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true}"#)
        await setting.value
        #expect(store.statuses["s"]?.thinkingLevel == "high")
    }

    @Test func aThinkingLevelPiRefusesKeepsTheOldOne() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        try await answerStatus(state: #""thinkingLevel":"low""#, stats: #""cost":0"#)
        await refreshing.value
        let setting = Task { await store.setThinkingLevel("max", in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"Thinking level max is not available"}"#)
        await setting.value
        #expect(store.statuses["s"]?.thinkingLevel == "low")
        #expect(store.error == "Thinking level max is not available")
    }

    @Test func aMismatchRetriesLessAndLessOftenUpToAMinute() async throws {
        let running = Task { await store.run() }
        defer { running.cancel() }
        var pauses: [Duration] = []
        for _ in 0 ..< 8 {
            try await core.greet(speaking: CoreClient.protocolVersion + 1)
            pauses.append(try await clock.advance())
        }
        #expect(pauses == [1, 2, 4, 8, 16, 32, 60, 60].map(Duration.seconds))
        #expect(store.link == .mismatched)
    }

    @Test func aDropAfterAMismatchRetriesAtTheFirstPauseAgain() async throws {
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await core.greet(speaking: CoreClient.protocolVersion + 1)
        _ = try await clock.advance()
        try await core.greet(speaking: CoreClient.protocolVersion + 1)
        _ = try await clock.advance()
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await until { store.link == .online }
        core.close()
        #expect(try await clock.advance() == .seconds(1))
        try await core.greet()
    }

    @Test func aReconnectShowsTheDialogsStillWaitingAndDropsTheRest() async throws {
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await until { store.link == .online }
        try await open("s", messages: "[]", dialogs: "[\(select)]")
        core.close()
        _ = try await clock.advance()
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await core.answer("resume", with: session("s"))
        try await core.answer("history", with: history("[]", dialogs: "[\(input)]"))
        try await until { store.link == .online }
        #expect(store.conversations["s"]?.dialogs.map(\.id) == ["d2"])
    }

    @Test func aReconnectReloadsTheStatusAndCommandsOfOpenSessions() async throws {
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await until { store.link == .online }
        try await open("s", messages: "[]")
        core.close()
        _ = try await clock.advance()
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await core.answer("resume", with: session("s"))
        try await core.answer("history", with: history("[]"))
        try await answerStatus(state: #""thinkingLevel":"low""#, stats: #""cost":2"#)
        try await core.answer("commands", with: #""commands":[{"name":"gate","source":"extension"}]"#)
        try await until { store.commands["s"] != nil }
        #expect(store.statuses["s"]?.spent == "$2.00")
        #expect(store.commands["s"]?.map(\.name) == ["gate"])
    }

    @Test(arguments: Drop.all)
    func aReconnectShowsWhatAPhoneThatNeverDroppedShows(_ drop: Drop) async throws {
        let running = Task { await store.run() }
        defer { running.cancel() }
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await until { store.link == .online }
        try await open("s", messages: "[\(Drop.ask)]")
        for (seq, record) in drop.events.enumerated() { core.emit(pi("s", record, seq: seq + 1)) }
        let stayed = try #require(store.conversations["s"]?.snapshot)
        core.close()
        _ = try await clock.advance()
        try await core.greet()
        try await core.answer("sessions", with: #""directories":[]"#)
        try await core.answer("resume", with: session("s"))
        let history = try await core.nextRequest()
        for seq in drop.covered ... drop.events.count { core.emit(pi("s", drop.events[seq - 1], seq: seq)) }
        core.emit(#"{"id":\#(try #require(history["id"] as? Int)),"ok":true,"compacting":false,"dialogs":[],"seq":\#(drop.covered),\#(drop.history)}"#)
        try await until { store.link == .online }
        #expect(store.conversations["s"]?.snapshot == stayed)
    }

    @Test func aTerminalSessionIsSentNoModelsCommandsOrShell() async throws {
        let loading = Task { await store.loadSessions() }
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"tui","name":null,"live":true,"terminal":true}]}]"#)
        await loading.value
        await store.loadModels("tui")
        await store.loadCommands("tui")
        #expect(await store.bash("ls", in: "tui") == false)
        #expect(core.sentNothing)
        #expect(store.error == nil)
        #expect(store.runsInTerminal("tui"))
    }

    @Test func aWorkingSessionIsReadyOnceItsRunSettles() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":true,"dialogs":[]}"#)
        #expect(store.session("s")?.activity == .working)
        core.emit(pi("s", #"{"type":"agent_settled"}"#))
        #expect(store.session("s")?.activity == .ready)
    }

    @Test func aNewRunMarksAReadySessionWorking() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":false,"dialogs":[]}"#)
        core.emit(pi("s", #"{"type":"agent_start"}"#))
        #expect(store.session("s")?.activity == .working)
    }

    @Test func aDialogMarksItsWorkingSessionAskingUntilItClosesWithoutReloadingTheList() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":true,"dialogs":[]}"#)
        core.emit(pi("s", select))
        #expect(store.session("s")?.activity == .asking)
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        #expect(store.session("s")?.activity == .working)
        try await aMarkerCameBack()
    }

    @Test func aSessionListedWithAnOpenDialogAsksUntilThatDialogCloses() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":true,"dialogs":["d1","d2"]}"#)
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        #expect(store.session("s")?.activity == .asking)
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d2"}"#)
        #expect(store.session("s")?.activity == .working)
    }

    @Test func aRunStartingInAnAsleepSessionReloadsTheListToWakeIt() async throws {
        try await list(#"{"id":"s","name":null,"live":false,"terminal":false,"working":false,"dialogs":[]}"#)
        core.emit(pi("s", #"{"type":"agent_start"}"#))
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"s","name":null,"live":true,"terminal":true,"working":true,"dialogs":[]}]}]"#)
        try await until { store.session("s")?.activity == .working }
        #expect(store.runsInTerminal("s"))
    }

    @Test func aRunStartingInAnAwakeSessionReloadsNothing() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":false,"dialogs":[]}"#)
        core.emit(pi("s", #"{"type":"agent_start"}"#))
        try await aMarkerCameBack()
    }

    @Test func aRunSettlingBeforeAnOlderListArrivesStaysSettled() async throws {
        let loading = Task { await store.loadSessions() }
        let request = try await core.nextRequest()
        core.emit(pi("s", #"{"type":"agent_settled"}"#))
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"directories":[{"cwd":"/work","sessions":[{"id":"s","name":null,"live":true,"terminal":false,"working":true,"dialogs":[]}]}]}"#)
        await loading.value
        #expect(store.session("s")?.activity == .ready)
    }

    @Test func aDialogClosingBeforeAnOlderListArrivesStaysClosed() async throws {
        let loading = Task { await store.loadSessions() }
        let request = try await core.nextRequest()
        core.emit(#"{"event":"dialog_closed","session_id":"s","dialog_id":"d1"}"#)
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,"directories":[{"cwd":"/work","sessions":[{"id":"s","name":null,"live":true,"terminal":false,"working":false,"dialogs":["d1"]}]}]}"#)
        await loading.value
        #expect(store.session("s")?.activity == .ready)
    }

    @Test func aRunSettlingWhileElsewhereIsUnseenUntilTheSessionIsLookedAt() async throws {
        var seen = Seen(since: .distantPast)
        try await list(#"{"id":"s","name":null,"active_at":null,"live":true,"terminal":false,"working":true,"dialogs":[]}"#)
        core.emit(pi("s", #"{"type":"agent_settled"}"#))
        #expect(seen.unseen(try #require(store.session("s"))))
        seen.look(at: "s", at: .distantFuture)
        #expect(!seen.unseen(try #require(store.session("s"))))
    }

    @Test func aQuestionAskedWhileElsewhereIsUnseen() async throws {
        let seen = Seen(since: .distantPast)
        try await list(#"{"id":"s","name":null,"active_at":null,"live":true,"terminal":false,"working":true,"dialogs":[]}"#)
        core.emit(pi("s", select))
        #expect(seen.unseen(try #require(store.session("s"))))
    }

    @Test func aUIRequestThatIsNoDialogLeavesTheSessionReady() async throws {
        try await list(#"{"id":"s","name":null,"live":true,"terminal":false,"working":false,"dialogs":[]}"#)
        core.emit(pi("s", #"{"type":"extension_ui_request","id":"n1","method":"notify","message":"Done"}"#))
        #expect(store.session("s")?.activity == .ready)
    }

    @Test func aSessionPigeondDoesNotRunIsStoredWhateverElseItSays() async throws {
        try await list(#"{"id":"s","name":null,"live":false,"terminal":false,"working":true,"dialogs":["d1"]}"#)
        #expect(store.session("s")?.activity == .stored)
    }

    @Test func aSessionFromAStartOrResumeReplyIsReady() throws {
        let session = try JSONDecoder().decode(Session.self, from: Data(#"{"id":"s","cwd":"/work","name":null,"live":true,"terminal":false}"#.utf8))
        #expect(session.activity == .ready)
    }

    @Test func aStoredSessionNowRunningInATerminalIsKnownAsOneOnceOpened() async throws {
        let loading = Task { await store.loadSessions() }
        try await core.answer("sessions", with: directories(terminal: false))
        await loading.value
        let opening = Task { await store.open("s") }
        try await core.answer("resume", with: #""session":{"id":"s","cwd":"/work","name":null,"live":true,"terminal":true}"#)
        let sessions = try await core.nextRequest()
        core.emit(pi("s", #"{"type":"agent_start"}"#, seq: 1))
        core.emit(#"{"id":\#(try #require(sessions["id"] as? Int)),"ok":true,\#(directories(terminal: true))}"#)
        try await core.answer("history", with: history("[]") + #","seq":0"#)
        await opening.value
        #expect(store.runsInTerminal("s"))
        #expect(store.conversations["s"]?.busy == true)
    }

    @Test func switchingTheModelShowsItAndReloadsItsThinkingLevels() async throws {
        let switching = Task { await store.setModel(Model(provider: "deepseek", id: "deepseek-chat"), in: "s") }
        try await core.answer("set_model", with: #""model":{"provider":"deepseek","id":"deepseek-chat","name":"DeepSeek"}"#)
        try await core.answer("thinking_levels", with: #""levels":["off","high"]"#)
        await switching.value
        #expect(store.statuses["s"]?.model?.name == "DeepSeek")
        #expect(store.statuses["s"]?.levels == ["off", "high"])
    }

    @Test func aModelPiDoesNotKnowIsReportedAndTheOldOneStays() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        try await answerStatus(state: #""model":{"provider":"anthropic","id":"claude-sonnet-4-5"}"#, stats: #""cost":0"#)
        await refreshing.value
        let switching = Task { await store.setModel(Model(provider: "nowhere", id: "ghost"), in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"Model not found: nowhere/ghost"}"#)
        await switching.value
        #expect(store.error == "Model not found: nowhere/ghost")
        #expect(store.statuses["s"]?.model?.id == "claude-sonnet-4-5")
    }

    @Test func aThinkingLevelChangedElsewhereShows() async throws {
        let refreshing = Task { await store.refreshStatus("s") }
        try await answerStatus(state: #""thinkingLevel":"off""#, stats: #""cost":0"#)
        await refreshing.value
        core.emit(pi("s", #"{"type":"thinking_level_changed","level":"high"}"#))
        #expect(store.statuses["s"]?.thinkingLevel == "high")
    }

    @Test func aSessionPiRenamesShowsItsNewNameInTheList() async throws {
        core.emit(pi("s", #"{"type":"session_info_changed","name":"Login bug fix"}"#))
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[{"id":"s","name":"Login bug fix","live":true,"terminal":false}]}]"#)
        try await until { store.session("s")?.name == "Login bug fix" }
    }

    @Test func aCompactionPiRefusesIsReported() async throws {
        let compacting = Task { await store.compact("s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"Nothing to compact (session too small)"}"#)
        await compacting.value
        #expect(store.error == "Nothing to compact (session too small)")
    }

    @Test func theCommandListLoadsOncePerSession() async throws {
        let loading = Task { await store.loadCommands("s") }
        try await core.answer("commands", with: #""commands":[{"name":"skill:review","source":"skill"}]"#)
        await loading.value
        await store.loadCommands("s")
        #expect(core.sentNothing)
        #expect(store.commands["s"]?.map(\.name) == ["skill:review"])
    }

    @Test func picturesShownTogetherLoadInOneRequest() async throws {
        let first = Task { await store.loadPicture("a", in: "s") }
        let second = Task { await store.loadPicture("b", in: "s") }
        let request = try await core.nextRequest()
        #expect(request["cmd"] as? String == "images")
        #expect(request["session_id"] as? String == "s")
        #expect(request["images"] as? [String] == ["a", "b"])
        let id = try #require(request["id"] as? Int)
        core.emit(#"{"id":\#(id),"ok":true,"images":{"a":{"data":"iVBORw==","mimeType":"image/png"},"b":{"data":"/9j/","mimeType":"image/jpeg"}}}"#)
        await first.value
        await second.value
        #expect(store.pictures == ["a": Data([0x89, 0x50, 0x4E, 0x47]), "b": Data([0xFF, 0xD8, 0xFF])])
    }

    @Test func picturesLoadAtMostEightPerRequest() async throws {
        let references = (1 ... 9).map { "p\($0)" }
        let loads = references.map { reference in Task { await store.loadPicture(reference, in: "s") } }
        let first = try await core.nextRequest()
        #expect(first["images"] as? [String] == Array(references.prefix(8)))
        core.emit(#"{"id":\#(try #require(first["id"] as? Int)),"ok":true,"images":{}}"#)
        let second = try await core.nextRequest()
        #expect(second["images"] as? [String] == ["p9"])
        core.emit(#"{"id":\#(try #require(second["id"] as? Int)),"ok":true,"images":{}}"#)
        for load in loads { await load.value }
    }

    @Test func aPictureAlreadyHeldIsNotLoadedAgain() async throws {
        let loading = Task { await store.loadPicture("a", in: "s") }
        try await core.answer("images", with: #""images":{"a":{"data":"iVBORw==","mimeType":"image/png"}}"#)
        await loading.value
        await store.loadPicture("a", in: "s")
        #expect(core.sentNothing)
    }

    @Test func aPictureThatFailedToLoadIsAskedForAgain() async throws {
        let failing = Task { await store.loadPicture("a", in: "s") }
        let request = try await core.nextRequest()
        core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":false,"error":"no stored session s"}"#)
        await failing.value
        let retrying = Task { await store.loadPicture("a", in: "s") }
        try await core.answer("images", with: #""images":{"a":{"data":"iVBORw==","mimeType":"image/png"}}"#)
        await retrying.value
        #expect(store.pictures["a"] == Data([0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func aPictureFileHoldsItsBytesNamedByItsReferenceAndKind() async throws {
        let loading = Task { await store.loadPicture("a", in: "s") }
        try await core.answer("images", with: #""images":{"a":{"data":"iVBORw==","mimeType":"image/png"}}"#)
        await loading.value
        let file = try #require(try store.pictureFile("a", as: "png"))
        #expect(file.lastPathComponent == "a.png")
        #expect(try Data(contentsOf: file) == Data([0x89, 0x50, 0x4E, 0x47]))
    }

    private let select = #"{"type":"extension_ui_request","id":"d1","method":"select","title":"Pick one","options":["a","b"]}"#
    private let input = #"{"type":"extension_ui_request","id":"d2","method":"input","title":"Name it"}"#

    private func aMarkerCameBack() async throws {
        let marker = Task { await store.loadSessions() }
        try await core.answer("sessions", with: #""directories":[]"#)
        try #require(core.sentNothing, "another request went out with the marker")
        await marker.value
    }

    private func answerStatus(state: String, stats: String) async throws {
        try await answerBoth("state", state, "stats", stats)
    }

    private func answerBoth(_ first: String, _ firstPayload: String, _ second: String, _ secondPayload: String) async throws {
        let payloads = [first: firstPayload, second: secondPayload]
        for _ in 0 ..< 2 {
            let request = try await core.nextRequest()
            let payload = try #require(payloads[request["cmd"] as? String ?? ""], "unexpected \(request)")
            core.emit(#"{"id":\#(try #require(request["id"] as? Int)),"ok":true,\#(payload)}"#)
        }
    }

    private func open(_ id: String, messages: String, streaming: Bool = false, dialogs: String = "[]") async throws {
        let opening = Task { await store.open(id) }
        try await core.answer("resume", with: session(id))
        try await core.answer("history", with: history(messages, streaming: streaming, dialogs: dialogs))
        await opening.value
    }

    private func list(_ session: String) async throws {
        let loading = Task { await store.loadSessions() }
        try await core.answer("sessions", with: #""directories":[{"cwd":"/work","sessions":[\#(session)]}]"#)
        await loading.value
    }

    private func directories(terminal: Bool) -> String {
        #""directories":[{"cwd":"/work","sessions":[{"id":"s","name":null,"live":false,"terminal":\#(terminal)}]}]"#
    }

    private func session(_ id: String) -> String {
        #""session":{"id":"\#(id)","cwd":"/work","name":null,"live":true,"terminal":false}"#
    }

    private func history(_ messages: String, streaming: Bool = false, dialogs: String = "[]") -> String {
        #""messages":\#(messages),"streaming":\#(streaming),"compacting":false,"dialogs":\#(dialogs)"#
    }

    private func pi(_ id: String, _ record: String, seq: Int? = nil) -> String {
        #"{"event":"pi","session_id":"\#(id)",\#(seq.map { #""seq":\#($0),"# } ?? "")"pi":\#(record)}"#
    }
}

struct Drop: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let events: [String]
    let covered: Int
    let history: String

    static let ask = #"{"role":"user","content":"Why?","timestamp":1}"#

    static let all = [
        Drop(
            testDescription: "mid-reply",
            events: [
                #"{"type":"agent_start"}"#,
                #"{"type":"message_start","message":{"role":"assistant","content":[{"type":"text","text":"Be"}]}}"#,
                update(#"{"type":"text_start","contentIndex":0}"#),
                update(#"{"type":"text_delta","contentIndex":0,"delta":"Be"}"#),
                update(#"{"type":"text_delta","contentIndex":0,"delta":"cause"}"#),
                update(#"{"type":"text_delta","contentIndex":0,"delta":" it builds."}"#),
            ],
            covered: 4,
            history: #""messages":[\#(ask)],"streaming":true,"draft":{"role":"assistant","content":[{"type":"text","text":"Be"}]},"running":[],"steering":[],"followUp":[]"#
        ),
        Drop(
            testDescription: "mid-tool",
            events: [
                #"{"type":"agent_start"}"#,
                #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
                update(#"{"type":"toolcall_start","contentIndex":0,"id":"call_1","toolName":"bash"}"#),
                update(#"{"type":"toolcall_end","contentIndex":0,"toolCall":\#(call)}"#),
                #"{"type":"message_end","message":\#(toolUse)}"#,
                started,
                #"{"type":"tool_execution_update","toolCallId":"call_1","toolName":"bash","args":{},"partialResult":{"content":[]}}"#,
            ],
            covered: 6,
            history: #""messages":[\#(ask),\#(toolUse)],"streaming":true,"draft":null,"running":[\#(started)],"steering":[],"followUp":[]"#
        ),
        Drop(
            testDescription: "with a queued steer",
            events: [
                #"{"type":"agent_start"}"#,
                #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
                #"{"type":"queue_update","steering":["This instead."],"followUp":[]}"#,
                update(#"{"type":"text_delta","contentIndex":0,"delta":"Wait"}"#),
                #"{"type":"queue_update","steering":["This instead."],"followUp":["Then test."]}"#,
                update(#"{"type":"text_delta","contentIndex":0,"delta":"ing"}"#),
            ],
            covered: 5,
            history: #""messages":[\#(ask)],"streaming":true,"draft":{"role":"assistant","content":[{"type":"text","text":"Wait"}]},"running":[],"steering":["This instead."],"followUp":["Then test."]"#
        ),
    ]

    private static let call = #"{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"swift test"}}"#
    private static let started = #"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{}}"#
    private static let toolUse = #"{"role":"assistant","content":[\#(call)],"stopReason":"toolUse","timestamp":2}"#

    private static func update(_ event: String) -> String {
        #"{"type":"message_update","assistantMessageEvent":\#(event)}"#
    }
}

private final class Flag: Sendable {
    private let state = Mutex(false)

    var raised: Bool { state.withLock { $0 } }

    func raise() {
        state.withLock { $0 = true }
    }
}
