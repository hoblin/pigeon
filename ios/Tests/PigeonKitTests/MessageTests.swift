import Foundation
@testable import PigeonKit
import Testing

struct MessageTests {
    @Test func readsTextGivenAsAString() throws {
        let message = try decode(#"{"role":"user","content":"Run the tests.","timestamp":1}"#)
        #expect(message.role == .user)
        #expect(message.text == "Run the tests.")
    }

    @Test func keepsThinkingTextAndToolCallsInOrder() throws {
        let message = try decode(#"""
        {"role":"assistant","content":[
          {"type":"thinking","thinking":"Hmm."},
          {"type":"text","text":"First."},
          {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}},
          {"type":"redacted"}
        ]}
        """#)
        #expect(message.blocks.count == 4)
        #expect(message.blocks[0] == .thinking("Hmm."))
        #expect(message.blocks[1] == .text("First."))
        #expect(message.blocks[3] == .other)
        #expect(message.text == "First.")
        guard case let .toolCall(call) = message.blocks[2] else { Issue.record("no tool call"); return }
        #expect(call.id == "call_1")
        #expect(call.name == "bash")
        #expect(call.detail == "ls")
    }

    @Test func aMessageFromAnotherSessionIsReadAsALetterFromIt() throws {
        let message = try decode(#"{"role":"user","content":"<session-message from=\"pigeon-amber-otter\">\nIs the build green?\n\nAsk me.\n</session-message>\nAnother session wrote this, not the person. Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks."}"#)
        #expect(message.letter == Letter(session: "pigeon-amber-otter", text: "Is the build green?\n\nAsk me."))
    }

    @Test func aMessageMarkedTheEarlierWayIsStillALetter() throws {
        let message = try decode(#"{"role":"user","content":"From session pigeon-amber-otter (reply with send_to_session):\n\nIs the build green?"}"#)
        #expect(message.letter == Letter(session: "pigeon-amber-otter", text: "Is the build green?"))
    }

    @Test func onlyAMessageFromAnotherSessionIsALetter() throws {
        #expect(try decode(#"{"role":"user","content":"Run the tests."}"#).letter == nil)
        #expect(try decode(#"{"role":"user","content":"From session two words (reply with send_to_session):\n\nhi"}"#).letter == nil)
        #expect(try decode(#"{"role":"assistant","content":[{"type":"text","text":"From session a (reply with send_to_session):\n\nhi"}]}"#).letter == nil)
        #expect(try decode(#"{"role":"assistant","content":[{"type":"text","text":"<session-message from=\"a\">\nhi\n</session-message>\nAnother session wrote this."}]}"#).letter == nil)
        #expect(try decode(#"{"role":"user","content":"<session-message from=\"a\">\nhi"}"#).letter == nil)
    }

    @Test func aNoticeFromPigeonIsReadAsANoticeNotAsTheUsersWords() throws {
        let notice = try decode(#"{"role":"user","content":"<pigeon-notice>\nSession docs-sunny-moose is idle.\n</pigeon-notice>\nPigeon wrote this, not the person."}"#)
        #expect(notice.notice == "Session docs-sunny-moose is idle.")
        #expect(notice.letter == nil)
        #expect(try decode(#"{"role":"user","content":"Run the tests."}"#).notice == nil)
        #expect(try decode(#"{"role":"assistant","content":[{"type":"text","text":"<pigeon-notice>\nhi\n</pigeon-notice>\nPigeon wrote this, not the person."}]}"#).notice == nil)
    }

    @Test func aNoticeMarkedTheEarlierWayIsStillANotice() {
        #expect(Message.notice(in: "Pigeon: Session docs was closed.") == "Session docs was closed.")
    }

    @Test func sendingToAnotherSessionIsALetterToIt() throws {
        let message = try decode(#"""
        {"role":"assistant","content":[
          {"type":"toolCall","id":"c","name":"send_to_session","arguments":{"session_name":"pigeon-amber-otter","message":"Done?"}},
          {"type":"toolCall","id":"d","name":"bash","arguments":{"command":"ls"}}
        ]}
        """#)
        guard case let .toolCall(sent) = message.blocks[0], case let .toolCall(bash) = message.blocks[1] else {
            Issue.record("no tool calls"); return
        }
        #expect(sent.letter == Letter(session: "pigeon-amber-otter", text: "Done?"))
        #expect(bash.letter == nil)
    }

    @Test func readsTheImagesOfAMessageBesideItsText() throws {
        let message = try decode(#"""
        {"role":"user","content":[
          {"type":"text","text":"Where is this?"},
          {"type":"image","image":"a1b2","mimeType":"image/png"}
        ]}
        """#)
        #expect(message.text == "Where is this?")
        #expect(message.images == [Picture(reference: "a1b2", mimeType: "image/png")])
    }

    @Test func showsAToolCallByItsPathOrElseAllItsArguments() throws {
        let read = try call(#"{"path":"README.md","limit":20}"#)
        let find = try call(#"{"pattern":"*.swift","limit":20,"hidden":true}"#)
        #expect(read.detail == "README.md")
        #expect(find.detail == "hidden: true, limit: 20, pattern: *.swift")
    }

    @Test func theFullArgumentsLeadWithTheCommandOrPathThenEachOtherArgumentOnItsOwnLine() throws {
        let bash = try call(#"{"command":"cd ~/Pictures/trip && echo ok","timeout":60}"#)
        let read = try call(#"{"path":"README.md","limit":20,"offset":5}"#)
        let find = try call(#"{"pattern":"*.swift","hidden":true}"#)
        #expect(bash.fullArguments(given: nil) == "cd ~/Pictures/trip && echo ok\ntimeout: 60")
        #expect(read.fullArguments(given: nil) == "README.md\nlimit: 20\noffset: 5")
        #expect(find.fullArguments(given: nil) == "hidden: true\npattern: *.swift")
    }

    @Test func theFullArgumentsLeaveOutOnlyWhatTheDiffDrawsAndShowItAllWhenTheCallFailed() throws {
        let write = try call(name: "write", #"{"path":"a.txt","content":"a"}"#)
        let edit = try call(name: "edit", #"{"path":"a.rb","edits":[{"oldText":"a","newText":"b"}],"dryRun":true}"#)
        let older = try call(name: "edit", #"{"path":"a.rb","oldText":"a","newText":"b"}"#)
        let edited = try decode(#"{"role":"toolResult","toolCallId":"1","content":[],"details":{"diff":"+1 b"}}"#)
        let failed = try decode(#"{"role":"toolResult","toolCallId":"1","content":[{"type":"text","text":"EACCES"}],"isError":true}"#)
        #expect(write.fullArguments(given: nil) == "a.txt")
        #expect(write.fullArguments(given: failed) == "a.txt\ncontent: a")
        #expect(edit.fullArguments(given: edited) == "a.rb\ndryRun: true")
        #expect(older.fullArguments(given: edited) == "a.rb")
        #expect(edit.fullArguments(given: failed) == "a.rb\ndryRun: true\nedits: [{newText: b, oldText: a}]")
    }

    @Test func longArgumentsKeepTheirFirstLinesAndCountTheRest() throws {
        let content = (1...250).map { "l\($0)" }.joined(separator: "\\n")
        let failed = try decode(#"{"role":"toolResult","toolCallId":"1","content":[{"type":"text","text":"EACCES"}],"isError":true}"#)
        let arguments = try call(name: "write", #"{"path":"a.txt","content":"\#(content)"}"#).fullArguments(given: failed)
            .split(separator: "\n")
        #expect(arguments.count == 201)
        #expect(arguments[199] == "l199")
        #expect(arguments.last == "… 51 more lines")
    }

    @Test func aToolCallOpensToShowItsArgumentsOrWhatItGaveBack() throws {
        let pending = try call(#"{"command":"ls"}"#)
        let bare = try call("{}")
        let output = try decode(#"{"role":"toolResult","toolCallId":"1","content":[{"type":"text","text":"ok"}]}"#)
        let silent = try decode(#"{"role":"toolResult","toolCallId":"1","content":[]}"#)
        #expect(pending.expands(given: nil))
        #expect(bare.expands(given: output))
        #expect(!bare.expands(given: silent))
        #expect(!bare.expands(given: nil))
    }

    @Test func keepsTheArgumentNamesAToolGaveThem() throws {
        let edit = try call(#"{"file_path":"README.md","old_string":"a"}"#)
        #expect(edit.arguments.keys.sorted() == ["file_path", "old_string"])
    }

    @Test func readsAFailedToolResult() throws {
        let message = try decode(#"""
        {"role":"toolResult","toolCallId":"call_1","toolName":"bash",
         "content":[{"type":"text","text":"command not found"}],"isError":true}
        """#)
        #expect(message.role == .toolResult)
        #expect(message.toolCallID == "call_1")
        #expect(message.isError)
        #expect(message.text == "command not found")
    }

    @Test func readsTheDiffAToolResultCarriesInItsDetails() throws {
        let message = try decode(#"""
        {"role":"toolResult","toolCallId":"call_1","toolName":"edit",
         "content":[{"type":"text","text":"Successfully replaced 1 block(s) in a.rb."}],
         "details":{"diff":" 1 a\n-2 b\n+2 c\n   ...","patch":"--- a.rb\n+++ a.rb","firstChangedLine":2},"isError":false}
        """#)
        #expect(message.diff?.lines.map(\.change) == [.kept, .removed, .added, .kept])
        #expect(message.diff?.lines.map(\.text) == [" 1 a", "-2 b", "+2 c", "   ..."])
    }

    @Test func aLongDiffKeepsItsFirstLinesAndCountsTheRest() {
        let written = Diff(written: (1...250).map { "l\($0)" }.joined(separator: "\n"))
        #expect(written.lines.count == Diff.shown)
        #expect(written.lines.last?.text == "+200 l200")
        #expect(written.more == 50)
        #expect(Diff((1...250).map { "+\($0)" }.joined(separator: "\n")).more == 50)
    }

    @Test func aToolResultWithoutADiffInItsDetailsStillReads() throws {
        for details in [#""details":{},"#, #""details":null,"#, #""details":{"diff":7},"#, ""] {
            let message = try decode(#"{"role":"toolResult","toolCallId":"c",\#(details)"content":[{"type":"text","text":"ok"}]}"#)
            #expect(message.text == "ok")
            #expect(message.diff == nil)
        }
    }

    @Test func aWriteShowsTheFileItWroteAsNumberedAddedLines() throws {
        let write = try call(name: "write", #"{"path":"a.txt","content":"\#((1...10).map { "l\($0)" }.joined(separator: "\\n"))\n"}"#)
        #expect(write.written?.lines.map(\.change) == Array(repeating: .added, count: 10))
        #expect(write.written?.lines.map(\.text).first == "+ 1 l1")
        #expect(write.written?.lines.map(\.text).last == "+10 l10")
        #expect(try call(name: "bash", #"{"content":"x"}"#).written == nil)
    }

    @Test func aToolCallShowsItsResultsDiffOrWhatItWroteUnlessItFailed() throws {
        let write = try call(name: "write", #"{"path":"a.txt","content":"a"}"#)
        let edit = try call(name: "edit", #"{"path":"a.txt"}"#)
        let wrote = try decode(#"{"role":"toolResult","toolCallId":"1","content":[{"type":"text","text":"Successfully wrote to a.txt"}]}"#)
        let failed = try decode(#"{"role":"toolResult","toolCallId":"1","content":[{"type":"text","text":"EACCES"}],"isError":true}"#)
        let edited = try decode(#"{"role":"toolResult","toolCallId":"1","content":[],"details":{"diff":"+1 b"}}"#)
        #expect(write.diff(given: nil)?.lines.map(\.text) == ["+1 a"])
        #expect(write.diff(given: wrote)?.lines.map(\.text) == ["+1 a"])
        #expect(write.diff(given: failed) == nil)
        #expect(edit.diff(given: edited)?.lines.map(\.text) == ["+1 b"])
        #expect(edit.diff(given: wrote) == nil)
    }

    @Test func readsAnErrorReply() throws {
        let message = try decode(#"""
        {"role":"assistant","content":[],"stopReason":"error","errorMessage":"429 rate_limit_error"}
        """#)
        #expect(message.stopReason == "error")
        #expect(message.errorMessage == "429 rate_limit_error")
    }

    @Test func readsACompactionSummary() throws {
        let message = try decode(#"{"role":"compactionSummary","summary":"Earlier work.","tokensBefore":9000}"#)
        #expect(message.role == .compactionSummary)
        #expect(message.summary == "Earlier work.")
    }

    @Test func toleratesRolesItDoesNotRender() throws {
        let message = try decode(#"{"role":"branchSummary","summary":"Tried another way.","fromId":"a1"}"#)
        #expect(message.role == .other)
        #expect(message.blocks.isEmpty)
    }

    private func call(name: String = "x", _ arguments: String) throws -> ToolCall {
        try Wire.decoder.decode(ToolCall.self, from: Data(#"{"id":"1","name":"\#(name)","arguments":\#(arguments)}"#.utf8))
    }

    private func decode(_ json: String) throws -> Message {
        try Wire.decoder.decode(Message.self, from: Data(json.utf8))
    }
}
