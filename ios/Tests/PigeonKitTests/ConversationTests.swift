import Foundation
@testable import PigeonKit
import Testing

struct ConversationTests {
    @Test func buildsTheReplyFromItsDeltasWhileItStreams() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"agent_start"}"#)
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[],"stopReason":"pending"}}"#)
        try conversation.apply(delta(#"{"type":"thinking_delta","contentIndex":0,"delta":"Let me "}"#))
        try conversation.apply(delta(#"{"type":"thinking_delta","contentIndex":0,"delta":"look."}"#))
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":1,"delta":"It **builds**"}"#))
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":1,"delta":" on Linux."}"#))
        #expect(conversation.busy)
        #expect(conversation.draft?.blocks == [.thinking("Let me look."), .text("It **builds** on Linux.")])
        #expect(conversation.messages.isEmpty)
    }

    @Test func aBlockStartsOverAtItsStartAlthoughTheMessageStartAlreadyHeldItsFirstPiece() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"The"}]}}"#)
        try conversation.apply(delta(#"{"type":"thinking_start","contentIndex":0}"#))
        try conversation.apply(delta(#"{"type":"thinking_delta","contentIndex":0,"delta":"The"}"#))
        try conversation.apply(delta(#"{"type":"thinking_delta","contentIndex":0,"delta":" user"}"#))
        try conversation.apply(delta(#"{"type":"text_start","contentIndex":1}"#))
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":1,"delta":"Yes"}"#))
        #expect(conversation.draft?.blocks == [.thinking("The user"), .text("Yes")])
    }

    @Test func aBlockEndsWithTheTextPiFinishedItWith() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[]}}"#)
        try conversation.apply(delta(#"{"type":"thinking_delta","contentIndex":0,"delta":"Hm"}"#))
        try conversation.apply(delta(#"{"type":"thinking_end","contentIndex":0,"content":"Hmm."}"#))
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":1,"delta":"draf"}"#))
        try conversation.apply(delta(#"{"type":"text_end","contentIndex":1,"content":"drafted"}"#))
        #expect(conversation.draft?.blocks == [.thinking("Hmm."), .text("drafted")])
    }

    @Test func showsAToolCallAsSoonAsItStarts() throws {
        let conversation = Conversation()
        try conversation.apply(delta(#"{"type":"toolcall_start","contentIndex":0,"id":"call_1","toolName":"bash"}"#))
        guard case let .toolCall(started) = conversation.draft?.blocks.first else { Issue.record("no tool call at its start"); return }
        #expect(started.name == "bash")
        try conversation.apply(delta(#"{"type":"toolcall_end","contentIndex":0,"toolCall":{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}}}"#))
        guard case let .toolCall(call) = conversation.draft?.blocks.first else { Issue.record("no tool call"); return }
        #expect(call.detail == "ls")
    }

    @Test func theFinishedMessageReplacesTheStreamedOne() throws {
        let conversation = Conversation()
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"Hal"}"#))
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Hallo."}],"timestamp":2}}"#)
        #expect(conversation.draft == nil)
        #expect(conversation.messages.map(\.text) == ["Hallo."])
    }

    @Test func aMessageAlreadyInTheHistoryIsNotAddedTwice() throws {
        let conversation = Conversation()
        let end = #"{"type":"message_end","message":{"role":"user","content":"Hi","timestamp":1}}"#
        try conversation.apply(end)
        try conversation.apply(end)
        #expect(conversation.messages.count == 1)
    }

    @Test func tracksWhichToolCallsAreRunning() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{}}"#)
        #expect(conversation.running == ["call_1"])
        try conversation.apply(#"{"type":"tool_execution_end","toolCallId":"call_1","toolName":"bash","isError":true}"#)
        #expect(conversation.running.isEmpty)
    }

    @Test func pairsAToolCallWithItsResult() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_end","message":{"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":"boom"}],"isError":true}}"#)
        #expect(conversation.results["call_1"]?.isError == true)
    }

    @Test func showsRetriesAndCompactionUntilTheyEnd() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"auto_retry_start","attempt":2,"maxAttempts":3,"delayMs":2000,"errorMessage":"529 overloaded"}"#)
        #expect(conversation.activity == .retrying(attempt: 2, of: 3, error: "529 overloaded"))
        try conversation.apply(#"{"type":"auto_retry_end","success":true,"attempt":2}"#)
        #expect(conversation.activity == nil)
        try conversation.apply(#"{"type":"compaction_start","reason":"threshold"}"#)
        #expect(conversation.activity == .compacting)
    }

    @Test func settlingEndsTheRun() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"agent_start"}"#)
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"Hal"}"#))
        try conversation.apply(#"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{}}"#)
        try conversation.apply(#"{"type":"agent_settled","aborted":true}"#)
        #expect(!conversation.busy)
        #expect(conversation.draft == nil)
        #expect(conversation.running.isEmpty)
    }

    @Test func keepsWhatWaitsInPisQueueUntilTheRunSettles() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"queue_update","steering":["Use the stand-in."],"followUp":["Then test."]}"#)
        #expect(conversation.steering == ["Use the stand-in."])
        #expect(conversation.followUp == ["Then test."])
        try conversation.apply(#"{"type":"queue_update","steering":[],"followUp":["Then test."]}"#)
        #expect(conversation.steering.isEmpty)
        try conversation.apply(#"{"type":"agent_settled","aborted":false}"#)
        #expect(conversation.followUp.isEmpty)
    }

    @Test func startsFromTheHistoryAndWhetherPiIsStillRunning() throws {
        let history = try Wire.decoder.decode(HistoryReply.self, from: Data(#"""
        {"messages":[{"role":"user","content":"Hi"}],"streaming":true,"compacting":true}
        """#.utf8))
        let conversation = Conversation(history)
        #expect(conversation.messages.map(\.text) == ["Hi"])
        #expect(conversation.busy)
        #expect(conversation.activity == .compacting)
    }

    @Test func startsFromTheReplyInProgressTheRunningToolsAndTheQueue() throws {
        let history = try Wire.decoder.decode(HistoryReply.self, from: Data(#"""
        {"messages":[],"streaming":true,"compacting":false,"seq":7,
         "draft":{"role":"assistant","content":[{"type":"text","text":"Half"}]},
         "running":[{"type":"tool_execution_update","toolCallId":"call_1","toolName":"bash","args":{},"partialResult":{"content":[]}}],
         "steering":["This instead."],"followUp":["Then test."]}
        """#.utf8))
        let conversation = Conversation(history)
        #expect(conversation.draft?.text == "Half")
        #expect(conversation.running == ["call_1"])
        #expect(conversation.steering == ["This instead."])
        #expect(conversation.followUp == ["Then test."])
    }

    @Test func skipsTheEventsTheHistoryAlreadyHolds() throws {
        let history = try Wire.decoder.decode(HistoryReply.self, from: Data(#"""
        {"messages":[],"streaming":true,"compacting":false,"seq":2,"draft":{"role":"assistant","content":[{"type":"text","text":"Ha"}]}}
        """#.utf8))
        let conversation = Conversation(history)
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"a"}"#), seq: 2)
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"lf"}"#), seq: 3)
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"lf"}"#), seq: 3)
        #expect(conversation.draft?.text == "Half")
    }

    @Test func aClosedSessionCountsItsEventsAgainFromOne() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"agent_settled","aborted":false}"#, seq: 40)
        conversation.apply(Record(type: "closed"))
        try conversation.apply(#"{"type":"agent_start"}"#, seq: 1)
        #expect(conversation.busy)
    }

    @Test func showsEachDialogPiRaisesOnceAndIgnoresNotices() throws {
        let conversation = Conversation()
        let confirm = #"{"type":"extension_ui_request","id":"d1","method":"confirm","title":"Push?","message":"No undo."}"#
        try conversation.apply(confirm)
        try conversation.apply(confirm)
        try conversation.apply(#"{"type":"extension_ui_request","id":"n1","method":"notify","message":"ready"}"#)
        try conversation.apply(#"{"type":"extension_ui_request","id":"s1","method":"setStatus","statusKey":"x","statusText":"y"}"#)
        #expect(conversation.dialogs.map(\.id) == ["d1"])
        #expect(conversation.dialogs.first?.kind == .confirm)
        #expect(conversation.dialogs.first?.message == "No undo.")
    }

    @Test func aClosedDialogDisappearsButSettlingKeepsTheRest() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"extension_ui_request","id":"d1","method":"select","title":"Pick","options":["a","b"]}"#)
        try conversation.apply(#"{"type":"extension_ui_request","id":"d2","method":"input","title":"Name","placeholder":"x"}"#)
        conversation.apply(Record(type: "dialog_closed", id: "d1"))
        try conversation.apply(#"{"type":"agent_settled","aborted":false}"#)
        #expect(conversation.dialogs.map(\.id) == ["d2"])
    }

    @Test func aClosedSessionStopsAndDropsItsDialogs() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"agent_start"}"#)
        try conversation.apply(#"{"type":"extension_ui_request","id":"d1","method":"editor","title":"Edit","prefill":"a"}"#)
        conversation.apply(Record(type: "closed"))
        #expect(!conversation.busy)
        #expect(conversation.dialogs.isEmpty)
    }

    @Test func rebuildsTheDialogsStillWaitingFromTheHistory() throws {
        let history = try Wire.decoder.decode(HistoryReply.self, from: Data(#"""
        {"messages":[],"streaming":true,"compacting":false,"dialogs":[{"type":"extension_ui_request","id":"d1","method":"editor","title":"Edit","prefill":"line 1"}]}
        """#.utf8))
        #expect(Conversation(history).dialogs.map(\.prefill) == ["line 1"])
    }

    @Test func ignoresShellOutputUntilItStartsACommand() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"bash_execution_update","id":"7","delta":"elsewhere\n"}"#)
        #expect(conversation.shell == nil)
        conversation.shell = Shell(command: "ls")
        try conversation.apply(#"{"type":"bash_execution_update","id":"7","delta":"a\n"}"#)
        try conversation.apply(#"{"type":"bash_execution_update","id":"7","delta":"b\n"}"#)
        #expect(conversation.shell?.output == "a\nb\n")
    }

    @Test func keepsOnlyTheLatestOutputOfALongShellCommand() throws {
        let conversation = Conversation()
        conversation.shell = Shell(command: "yes")
        let chunk = String(repeating: "y", count: Shell.kept / 2)
        for _ in 0 ..< 3 { try conversation.apply(#"{"type":"bash_execution_update","id":"7","delta":"\#(chunk)"}"#) }
        try conversation.apply(#"{"type":"bash_execution_update","id":"7","delta":"done"}"#)
        #expect(conversation.shell?.output.count == Shell.kept)
        #expect(conversation.shell?.output.hasSuffix("done") == true)
    }

    @Test func aFinishedShellCommandStaysAsItsResult() {
        let conversation = Conversation()
        conversation.shell = Shell(command: "false")
        conversation.finishShell(BashReply(output: "", exitCode: 1))
        #expect(conversation.shell == nil)
        #expect(conversation.messages.map(\.role) == [.bashExecution])
        #expect(conversation.messages.first?.command == "false")
        #expect(conversation.messages.first?.exitCode == 1)
    }

    @Test func aFailedShellCommandLeavesNoResult() {
        let conversation = Conversation()
        conversation.shell = Shell(command: "ls")
        conversation.finishShell(nil)
        #expect(conversation.shell == nil)
        #expect(conversation.messages.isEmpty)
    }

    @Test func readsAShellCommandFromTheHistory() throws {
        let message = try Wire.decoder.decode(Message.self, from: Data(#"""
        {"role":"bashExecution","command":"swift build","output":"error\n","exitCode":1,"cancelled":false,"truncated":false,"timestamp":1}
        """#.utf8))
        #expect(message.role == .bashExecution)
        #expect(message.command == "swift build")
        #expect(message.output == "error\n")
        #expect(message.exitCode == 1)
    }

    @Test func itsEntriesFollowAMessageThatLandsAfterTheyWereRead() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_end","message":{"role":"user","content":"Hi","timestamp":1}}"#)
        #expect(conversation.entries(Display()).map(\.message.text) == ["Hi"])
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Hello."}],"timestamp":2}}"#)
        #expect(conversation.entries(Display()).map(\.message.text) == ["Hi", "Hello."])
    }

    @Test func itsEntriesFollowAToolThatStartsRunningAndTheDisplayLevel() throws {
        var display = Display()
        display.tools = .short
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}}],"timestamp":1}}"#)
        #expect(conversation.entries(display).map(\.rows) == [[.tools([.pending])]])
        try conversation.apply(#"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{}}"#)
        #expect(conversation.entries(display).map(\.rows) == [[.tools([.running])]])
        display.tools = .hidden
        #expect(conversation.entries(display).isEmpty)
    }

    @Test func itsStreamingReplyIsALiveEntryAfterTheFinishedOnes() throws {
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_end","message":{"role":"user","content":"Hi","timestamp":1}}"#)
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[],"stopReason":"pending"}}"#)
        try conversation.apply(delta(#"{"type":"text_delta","contentIndex":0,"delta":"Hel"}"#))
        #expect(conversation.entries(Display()).map(\.message.text) == ["Hi"])
        #expect(conversation.liveEntries(Display()).map(\.id) == [1])
        #expect(conversation.liveEntries(Display()).map(\.rows) == [[.block(.text("Hel"))]])
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Hello."}],"timestamp":2}}"#)
        #expect(conversation.liveEntries(Display()).isEmpty)
        #expect(conversation.entries(Display()).map(\.id) == [0, 1])
    }

    @Test func atShortATurnKeepsOneTallyLineWithItsBrainWhileItsRepliesStream() throws {
        var display = Display()
        (display.thinking, display.tools) = (.short, .short)
        let conversation = Conversation()
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm"}],"stopReason":"pending"}}"#)
        #expect(conversation.liveEntries(display).map(\.rows) == [[.tools([], thinking: true)]])
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm"},{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}}],"timestamp":1}}"#)
        #expect(conversation.entries(display).map(\.rows) == [[.tools([.pending])]])
        try conversation.apply(#"{"type":"message_end","message":{"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":"ok"}],"isError":false,"timestamp":2}}"#)
        try conversation.apply(#"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Next"}],"stopReason":"pending"}}"#)
        #expect(conversation.entries(display).isEmpty)
        #expect(conversation.liveEntries(display).map(\.rows) == [[.tools([.succeeded], thinking: true)]])
        try conversation.apply(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Next"},{"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"pwd"}}],"timestamp":3}}"#)
        #expect(conversation.liveEntries(display).isEmpty)
        #expect(conversation.entries(display).map(\.rows) == [[.tools([.succeeded, .pending])]])
        #expect(conversation.entries(display).map(\.id) == [0])
    }

    private func delta(_ event: String) -> String {
        #"{"type":"message_update","assistantMessageEvent":\#(event)}"#
    }
}

extension Conversation {
    struct Snapshot: Equatable {
        let messages: [Message]
        let draft: Message?
        let running: Set<String>
        let busy: Bool
        let activity: Activity?
        let steering: [String]
        let followUp: [String]
        let dialogs: [Dialog]
        let shell: Shell?
        let applied: Int?
    }

    var snapshot: Snapshot {
        Snapshot(
            messages: messages, draft: draft, running: running, busy: busy, activity: activity,
            steering: steering, followUp: followUp, dialogs: dialogs, shell: shell, applied: applied
        )
    }

    func apply(_ json: String, seq: Int? = nil) throws {
        apply(try Wire.decoder.decode(Record.self, from: Data(json.utf8)), seq: seq)
    }
}
