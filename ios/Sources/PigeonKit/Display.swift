import Foundation

public struct Display: Equatable, Sendable {
    public static let key = "display"

    public enum Level: String, CaseIterable, Codable, Sendable {
        case full, short, hidden
    }

    public enum Outcome: Equatable, Sendable {
        case pending, running, succeeded, failed
    }

    public enum Row: Equatable, Sendable {
        case block(Block)
        case thinking
        case tools([Outcome], thinking: Bool = false)
        case sent(Letter)
        case received(Letter)
    }

    public struct Entry: Equatable, Identifiable, Sendable {
        public let id: Int
        public let message: Message
        public var rows: [Row]
    }

    public var thinking = Level.full
    public var tools = Level.full
    public var letters = Level.full

    public init() {}

    public func entries(of messages: [Message], draft: Message?, results: [String: Message], running: Set<String>) -> [Entry] {
        var entries: [Entry] = []
        for (id, message) in messages.enumerated() {
            append(message, id: id, streaming: false, to: &entries, results: results, running: running)
        }
        if let draft {
            append(draft, id: messages.count, streaming: true, to: &entries, results: results, running: running)
        }
        return entries
    }

    func append(_ message: Message, id: Int, streaming: Bool, to entries: inout [Entry], results: [String: Message], running: Set<String>) {
        switch message.role {
        case .toolResult:
            return
        case .assistant:
            var rows = rows(of: message, streaming: streaming, results: results, running: running)
            if case let .tools(more, thinking) = rows.first, let last = entries.last, Self.endsInATally(last),
               case let .tools(outcomes, _) = last.rows.last {
                entries[entries.count - 1].rows[last.rows.count - 1] = .tools(outcomes + more, thinking: thinking)
                rows.removeFirst()
            }
            if !rows.isEmpty || Self.stopped(message) {
                entries.append(Entry(id: id, message: message, rows: rows))
            }
        case .user:
            if let letter = message.letter {
                switch letters {
                case .full: entries.append(Entry(id: id, message: message, rows: []))
                case .short: entries.append(Entry(id: id, message: message, rows: [.received(letter)]))
                case .hidden: break
                }
            } else {
                entries.append(Entry(id: id, message: message, rows: []))
            }
        default:
            entries.append(Entry(id: id, message: message, rows: []))
        }
    }

    public func level(ofQueued text: String) -> Level {
        Letter(received: text) == nil ? .full : letters
    }

    func rows(of message: Message, streaming: Bool, results: [String: Message], running: Set<String>) -> [Row] {
        var rows: [Row] = []
        for (index, block) in message.blocks.enumerated() {
            switch block {
            case .thinking:
                switch thinking {
                case .full: rows.append(.block(block))
                case .short where streaming && index == message.blocks.indices.last:
                    if tools != .short {
                        rows.append(.thinking)
                    } else if case let .tools(outcomes, _) = rows.last {
                        rows[rows.count - 1] = .tools(outcomes, thinking: true)
                    } else {
                        rows.append(.tools([], thinking: true))
                    }
                case .short, .hidden: break
                }
            case let .toolCall(call):
                if let letter = call.letter {
                    switch letters {
                    case .full: rows.append(.block(block))
                    case .short: rows.append(.sent(letter))
                    case .hidden: break
                    }
                } else {
                    switch tools {
                    case .full: rows.append(.block(block))
                    case .short:
                        let outcome = Self.outcome(of: call, results: results, running: running)
                        if case let .tools(outcomes, _) = rows.last {
                            rows[rows.count - 1] = .tools(outcomes + [outcome])
                        } else {
                            rows.append(.tools([outcome]))
                        }
                    case .hidden: break
                    }
                    if tools != .full, let result = results[call.id] {
                        rows += result.images.map { .block(.image($0)) }
                    }
                }
            case .text, .image:
                rows.append(.block(block))
            case .other:
                break
            }
        }
        return rows
    }

    static func endsInATally(_ entry: Entry) -> Bool {
        guard case .tools = entry.rows.last else { return false }
        return !stopped(entry.message)
    }

    private static func stopped(_ message: Message) -> Bool {
        message.stopReason == "error" || message.stopReason == "aborted"
    }

    private static func outcome(of call: ToolCall, results: [String: Message], running: Set<String>) -> Outcome {
        if running.contains(call.id) { return .running }
        guard let result = results[call.id] else { return .pending }
        return result.isError ? .failed : .succeeded
    }
}

extension Display: RawRepresentable {
    private struct Stored: Codable {
        var thinking: Level
        var tools: Level
        var letters: Level
    }

    public init?(rawValue: String) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(rawValue.utf8)) else { return nil }
        thinking = stored.thinking
        tools = stored.tools
        letters = stored.letters
    }

    public var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try? encoder.encode(Stored(thinking: thinking, tools: tools, letters: letters))
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
