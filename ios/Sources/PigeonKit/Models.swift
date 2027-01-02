import Foundation

public struct Directory: Decodable, Identifiable, Equatable, Sendable {
    public let cwd: String
    public internal(set) var sessions: [Session]

    public var id: String { cwd }
}

public struct Session: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let agentName: String?
    public let name: String?
    public let live: Bool
    public let terminal: Bool
    public let archived: Bool
    public internal(set) var working: Bool
    public internal(set) var dialogs: Set<String>
    public internal(set) var activeAt: Date?

    public enum Activity: Sendable {
        case stored
        case ready
        case working
        case asking
    }

    public var closable: Bool { live && !terminal }

    public var archivable: Bool { !terminal && !working && dialogs.isEmpty }

    public var deletable: Bool { !terminal }

    public enum Action: Sendable {
        case archive
        case restore
        case delete
        case close

        public var returnsToTheList: Bool { self == .archive || self == .delete }
    }

    public var actions: [Action] {
        if archived { return deletable ? [.restore, .delete] : [.restore] }
        return (archivable ? [.archive] : []) + (closable ? [.close] : [])
    }

    public var activity: Activity {
        if !live { return .stored }
        if !dialogs.isEmpty { return .asking }
        return working ? .working : .ready
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, live, terminal, archived, working, dialogs
        case agentName = "agent_name"
        case activeAt = "active_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        agentName = try container.decodeIfPresent(String.self, forKey: .agentName)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        live = try container.decode(Bool.self, forKey: .live)
        terminal = try container.decode(Bool.self, forKey: .terminal)
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        working = try container.decodeIfPresent(Bool.self, forKey: .working) ?? false
        dialogs = try container.decodeIfPresent(Set<String>.self, forKey: .dialogs) ?? []
        activeAt = try container.decodeIfPresent(String.self, forKey: .activeAt).flatMap {
            try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0)
        }
    }
}

public struct Message: Decodable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
        case toolResult
        case compactionSummary
        case bashExecution
        case other
    }

    public let role: Role
    public internal(set) var blocks: [Block]
    public let toolCallID: String?
    public let isError: Bool
    public let stopReason: String?
    public let errorMessage: String?
    public let summary: String?
    public let command: String?
    public let output: String?
    public let exitCode: Int?
    public let timestamp: Int?
    public let diff: Diff?

    public var text: String {
        blocks.compactMap { if case let .text(text) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    public var images: [Picture] {
        blocks.compactMap { if case let .image(picture) = $0 { picture } else { nil } }
    }

    public var letter: Letter? {
        role == .user ? Letter(received: text) : nil
    }

    public var notice: String? {
        role == .user ? Message.notice(in: text) : nil
    }

    public static func notice(in text: String) -> String? {
        if let match = text.wholeMatch(of: /(?s)<pigeon-notice>\n(.*)\n<\/pigeon-notice>\n.*/) {
            return String(match.1)
        }
        let mark = "Pigeon: "
        return text.hasPrefix(mark) ? String(text.dropFirst(mark.count)) : nil
    }

    static let draft = Message(role: .assistant)

    private init(role: Role, command: String? = nil, output: String? = nil, exitCode: Int? = nil) {
        self.role = role
        blocks = []
        toolCallID = nil
        isError = false
        stopReason = nil
        errorMessage = nil
        summary = nil
        self.command = command
        self.output = output
        self.exitCode = exitCode
        timestamp = nil
        diff = nil
    }

    init(command: String, output: String, exitCode: Int?) {
        self.init(role: .bashExecution, command: command, output: output, exitCode: exitCode)
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case content
        case toolCallID = "toolCallId"
        case isError
        case stopReason
        case errorMessage
        case summary
        case command
        case output
        case exitCode
        case timestamp
        case details
    }

    private struct Details: Decodable {
        let diff: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try Role(rawValue: container.decode(String.self, forKey: .role)) ?? .other
        if let text = try? container.decode(String.self, forKey: .content) {
            blocks = [.text(text)]
        } else {
            blocks = try container.decodeIfPresent([Block].self, forKey: .content) ?? []
        }
        toolCallID = try container.decodeIfPresent(String.self, forKey: .toolCallID)
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        stopReason = try container.decodeIfPresent(String.self, forKey: .stopReason)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        command = try container.decodeIfPresent(String.self, forKey: .command)
        output = try container.decodeIfPresent(String.self, forKey: .output)
        exitCode = try container.decodeIfPresent(Int.self, forKey: .exitCode)
        timestamp = try container.decodeIfPresent(Int.self, forKey: .timestamp)
        let details = try? container.decodeIfPresent(Details.self, forKey: .details)
        diff = details?.diff.map { Diff($0) }
    }

    mutating func apply(_ delta: Delta) {
        guard let index = delta.contentIndex else { return }
        while blocks.count <= index { blocks.append(.other) }
        switch delta.type {
        case "text_delta": blocks[index] = .text((blocks[index].text ?? "") + (delta.delta ?? ""))
        case "thinking_delta": blocks[index] = .thinking((blocks[index].thinking ?? "") + (delta.delta ?? ""))
        case "text_start": blocks[index] = .text("")
        case "thinking_start": blocks[index] = .thinking("")
        case "text_end": if let content = delta.content { blocks[index] = .text(content) }
        case "thinking_end": if let content = delta.content { blocks[index] = .thinking(content) }
        case "toolcall_start": blocks[index] = .toolCall(ToolCall(id: delta.id ?? "", name: delta.toolName ?? ""))
        case "toolcall_end": if let call = delta.toolCall { blocks[index] = .toolCall(call) }
        default: break
        }
    }
}

public enum Block: Decodable, Equatable, Sendable {
    case text(String)
    case thinking(String)
    case toolCall(ToolCall)
    case image(Picture)
    case other

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case thinking
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "text": self = try .text(container.decode(String.self, forKey: .text))
        case "thinking": self = try .thinking(container.decode(String.self, forKey: .thinking))
        case "toolCall": self = try .toolCall(ToolCall(from: decoder))
        case "image": self = try .image(Picture(from: decoder))
        default: self = .other
        }
    }

    var text: String? { if case let .text(text) = self { text } else { nil } }
    var thinking: String? { if case let .thinking(thinking) = self { thinking } else { nil } }
}

public struct Picture: Decodable, Equatable, Sendable {
    public let reference: String
    public let mimeType: String

    private enum CodingKeys: String, CodingKey {
        case reference = "image"
        case mimeType
    }
}

public struct ToolCall: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let arguments: [String: JSON]
    public let written: Diff?

    init(id: String, name: String) {
        self.id = id
        self.name = name
        arguments = [:]
        written = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case arguments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        arguments = try container.decode([String: JSON].self, forKey: .arguments)
        if name == "write", case let .string(content) = arguments["content"] {
            written = Diff(written: content)
        } else {
            written = nil
        }
    }

    public func diff(given result: Message?) -> Diff? {
        guard let result else { return written }
        return result.isError ? nil : result.diff ?? written
    }

    public func expands(given result: Message?) -> Bool {
        !arguments.isEmpty || result?.text.isEmpty == false || diff(given: result) != nil
    }

    private var lead: String? { ["command", "path"].first { arguments[$0] != nil } }

    public var detail: String {
        if let lead, let argument = arguments[lead] { return argument.text }
        return arguments.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.text)" }.joined(separator: ", ")
    }

    /// Pi's `write` content and `edit` replacements: its current `edits`, and the top-level pair older sessions carry.
    private static let drawnByDiff: Set = ["content", "edits", "oldText", "newText"]

    public func fullArguments(besidesDiff: Bool) -> String {
        let others = arguments
            .filter { $0.key != lead && !(besidesDiff && Self.drawnByDiff.contains($0.key)) }
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.text)" }
        let lines = ([lead.flatMap { arguments[$0]?.text }].compactMap { $0 } + others)
            .joined(separator: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard lines.count > Diff.shown else { return lines.joined(separator: "\n") }
        return (lines.prefix(Diff.shown) + ["… \(lines.count - Diff.shown) more lines"]).joined(separator: "\n")
    }

    public var letter: Letter? {
        guard name == "send_to_session", let to = arguments["session_name"]?.text else { return nil }
        return Letter(session: to, text: arguments["message"]?.text ?? "")
    }
}

public struct Letter: Equatable, Sendable {
    public let session: String
    public let text: String

    public init(session: String, text: String) {
        self.session = session
        self.text = text
    }

    public init?(received: String) {
        if let match = received.wholeMatch(of: /(?s)<session-message from="([^"]+)">\n(.*)\n<\/session-message>\n.*/) {
            self.init(session: String(match.1), text: String(match.2))
        } else if let match = received.prefixMatch(of: /From session (\S+) \(reply with send_to_session\):\n\n/) {
            self.init(session: String(match.1), text: String(received[match.range.upperBound...]))
        } else {
            return nil
        }
    }
}

public enum JSON: Decodable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSON])
    case object([String: JSON])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSON].self) { self = .array(value) }
        else { self = try .object(container.decode([String: JSON].self)) }
    }

    var text: String {
        switch self {
        case let .string(value): value
        case let .number(value): Int(exactly: value).map(String.init) ?? String(value)
        case let .bool(value): String(value)
        case let .array(values): "[" + values.map(\.text).joined(separator: ", ") + "]"
        case let .object(values): "{" + values.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.text)" }.joined(separator: ", ") + "}"
        case .null: "null"
        }
    }
}

public struct Dialog: Decodable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        case select
        case confirm
        case input
        case editor
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let message: String?
    public let options: [String]?
    public let placeholder: String?
    public let prefill: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case kind = "method"
        case title
        case message
        case options
        case placeholder
        case prefill
    }
}

public struct Model: Decodable, Hashable, Identifiable, Sendable {
    public let provider: String
    public let id: String
    public let name: String?

    public init(provider: String, id: String, name: String? = nil) {
        self.provider = provider
        self.id = id
        self.name = name
    }

    public var title: String {
        if let name, !name.isEmpty, name != id { return name }
        let base = id.split(separator: "/").last ?? Substring(id)
        var words: [String] = []
        for part in base.split(whereSeparator: { "-_:".contains($0) }) {
            if let last = words.last, last.count <= 2, part.count <= 2,
               last.allSatisfy(\.isNumber), part.allSatisfy(\.isNumber) {
                words[words.count - 1] += ".\(part)"
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        return words.joined(separator: " ")
    }
}

public struct SlashCommand: Decodable, Equatable, Identifiable, Sendable {
    public let name: String
    public let description: String?
    public let source: String

    public var id: String { name }
}

public struct Shell: Equatable, Sendable {
    public let command: String
    public private(set) var output = ""

    static let kept = 16384

    init(command: String) {
        self.command = command
    }

    mutating func append(_ delta: String) {
        output = String((output + delta).suffix(Self.kept))
    }
}

public struct Status: Equatable, Sendable {
    public internal(set) var model: Model?
    public internal(set) var thinkingLevel: String?
    public internal(set) var cost: Double?
    public internal(set) var contextPercent: Double?
    public internal(set) var models: [Model] = []
    public internal(set) var levels: [String] = []

    public init() {}

    public var contextFill: String? {
        contextPercent.map { "\(Int($0.rounded()))%" }
    }

    public var spent: String? {
        cost.map { String(format: "$%.2f", $0) }
    }
}

struct Record: Decodable {
    let type: String
    var message: Message?
    var assistantMessageEvent: Delta?
    var toolCallId: String?
    var attempt: Int?
    var maxAttempts: Int?
    var errorMessage: String?
    var steering: [String]?
    var followUp: [String]?
    var id: String?
    var dialog: Dialog?
    var delta: String?
    var level: String?

    private enum CodingKeys: String, CodingKey {
        case type
        case message
        case assistantMessageEvent
        case toolCallId
        case attempt
        case maxAttempts
        case errorMessage
        case steering
        case followUp
        case id
        case delta
        case level
    }
}

extension Record {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        if type == "extension_ui_request" {
            dialog = try? Dialog(from: decoder)
        } else {
            message = try container.decodeIfPresent(Message.self, forKey: .message)
        }
        assistantMessageEvent = try container.decodeIfPresent(Delta.self, forKey: .assistantMessageEvent)
        toolCallId = try container.decodeIfPresent(String.self, forKey: .toolCallId)
        attempt = try container.decodeIfPresent(Int.self, forKey: .attempt)
        maxAttempts = try container.decodeIfPresent(Int.self, forKey: .maxAttempts)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        steering = try container.decodeIfPresent([String].self, forKey: .steering)
        followUp = try container.decodeIfPresent([String].self, forKey: .followUp)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        delta = try container.decodeIfPresent(String.self, forKey: .delta)
        level = try container.decodeIfPresent(String.self, forKey: .level)
    }
}

struct Delta: Decodable {
    let type: String
    let contentIndex: Int?
    let delta: String?
    let content: String?
    let id: String?
    let toolName: String?
    let toolCall: ToolCall?
}

struct HelloReply: Decodable {
    let version: Int

    private enum CodingKeys: String, CodingKey {
        case version = "protocol"
    }
}

struct SessionsReply: Decodable {
    let directories: [Directory]
}

struct SessionReply: Decodable {
    let session: Session
}

struct TranscriptReply: Decodable {
    let text: String
}

struct ImagesReply: Decodable {
    struct Image: Decodable {
        let data: Data
    }

    let images: [String: Image]
}

struct SentReply: Decodable {
    let images: [String]?
}

struct HistoryReply: Decodable {
    let messages: [Message]
    let streaming: Bool?
    let compacting: Bool?
    let dialogs: [Dialog]?
    let seq: Int?
    let draft: Message?
    let running: [Record]?
    let steering: [String]?
    let followUp: [String]?
}

struct ModelsReply: Decodable {
    let models: [Model]
}

struct ModelReply: Decodable {
    let model: Model
}

struct LevelsReply: Decodable {
    let levels: [String]
}

struct StateReply: Decodable {
    let model: Model?
    let thinkingLevel: String?
}

struct StatsReply: Decodable {
    struct Usage: Decodable {
        let percent: Double?
    }

    let cost: Double?
    let contextUsage: Usage?
}

struct CommandsReply: Decodable {
    let commands: [SlashCommand]
}

struct BashReply: Decodable {
    let output: String
    let exitCode: Int?
}
