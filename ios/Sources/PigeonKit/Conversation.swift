import Observation

@Observable
public final class Conversation {
    public enum Activity: Equatable, Sendable {
        case compacting
        case retrying(attempt: Int, of: Int, error: String)
    }

    public private(set) var messages: [Message] = [] {
        didSet {
            results = Self.results(of: messages)
            finished = nil
        }
    }
    public private(set) var results: [String: Message] = [:]
    public private(set) var draft: Message? {
        didSet {
            if drafting != (draft != nil) { drafting = draft != nil }
        }
    }
    public private(set) var drafting = false {
        didSet { finished = nil }
    }
    public private(set) var running: Set<String> = [] {
        didSet { finished = nil }
    }
    public private(set) var busy = false
    public private(set) var activity: Activity?
    public private(set) var steering: [String] = []
    public private(set) var followUp: [String] = []
    public private(set) var dialogs: [Dialog] = []
    public internal(set) var shell: Shell?
    @ObservationIgnored private(set) var applied: Int?
    @ObservationIgnored private var finished: (display: Display, entries: [Display.Entry], held: Display.Entry?)?

    public init() {}

    init(_ history: HistoryReply) {
        messages = history.messages
        results = Self.results(of: messages)
        draft = history.draft
        drafting = history.draft != nil
        running = Set(history.running?.compactMap(\.toolCallId) ?? [])
        busy = history.streaming ?? false
        activity = history.compacting == true ? .compacting : nil
        steering = history.steering ?? []
        followUp = history.followUp ?? []
        dialogs = history.dialogs ?? []
        applied = history.seq
    }

    public func entries(_ display: Display) -> [Display.Entry] {
        split(display).entries
    }

    public func liveEntries(_ display: Display) -> [Display.Entry] {
        guard let draft else { return [] }
        var entries = split(display).held.map { [$0] } ?? []
        display.append(draft, id: messages.count, streaming: true, to: &entries, results: results, running: running)
        return entries
    }

    private func split(_ display: Display) -> (entries: [Display.Entry], held: Display.Entry?) {
        let (messages, results, running, drafting) = (messages, results, running, drafting)
        if let finished, finished.display == display { return (finished.entries, finished.held) }
        var entries = display.entries(of: messages, draft: nil, results: results, running: running)
        let held = drafting && entries.last.map(Display.endsInATally) == true ? entries.removeLast() : nil
        finished = (display, entries, held)
        return (entries, held)
    }

    private static func results(of messages: [Message]) -> [String: Message] {
        Dictionary(
            messages.compactMap { message in message.role == .toolResult ? message.toolCallID.map { ($0, message) } : nil },
            uniquingKeysWith: { $1 }
        )
    }

    func apply(_ record: Record, seq: Int? = nil) {
        if let seq, record.type != "bash_execution_update" {
            if let applied, seq <= applied { return }
            applied = seq
        }
        switch record.type {
        case "agent_start":
            busy = true
        case "agent_settled":
            settle()
        case "closed":
            settle()
            dialogs = []
            applied = nil
        case "extension_ui_request":
            if let dialog = record.dialog, !dialogs.contains(where: { $0.id == dialog.id }) { dialogs.append(dialog) }
        case "dialog_closed":
            dialogs.removeAll { $0.id == record.id }
        case "bash_execution_update":
            shell?.append(record.delta ?? "")
        case "queue_update":
            steering = record.steering ?? []
            followUp = record.followUp ?? []
        case "message_start" where record.message?.role == .assistant:
            draft = record.message
        case "message_update":
            if let delta = record.assistantMessageEvent {
                var message = draft ?? .draft
                message.apply(delta)
                draft = message
            }
        case "message_end":
            guard let message = record.message else { return }
            if !messages.contains(message) { messages.append(message) }
            if message.role == .assistant { draft = nil }
        case "tool_execution_start":
            if let id = record.toolCallId { running.insert(id) }
        case "tool_execution_end":
            if let id = record.toolCallId { running.remove(id) }
        case "compaction_start":
            activity = .compacting
        case "auto_retry_start":
            activity = .retrying(
                attempt: record.attempt ?? 1, of: record.maxAttempts ?? 1, error: record.errorMessage ?? ""
            )
        case "compaction_end", "auto_retry_end":
            activity = nil
        default:
            break
        }
    }

    func finishShell(_ result: BashReply?) {
        if let shell, let result {
            messages.append(Message(command: shell.command, output: result.output, exitCode: result.exitCode))
        }
        shell = nil
    }

    private func settle() {
        busy = false
        draft = nil
        running = []
        activity = nil
        steering = []
        followUp = []
    }
}
