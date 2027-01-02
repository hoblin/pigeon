import Foundation
import PigeonKit

@MainActor
public final class StandInCore: CoreTransport {
    public var onMessage: ((Data) -> Void)?
    public var onClose: ((Error?) -> Void)?
    public var reachable: Bool
    public var transcription: Transcription
    public var shellFinishes: Bool
    public var speaks: Int?

    public enum Transcription: Sendable {
        case text(String)
        case failure(String)
        case pending
    }

    public static let picture = try! Data(contentsOf: Bundle.module.url(forResource: "sunset", withExtension: "png")!)

    private let empty: Bool
    private var connected = false
    private var steering: [String] = []
    private var followUp: [String] = []
    private var model = StandInCore.models[0]
    private var thinkingLevel = "medium"

    public init(
        reachable: Bool = true,
        empty: Bool = false,
        transcription: Transcription = .text("Run the Kit tests on Linux as well."),
        shellFinishes: Bool = true,
        speaks: Int? = CoreClient.protocolVersion
    ) {
        self.reachable = reachable
        self.empty = empty
        self.transcription = transcription
        self.shellFinishes = shellFinishes
        self.speaks = speaks
    }

    public func open() async throws {
        guard reachable else { throw CoreError("pigeond is unreachable") }
        connected = true
    }

    public func send(_ message: Data) throws {
        guard connected else { throw CoreError("not connected") }
        let request = try JSONDecoder().decode(Request.self, from: message)
        let script = script(request)
        let data = try script.reply.map { answer in
            var reply = try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any] ?? [:]
            reply["id"] = request.id
            reply["ok"] = reply["error"] == nil
            return try JSONSerialization.data(withJSONObject: reply)
        }
        let session = Self.quoted(request.sessionId ?? "")
        Task {
            if let dialog = request.dialogId {
                onMessage?(Data(#"{"event":"dialog_closed","session_id":\#(session),"dialog_id":\#(Self.quoted(dialog))}"#.utf8))
            }
            if let data { onMessage?(data) }
            emit(script.events, in: request.sessionId ?? "")
        }
    }

    public func emit(_ events: [String], in session: String) {
        for event in events {
            onMessage?(Data(#"{"event":"pi","session_id":\#(Self.quoted(session)),"pi":\#(event)}"#.utf8))
        }
    }

    public func close() {
        guard connected else { return }
        connected = false
        onClose?(nil)
    }

    typealias Script = (reply: String?, events: [String])

    private func script(_ request: Request) -> Script {
        if Self.terminals.contains(request.sessionId ?? ""), !Self.accepted.contains(request.cmd) {
            return (#"{"error":"Unknown command: \#(request.cmd)"}"#, [])
        }
        if Self.asleep.contains(request.sessionId ?? ""), Self.needPi.contains(request.cmd) {
            return (#"{"error":"session \#(request.sessionId ?? "") is not open"}"#, [])
        }
        return switch request.cmd {
        case "hello": hello()
        case "sessions": (empty ? #"{"directories":[]}"# : Self.directories, [])
        case "start": (#"{"session":{"id":"019a3f00","cwd":\#(Self.quoted(request.cwd ?? "")),"name":null,"live":true,"terminal":false}}"#, [])
        case "resume": (#"{"session":{"id":\#(Self.quoted(request.sessionId ?? "")),"cwd":"/home/me/Work/pigeon","name":null,"live":true,"terminal":\#(Self.terminals.contains(request.sessionId ?? ""))}}"#, [])
        case "history": Self.histories[request.sessionId ?? ""] ?? (#"{"messages":[],"streaming":false,"compacting":false}"#, [])
        case "images": (Self.pictures(request.images ?? []), [])
        case "prompt": Self.echo(request.text ?? "", images: request.images ?? [])
        case "steer": enqueue(request, in: \.steering)
        case "follow_up": enqueue(request, in: \.followUp)
        case "abort": ("{}", [#"{"type":"agent_settled","aborted":true}"#])
        case "transcribe": transcript()
        case "answer": ("{}", Self.reply("echo: \(request.value ?? request.confirmed.map { "confirmed \($0)" } ?? "cancelled")"))
        case "models": (#"{"models":\#(Self.quoted(Self.models))}"#, [])
        case "set_model": setModel(request)
        case "thinking_levels": (#"{"levels":["off","minimal","low","medium","high"]}"#, [])
        case "set_thinking_level": setThinkingLevel(request)
        case "state": (#"{"model":\#(Self.quoted(model)),"thinkingLevel":\#(Self.quoted(thinkingLevel)),"isStreaming":false,"isCompacting":false}"#, [])
        case "stats": (#"{"cost":1.374,"contextUsage":{"tokens":85200,"contextWindow":200000,"percent":42.6}}"#, [])
        case "commands": (#"{"commands":\#(Self.commands)}"#, [])
        case "compact": (#"{"summary":"compacted"}"#, [])
        case "bash":
            (
                shellFinishes ? #"{"output":"","exitCode":0,"cancelled":false,"truncated":false}"# : nil,
                [#"{"type":"bash_execution_update","id":"1","delta":"Building for debugging...\n[42/57] Compiling PigeonKit Store.swift\n"}"#]
            )
        default: ("{}", [])
        }
    }

    private func setModel(_ request: Request) -> Script {
        guard let chosen = Self.models.first(where: { $0.provider == request.provider && $0.id == request.modelId }) else {
            return (#"{"error":"Model not found: \#(request.provider ?? "")/\#(request.modelId ?? "")"}"#, [])
        }
        model = chosen
        return (#"{"model":\#(Self.quoted(chosen))}"#, [])
    }

    private func setThinkingLevel(_ request: Request) -> Script {
        thinkingLevel = request.level ?? thinkingLevel
        return ("{}", [#"{"type":"thinking_level_changed","level":\#(Self.quoted(thinkingLevel))}"#])
    }

    private struct StandInModel: Encodable {
        let provider: String
        let id: String
        var name: String?
    }

    private static let models = [
        StandInModel(provider: "anthropic", id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5"),
        StandInModel(provider: "anthropic", id: "claude-opus-4-1", name: "Claude Opus 4.1"),
        StandInModel(provider: "deepseek", id: "deepseek-chat", name: "DeepSeek V3.2"),
        StandInModel(provider: "ollama", id: "mistral-v4.1-small:cloud"),
    ]

    private static let commands = #"""
    [
      {"name":"skill:review","description":"Review the diff against the style guide","source":"skill"},
      {"name":"skill:release","description":"Tag a release and draft its notes","source":"skill"},
      {"name":"fix-tests","description":"Fix failing tests","source":"prompt"},
      {"name":"gate","source":"extension"}
    ]
    """#

    private func enqueue(_ request: Request, in queue: ReferenceWritableKeyPath<StandInCore, [String]>) -> Script {
        self[keyPath: queue].append(request.text ?? "")
        let update = #"{"type":"queue_update","steering":\#(Self.quoted(steering)),"followUp":\#(Self.quoted(followUp))}"#
        return (#"{"disposition":"queued"}"#, [update])
    }

    private func hello() -> Script {
        guard let speaks else { return (#"{"error":"unknown variant `hello`, expected one of `sessions`, `start`"}"#, []) }
        return (#"{"protocol":\#(speaks)}"#, [])
    }

    private func transcript() -> Script {
        switch transcription {
        case let .text(text): (#"{"text":\#(Self.quoted(text))}"#, [])
        case let .failure(error): (#"{"error":\#(Self.quoted(error))}"#, [])
        case .pending: (nil, [])
        }
    }

    private struct Request: Decodable {
        let id: Int
        let cmd: String
        let sessionId: String?
        let cwd: String?
        let text: String?
        let images: [String]?
        let dialogId: String?
        let value: String?
        let confirmed: Bool?
        let provider: String?
        let modelId: String?
        let level: String?

        private enum CodingKeys: String, CodingKey {
            case id
            case cmd
            case sessionId = "session_id"
            case cwd
            case text
            case images
            case dialogId = "dialog_id"
            case value
            case confirmed
            case provider
            case modelId = "model_id"
            case level
        }
    }

    private static func echo(_ text: String, images: [String]) -> Script {
        let sent = images.indices.map { "sent-\($0)" }
        let pictures = zip(sent, images).map { #",{"type":"image","image":"\#($0)","mimeType":"\#($1.hasPrefix("iVBOR") ? "image/png" : "image/jpeg")"}"# }
        let user = #"{"role":"user","content":[{"type":"text","text":\#(quoted(text))}\#(pictures.joined())],"timestamp":1761769800000}"#
        return (
            #"{"disposition":"started","images":\#(quoted(sent))}"#,
            [#"{"type":"agent_start"}"#, #"{"type":"message_end","message":\#(user)}"#] + reply("echo: " + text)
        )
    }

    private static func pictures(_ images: [String]) -> String {
        let picture = #"{"data":"\#(picture.base64EncodedString())","mimeType":"image/png"}"#
        return #"{"images":{\#(images.map { "\(quoted($0)):\(picture)" }.joined(separator: ","))}}"#
    }

    private static func reply(_ text: String) -> [String] {
        let reply = #"{"role":"assistant","content":[{"type":"text","text":\#(quoted(text))}],"stopReason":"stop","timestamp":1761769801000}"#
        return [#"{"type":"message_end","message":\#(reply)}"#, #"{"type":"agent_settled","aborted":false}"#]
    }

    private static func quoted(_ value: some Encodable) -> String {
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }

    private static let directories = #"""
    {"directories":[
      {"cwd":"/home/me/Work/blog","sessions":[
        {"id":"019a3c51","name":"Proofread the draft post","started_at":"2026-10-28T09:12:44.120Z","live":false,"terminal":false}
      ]},
      {"cwd":"/home/me/Work/pigeon","sessions":[
        {"id":"letters","agent_name":"pigeon-amber-otter","name":"Ask the other session about CI","started_at":"2026-10-29T21:45:00.000Z","active_at":"2026-10-29T21:46:00.000Z","live":true,"terminal":false},
        {"id":"streaming","agent_name":"pigeon-jolly-walrus","name":"Stream a Markdown reply","started_at":"2026-10-29T21:40:00.000Z","active_at":"2026-10-29T21:44:00.000Z","live":true,"terminal":false,"working":true},
        {"id":"select","agent_name":"pigeon-sleepy-heron","name":"Clear out the build folder","started_at":"2026-10-29T21:35:00.000Z","active_at":"2026-10-29T21:43:00.000Z","live":true,"terminal":false,"working":true,"dialogs":["d-select"]},
        {"id":"thinking","name":"Think before answering","started_at":"2026-10-29T21:30:00.000Z","active_at":"2026-10-29T21:42:00.000Z","live":true,"terminal":false},
        {"id":"tool-running","agent_name":"pigeon-brave-yak","name":"Run the Kit tests","started_at":"2026-10-29T21:20:00.000Z","live":true,"terminal":true,"working":true},
        {"id":"tool-failed","name":"Build without a toolchain","started_at":"2026-10-29T21:10:00.000Z","active_at":"2026-10-29T21:20:00.000Z","live":false,"terminal":false},
        {"id":"error","name":"Hit the rate limit","started_at":"2026-10-29T21:00:00.000Z","live":false,"terminal":false},
        {"id":"compaction","name":"Compact a long session","started_at":"2026-10-29T20:50:00.000Z","active_at":"2026-10-29T21:05:00.000Z","live":false,"terminal":false},
        {"id":"retrying","name":"Retry an overloaded model","started_at":"2026-10-29T20:40:00.000Z","live":true,"terminal":false,"working":true},
        {"id":"photo","name":"Read a photo","started_at":"2026-10-29T20:30:00.000Z","live":false,"terminal":false},
        {"id":"tool-image","name":"Read an image file","started_at":"2026-10-29T20:25:00.000Z","live":false,"terminal":false},
        {"id":"levels","agent_name":"pigeon-calm-heron","name":"Check the branch before merging","started_at":"2026-10-29T20:22:00.000Z","live":true,"terminal":false,"working":true},
        {"id":"levels-running","agent_name":"pigeon-quiet-lynx","name":"Run the core checks","started_at":"2026-10-29T20:21:00.000Z","live":true,"terminal":false,"working":true},
        {"id":"steering","name":"Steer a running reply","started_at":"2026-10-29T20:20:00.000Z","live":true,"terminal":false,"working":true},
        {"id":"019a2f10","name":"Sketch the protocol","started_at":"2026-10-27T18:00:00.000Z","live":false,"terminal":false,"archived":true}
      ]},
      {"cwd":"/tmp","sessions":[
        {"id":"019a3b07","name":"Say hello","started_at":"2026-10-29T08:02:00.000Z","live":true,"terminal":false,"archived":true},
        {"id":"019a3b02","started_at":"2026-10-29T08:01:00.000Z","live":false,"terminal":false,"archived":true}
      ]}
    ]}
    """#

    private static let terminals: Set = ["tool-running"]
    private static let accepted: Set = ["resume", "history", "images", "prompt", "steer", "follow_up", "abort", "state", "answer"]
    private static let asleep: Set = ["019a3c51"]
    private static let needPi: Set = ["state", "stats", "commands"]

    private static let ask = #"{"role":"user","content":"Why does the Kit build on Linux?","timestamp":1761769746491}"#

    private static let histories: [String: Script] = [
        "levels": (
            #"""
            {"messages":[
              {"role":"user","content":"Check the branch, then ask the other session whether it can merge.","timestamp":1761774300000},
              {"role":"assistant","content":[
                {"type":"thinking","thinking":"Start with the formatter, then the tests and the linter."},
                {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"cargo fmt --check"}}
              ],"stopReason":"toolUse","timestamp":1761774301000},
              {"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":""}],"isError":false,"timestamp":1761774302000},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"cargo test"}}
              ],"stopReason":"toolUse","timestamp":1761774303000},
              {"role":"toolResult","toolCallId":"call_2","toolName":"bash","content":[{"type":"text","text":"test result: FAILED. 41 passed; 1 failed"}],"isError":true,"timestamp":1761774304000},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_3","name":"bash","arguments":{"command":"cargo clippy --all-targets -- -D warnings"}}
              ],"stopReason":"toolUse","timestamp":1761774305000},
              {"role":"toolResult","toolCallId":"call_3","toolName":"bash","content":[{"type":"text","text":""}],"isError":false,"timestamp":1761774306000},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_4","name":"send_to_session","arguments":{"session_name":"pigeon-swift-yak","message":"Can you merge once the failing test is fixed?"}}
              ],"stopReason":"toolUse","timestamp":1761774307000},
              {"role":"toolResult","toolCallId":"call_4","toolName":"send_to_session","content":[{"type":"text","text":"Sent."}],"isError":false,"timestamp":1761774308000},
              {"role":"user","content":"<session-message from=\"pigeon-swift-yak\">\nYes, once it is green.\n</session-message>\nAnother session wrote this, not the person. Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks.","timestamp":1761774360000}
            ],"streaming":true,"compacting":false,"seq":20,"dialogs":[],
            "draft":{"role":"assistant","content":[{"type":"thinking","thinking":"One test failed; read it before fixing"}],"stopReason":"pending"},
            "running":[],"steering":[],"followUp":[]}
            """#,
            []
        ),
        "levels-running": (
            #"""
            {"messages":[
              {"role":"user","content":"Run the core checks.","timestamp":1761774300000},
              {"role":"assistant","content":[
                {"type":"thinking","thinking":"Formatter first."},
                {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"cargo fmt --check"}}
              ],"stopReason":"toolUse","timestamp":1761774301000},
              {"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[{"type":"text","text":""}],"isError":false,"timestamp":1761774302000},
              {"role":"assistant","content":[
                {"type":"text","text":"Formatted. Now the tests."},
                {"type":"toolCall","id":"call_2","name":"bash","arguments":{"command":"cargo test"}}
              ],"stopReason":"toolUse","timestamp":1761774303000}
            ],"streaming":true,"compacting":false,"seq":12,"dialogs":[],"draft":null,
            "running":[{"type":"tool_execution_start","toolCallId":"call_2","toolName":"bash","args":{"command":"cargo test"}}],
            "steering":[],
            "followUp":["<session-message from=\"pigeon-swift-yak\">\nTell me when the tests pass.\n</session-message>\nAnother session wrote this, not the person. Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks."]}
            """#,
            []
        ),
        "letters": (
            #"""
            {"messages":[
              {"role":"user","content":"Ask the other session whether CI is green on its branch.","timestamp":1761774300000},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_1","name":"send_to_session","arguments":{"session_name":"pigeon-swift-yak","message":"Is CI green on your branch?"}}
              ],"stopReason":"toolUse","timestamp":1761774301000},
              {"role":"toolResult","toolCallId":"call_1","toolName":"send_to_session","content":[{"type":"text","text":"Sent. pigeon-swift-yak was started on it. pigeon-swift-yak writes back if it has something to say, so there is nothing more to do about it now."}],"isError":false,"timestamp":1761774302000},
              {"role":"assistant","content":[{"type":"text","text":"Asked. Its answer arrives as a message from it."}],"stopReason":"stop","timestamp":1761774303000},
              {"role":"user","content":"<session-message from=\"pigeon-swift-yak\">\nGreen: all three jobs passed on `feature/image-cache`.\n</session-message>\nAnother session wrote this, not the person. Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks.","timestamp":1761774360000},
              {"role":"assistant","content":[{"type":"text","text":"CI is green on the other session's branch."}],"stopReason":"stop","timestamp":1761774361000},
              {"role":"user","content":"<pigeon-notice>\nSession pigeon-swift-yak is idle. Its latest: Green: all three jobs passed.\n</pigeon-notice>\nPigeon wrote this, not the person.","timestamp":1761774362000},
              {"role":"assistant","content":[{"type":"text","text":"The other session is done."}],"stopReason":"stop","timestamp":1761774363000}
            ],"streaming":false,"compacting":false,"seq":20,"dialogs":[],"draft":null,"running":[],"steering":[],"followUp":[]}
            """#,
            []
        ),
        "019a3c51": (
            #"""
            {"messages":[
              {"role":"user","content":"Proofread the draft post.","timestamp":1761642764120},
              {"role":"assistant","content":[
                {"type":"text","text":"Done: three typos fixed, nothing else changed."}
              ],"stopReason":"stop","timestamp":1761642790000}
            ],"streaming":false,"compacting":false,"seq":0,"dialogs":[],"draft":null,"running":[],"steering":[],"followUp":[]}
            """#,
            []
        ),
        "streaming": (
            #"{"messages":[\#(ask)],"streaming":true,"compacting":false,"seq":12,"draft":{"role":"assistant","content":[{"type":"text","text":"Because **PigeonKit** imports only `Foundation` and `Observation`.\n\n### What builds where\n\n- **Linux**: the Kit and its tests\n- **macOS**: every target\n\nEvery view sits behind a guard:\n\n```swift\n#if canImport(UIKit)\nstruct ConversationView: View {\n```\n\n> On Linux the guard compiles"}],"stopReason":"pending"}}"#,
            []
        ),
        "thinking": (
            #"{"messages":[\#(ask)],"streaming":true,"compacting":false,"seq":12,"draft":{"role":"assistant","content":[{"type":"thinking","thinking":"The package has four targets. Only PigeonUI and Pigeon import SwiftUI, and both are guarded"}],"stopReason":"pending"}}"#,
            []
        ),
        "tool-running": (
            #"""
            {"messages":[
              {"role":"user","content":"Run the Kit tests.","timestamp":1761769746491},
              {"role":"assistant","content":[
                {"type":"text","text":"Running them in the swift:6.4 container."},
                {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"swift test --package-path ios"}}
              ],"stopReason":"toolUse","timestamp":1761769747000}
            ],"streaming":true,"compacting":false,"seq":9,"draft":null,
            "running":[{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{"command":"swift test --package-path ios"}}]}
            """#,
            []
        ),
        "tool-failed": (
            #"""
            {"messages":[
              {"role":"user","content":"Build the app.","timestamp":1761769746491},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_1","name":"bash","arguments":{"command":"xcodebuild -scheme Pigeon build"}}
              ],"stopReason":"toolUse","timestamp":1761769747000},
              {"role":"toolResult","toolCallId":"call_1","toolName":"bash","content":[
                {"type":"text","text":"zsh: command not found: xcodebuild\n\nCommand exited with code 127"}
              ],"isError":true,"timestamp":1761769748000},
              {"role":"assistant","content":[
                {"type":"text","text":"There is no Xcode on this machine. The **simulator** job in CI builds the app instead."}
              ],"stopReason":"stop","timestamp":1761769749000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
        "error": (
            #"""
            {"messages":[
              {"role":"user","content":"Summarise the README.","timestamp":1761769746491},
              {"role":"assistant","content":[],"stopReason":"error","errorMessage":"429 rate_limit_error: This request would exceed your rate limit. Try again later.","timestamp":1761769747000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
        "compaction": (
            #"""
            {"messages":[
              {"role":"compactionSummary","summary":"Built pigeond with daemon sessions over a WebSocket, a stand-in Pi for tests, and CI for fmt, clippy and tests.","tokensBefore":182000,"timestamp":1761769700000},
              {"role":"user","content":"What is left before the release?","timestamp":1761769746491},
              {"role":"assistant","content":[
                {"type":"text","text":"The app needs the WebSocket transport, the live conversation and the composer."}
              ],"stopReason":"stop","timestamp":1761769747000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
        "retrying": (
            #"{"messages":[\#(ask)],"streaming":true,"compacting":false}"#,
            [#"{"type":"auto_retry_start","attempt":2,"maxAttempts":3,"delayMs":4000,"errorMessage":"529 overloaded_error: Overloaded"}"#]
        ),
        "photo": (
            #"""
            {"messages":[
              {"role":"user","content":[
                {"type":"text","text":"Where was this taken?"},
                {"type":"image","image":"sunset","mimeType":"image/png"}
              ],"timestamp":1761769746491},
              {"role":"assistant","content":[
                {"type":"text","text":"A sunset over open water. There is no landmark in the frame, so I can't tell where."}
              ],"stopReason":"stop","timestamp":1761769747000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
        "tool-image": (
            #"""
            {"messages":[
              {"role":"user","content":"Show me docs/sunset.png.","timestamp":1761769748000},
              {"role":"assistant","content":[
                {"type":"toolCall","id":"call_1","name":"read","arguments":{"path":"docs/sunset.png"}}
              ],"stopReason":"toolUse","timestamp":1761769749000},
              {"role":"toolResult","toolCallId":"call_1","toolName":"read","content":[
                {"type":"text","text":"Read image file [image/png]"},
                {"type":"image","image":"sunset","mimeType":"image/png"}
              ],"isError":false,"timestamp":1761769750000},
              {"role":"assistant","content":[
                {"type":"text","text":"A sunset over open water."}
              ],"stopReason":"stop","timestamp":1761769751000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
        "steering": (
            #"{"messages":[\#(ask)],"streaming":true,"compacting":false,"seq":14,"draft":{"role":"assistant","content":[{"type":"text","text":"Because **PigeonKit** imports only `Foundation`"}],"stopReason":"pending"},"steering":["Mention the canImport guards too."],"followUp":["Then run the Kit tests."]}"#,
            []
        ),
        "select": dialog(
            asking: "Clear out the build folder.",
            #"{"type":"extension_ui_request","id":"d-select","method":"select","title":"Allow bash: rm -rf ios/.build?","options":["Allow","Allow for this session","Block"]}"#
        ),
        "confirm": dialog(
            asking: "Push the branch.",
            #"{"type":"extension_ui_request","id":"d-confirm","method":"confirm","title":"Push to origin/main?","message":"This pushes 3 commits straight to main, without a pull request."}"#
        ),
        "input": dialog(
            asking: "Start a branch for the dialogs.",
            #"{"type":"extension_ui_request","id":"d-input","method":"input","title":"Name the new branch","placeholder":"feature/…"}"#
        ),
        "editor": dialog(
            asking: "Commit what we have.",
            ##"{"type":"extension_ui_request","id":"d-editor","method":"editor","title":"Edit the commit message","prefill":"Answer Pi's questions from the phone\n\nRender select, confirm, input and editor dialogs in the conversation."}"##
        ),
        "shell": (
            #"""
            {"messages":[
              {"role":"bashExecution","command":"git status --short","output":" M ios/Sources/PigeonKit/Store.swift\n?? ios/Sources/PigeonUI/DialogView.swift\n","exitCode":0,"cancelled":false,"truncated":false,"timestamp":1761769746491},
              {"role":"bashExecution","command":"swift build","output":"error: no such module 'UIKit'\n","exitCode":1,"cancelled":false,"truncated":false,"timestamp":1761769747000}
            ],"streaming":false,"compacting":false}
            """#,
            []
        ),
    ]

    private static func dialog(asking question: String, _ request: String) -> Script {
        let user = #"{"role":"user","content":\#(quoted(question)),"timestamp":1761769746491}"#
        return (#"{"messages":[\#(user)],"streaming":true,"compacting":false,"dialogs":[\#(request)]}"#, [])
    }
}
