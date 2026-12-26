import Foundation
@testable import PigeonKit
import Testing

struct DisplayTests {
    @Test func startsByShowingEverythingInFull() throws {
        let reply = try decode(#"""
        {"role":"assistant","content":[
          {"type":"thinking","thinking":"Hmm."},
          {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}},
          {"type":"toolCall","id":"call_2","name":"send_to_session","arguments":{"session_name":"otter","message":"Done?"}},
          {"type":"text","text":"Listed."}
        ]}
        """#)
        let letter = try decode(#"{"role":"user","content":"<session-message from=\"otter\">\nYes.\n</session-message>\nAnother session wrote this."}"#)
        let entries = Display().entries(of: [reply, letter], draft: nil, results: [:], running: [])
        #expect(entries == [
            Display.Entry(id: 0, message: reply, rows: reply.blocks.map { .block($0) }),
            Display.Entry(id: 1, message: letter, rows: []),
        ])
    }

    @Test func shortToolsTallyEachRunOfToolCallsByOutcome() throws {
        let reply = try decode(#"""
        {"role":"assistant","content":[
          {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}},
          {"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"make"}},
          {"type":"toolCall","id":"call_3","name":"bash","arguments":{"command":"test"}},
          {"type":"toolCall","id":"call_4","name":"bash","arguments":{"command":"lint"}},
          {"type":"text","text":"Half way."},
          {"type":"toolCall","id":"call_5","name":"read","arguments":{"path":"a"}}
        ]}
        """#)
        let results = try [
            "call_1": decode(#"{"role":"toolResult","toolCallId":"call_1","content":"ok","isError":false}"#),
            "call_2": decode(#"{"role":"toolResult","toolCallId":"call_2","content":"boom","isError":true}"#),
        ]
        var display = Display()
        display.tools = .short
        #expect(display.rows(of: reply, streaming: false, results: results, running: ["call_3", "call_5"]) == [
            .tools([.succeeded, .failed, .running, .pending]),
            .block(.text("Half way.")),
            .tools([.running]),
        ])
    }

    @Test func aRunOfToolCallsAcrossRepliesIsOneTally() throws {
        let messages = try [
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}}],"stopReason":"toolUse"}"#),
            decode(#"{"role":"toolResult","toolCallId":"call_1","content":"ok","isError":false}"#),
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"make"}}],"stopReason":"toolUse"}"#),
            decode(#"{"role":"toolResult","toolCallId":"call_2","content":"boom","isError":true}"#),
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_3","name":"bash","arguments":{"command":"test"}},{"type":"text","text":"Testing."}],"stopReason":"toolUse"}"#),
        ]
        var display = Display()
        display.tools = .short
        let entries = display.entries(of: messages, draft: nil, results: ["call_1": messages[1], "call_2": messages[3]], running: ["call_3"])
        #expect(entries.map(\.rows) == [[.tools([.succeeded, .failed, .running])], [.block(.text("Testing."))]])
        #expect(entries.map(\.message) == [messages[0], messages[4]])
    }

    @Test func aToolRunStopsAtAReplyThatWasStopped() throws {
        let messages = try [
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}}],"stopReason":"aborted"}"#),
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"make"}}],"stopReason":"toolUse"}"#),
        ]
        var display = Display()
        display.tools = .short
        #expect(display.entries(of: messages, draft: nil, results: [:], running: []).map(\.rows) == [[.tools([.pending])], [.tools([.pending])]])
    }

    @Test func imagesAToolReturnedStayAtEveryLevelAndSplitTheTally() throws {
        let messages = try [
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_1","name":"read","arguments":{"path":"sunset.png"}}],"stopReason":"toolUse"}"#),
            decode(#"{"role":"toolResult","toolCallId":"call_1","content":[{"type":"text","text":"Read image file [image/png]"},{"type":"image","image":"sunset","mimeType":"image/png"}],"isError":false}"#),
            decode(#"{"role":"assistant","content":[{"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"ls"}}],"stopReason":"toolUse"}"#),
            decode(#"{"role":"toolResult","toolCallId":"call_2","content":"ok","isError":false}"#),
        ]
        let results = ["call_1": messages[1], "call_2": messages[3]]
        let image = Display.Row.block(.image(messages[1].images[0]))
        var display = Display()
        #expect(display.entries(of: messages, draft: nil, results: results, running: []).map(\.rows) == [[.block(messages[0].blocks[0])], [.block(messages[2].blocks[0])]])
        display.tools = .short
        #expect(display.entries(of: messages, draft: nil, results: results, running: []).map(\.rows) == [[.tools([.succeeded]), image], [.tools([.succeeded])]])
        display.tools = .hidden
        #expect(display.entries(of: messages, draft: nil, results: results, running: []).map(\.rows) == [[image]])
    }

    @Test func hiddenThinkingDoesNotSplitAToolTally() throws {
        let reply = try decode(#"""
        {"role":"assistant","content":[
          {"type":"thinking","thinking":"Hmm."},
          {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}},
          {"type":"thinking","thinking":"Again."},
          {"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"make"}},
          {"type":"text","text":"Built."}
        ]}
        """#)
        var display = Display()
        display.thinking = .hidden
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [.block(reply.blocks[1]), .block(reply.blocks[3]), .block(.text("Built."))])
        display.tools = .short
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [.tools([.pending, .pending]), .block(.text("Built."))])
        display.tools = .hidden
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [.block(.text("Built."))])
    }

    @Test func aShortLetterBetweenToolCallsSplitsTheTally() throws {
        let reply = try decode(#"""
        {"role":"assistant","content":[
          {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"ls"}},
          {"type":"toolCall","id":"call_2","name":"send_to_session","arguments":{"session_name":"otter","message":"Done?"}},
          {"type":"toolCall","id":"call_3","name":"bash","arguments":{"command":"make"}}
        ]}
        """#)
        var display = Display()
        display.tools = .short
        display.letters = .short
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [
            .tools([.pending]), .sent(Letter(session: "otter", text: "Done?")), .tools([.pending]),
        ])
    }

    @Test func shortThinkingShowsOnlyWhileTheReplyIsStillThinking() throws {
        let thinking = try decode(#"{"role":"assistant","content":[{"type":"text","text":"So."},{"type":"thinking","thinking":"Hmm."}]}"#)
        let thought = try decode(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."},{"type":"text","text":"So."}]}"#)
        var display = Display()
        display.thinking = .short
        #expect(display.entries(of: [], draft: thinking, results: [:], running: []).map(\.rows) == [[.block(.text("So.")), .thinking]])
        #expect(display.entries(of: [thinking], draft: nil, results: [:], running: []).map(\.rows) == [[.block(.text("So."))]])
        #expect(display.entries(of: [], draft: thought, results: [:], running: []).map(\.rows) == [[.block(.text("So."))]])
    }

    @Test func aLetterToAnotherSessionFollowsTheLettersLevelNotTheTools() throws {
        let reply = try decode(#"""
        {"role":"assistant","content":[
          {"type":"toolCall","id":"call_1","name":"send_to_session","arguments":{"session_name":"otter","message":"Done?"}}
        ]}
        """#)
        var display = Display()
        display.tools = .hidden
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [.block(reply.blocks[0])])
        display.letters = .short
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []) == [.sent(Letter(session: "otter", text: "Done?"))])
        display.letters = .hidden
        #expect(display.rows(of: reply, streaming: false, results: [:], running: []).isEmpty)
    }

    @Test func aLetterFromAnotherSessionIsALineWhenShortAndGoneWhenHidden() throws {
        let asked = try decode(#"{"role":"user","content":"Ask the otter."}"#)
        let letter = try decode(#"{"role":"user","content":"<session-message from=\"otter\">\nYes.\n</session-message>\nAnother session wrote this."}"#)
        var display = Display()
        display.letters = .short
        #expect(display.entries(of: [asked, letter], draft: nil, results: [:], running: []) == [
            Display.Entry(id: 0, message: asked, rows: []),
            Display.Entry(id: 1, message: letter, rows: [.received(Letter(session: "otter", text: "Yes."))]),
        ])
        display.letters = .hidden
        #expect(display.entries(of: [asked, letter], draft: nil, results: [:], running: []) == [Display.Entry(id: 0, message: asked, rows: [])])
    }

    @Test func aReplyLeftWithNothingIsNotShownUnlessItFailedOrWasStopped() throws {
        let messages = try [
            decode(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."}],"stopReason":"stop"}"#),
            decode(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."}],"stopReason":"error","errorMessage":"429"}"#),
            decode(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."}],"stopReason":"aborted"}"#),
        ]
        var display = Display()
        display.thinking = .hidden
        #expect(display.entries(of: messages, draft: nil, results: [:], running: []).map(\.message) == [messages[1], messages[2]])
    }

    @Test func anEntryKeepsItsIdWhenAnEarlierOneIsHidden() throws {
        let letter = try decode(#"{"role":"user","content":"<session-message from=\"otter\">\nYes.\n</session-message>\nAnother session wrote this."}"#)
        let asked = try decode(#"{"role":"user","content":"Ask the otter."}"#)
        var display = Display()
        display.letters = .hidden
        #expect(display.entries(of: [letter, asked], draft: nil, results: [:], running: []).map(\.id) == [1])
    }

    @Test func aDraftKeepsItsIdWhenItLands() throws {
        let asked = try decode(#"{"role":"user","content":"Hi"}"#)
        let reply = try decode(#"{"role":"assistant","content":[{"type":"text","text":"Hello."}]}"#)
        #expect(Display().entries(of: [asked], draft: reply, results: [:], running: []).last?.id == 1)
        #expect(Display().entries(of: [asked, reply], draft: nil, results: [:], running: []).last?.id == 1)
    }

    @Test func aQueuedLetterFollowsTheLettersLevelAndOtherQueuedTextStaysFull() {
        var display = Display()
        display.letters = .hidden
        #expect(display.level(ofQueued: "<session-message from=\"otter\">\nYes.\n</session-message>\nAnother session wrote this.") == .hidden)
        #expect(display.level(ofQueued: "Skip the screenshots.") == .full)
        #expect(display.level(ofQueued: "<pigeon-notice>\nThe otter is idle.\n</pigeon-notice>") == .full)
    }

    @Test func keepsTheLevelsAcrossLaunches() {
        var display = Display()
        display.thinking = .short
        display.tools = .hidden
        display.letters = .short
        #expect(Display(rawValue: display.rawValue) == display)
    }

    private func decode(_ json: String) throws -> Message {
        try Wire.decoder.decode(Message.self, from: Data(json.utf8))
    }
}
