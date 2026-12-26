import Foundation

public enum Command: Equatable, Sendable {
    case hello
    case sessions
    case start(cwd: String)
    case resume(sessionID: String)
    case history(sessionID: String)
    case images(sessionID: String, images: [String])
    case send(Delivery, sessionID: String, text: String, images: [Data])
    case abort(sessionID: String)
    case close(sessionID: String)
    case archive(sessionID: String)
    case restore(sessionID: String)
    case delete(sessionID: String)
    case transcribe(audio: Data)
    case answer(sessionID: String, dialogID: String, Answer)
    case models(sessionID: String)
    case setModel(sessionID: String, Model)
    case thinkingLevels(sessionID: String)
    case setThinkingLevel(sessionID: String, level: String)
    case state(sessionID: String)
    case stats(sessionID: String)
    case compact(sessionID: String, instructions: String?)
    case commands(sessionID: String)
    case bash(sessionID: String, command: String)
    case abortBash(sessionID: String)

    func message(id: Int) throws -> Data {
        try Wire.encoder.encode(request(id: id))
    }

    private func request(id: Int) -> Request {
        switch self {
        case .hello: Request(id: id, cmd: "hello")
        case .sessions: Request(id: id, cmd: "sessions")
        case let .start(cwd): Request(id: id, cmd: "start", cwd: cwd)
        case let .resume(sessionID): Request(id: id, cmd: "resume", sessionId: sessionID)
        case let .history(sessionID): Request(id: id, cmd: "history", sessionId: sessionID)
        case let .images(sessionID, images): Request(id: id, cmd: "images", sessionId: sessionID, images: images)
        case let .send(delivery, sessionID, text, images):
            Request(
                id: id, cmd: delivery.rawValue, sessionId: sessionID, text: text,
                images: images.isEmpty ? nil : images.map { $0.base64EncodedString() }
            )
        case let .abort(sessionID): Request(id: id, cmd: "abort", sessionId: sessionID)
        case let .close(sessionID): Request(id: id, cmd: "close", sessionId: sessionID)
        case let .archive(sessionID): Request(id: id, cmd: "archive", sessionId: sessionID)
        case let .restore(sessionID): Request(id: id, cmd: "restore", sessionId: sessionID)
        case let .delete(sessionID): Request(id: id, cmd: "delete", sessionId: sessionID)
        case let .transcribe(audio): Request(id: id, cmd: "transcribe", audio: audio)
        case let .answer(sessionID, dialogID, answer):
            switch answer {
            case let .value(value): Request(id: id, cmd: "answer", sessionId: sessionID, dialogId: dialogID, value: value)
            case let .confirmed(confirmed): Request(id: id, cmd: "answer", sessionId: sessionID, dialogId: dialogID, confirmed: confirmed)
            case .cancelled: Request(id: id, cmd: "answer", sessionId: sessionID, dialogId: dialogID, cancelled: true)
            }
        case let .models(sessionID): Request(id: id, cmd: "models", sessionId: sessionID)
        case let .setModel(sessionID, model):
            Request(id: id, cmd: "set_model", sessionId: sessionID, provider: model.provider, modelId: model.id)
        case let .thinkingLevels(sessionID): Request(id: id, cmd: "thinking_levels", sessionId: sessionID)
        case let .setThinkingLevel(sessionID, level): Request(id: id, cmd: "set_thinking_level", sessionId: sessionID, level: level)
        case let .state(sessionID): Request(id: id, cmd: "state", sessionId: sessionID)
        case let .stats(sessionID): Request(id: id, cmd: "stats", sessionId: sessionID)
        case let .compact(sessionID, instructions): Request(id: id, cmd: "compact", sessionId: sessionID, instructions: instructions)
        case let .commands(sessionID): Request(id: id, cmd: "commands", sessionId: sessionID)
        case let .bash(sessionID, command): Request(id: id, cmd: "bash", sessionId: sessionID, command: command)
        case let .abortBash(sessionID): Request(id: id, cmd: "abort_bash", sessionId: sessionID)
        }
    }
}

public enum Answer: Equatable, Sendable {
    case value(String)
    case confirmed(Bool)
    case cancelled
}

public enum Delivery: String, Sendable {
    case prompt
    case steer
    case followUp = "follow_up"

    public func when(busy: Bool) -> Delivery {
        busy && self == .prompt ? .steer : self
    }
}

public struct CoreError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct ProtocolMismatch: LocalizedError, Equatable, Sendable {
    public let pigeondVersion: Int

    public var errorDescription: String? {
        let versions = "it speaks protocol \(pigeondVersion), this app speaks \(CoreClient.protocolVersion)."
        return pigeondVersion < CoreClient.protocolVersion
            ? "pigeond is older than this app: \(versions) Update pigeond on the computer."
            : "pigeond is newer than this app: \(versions) Update the app."
    }
}

struct Request: Encodable {
    let id: Int
    let cmd: String
    var sessionId: String?
    var cwd: String?
    var text: String?
    var images: [String]?
    var audio: Data?
    var dialogId: String?
    var value: String?
    var confirmed: Bool?
    var cancelled: Bool?
    var provider: String?
    var modelId: String?
    var level: String?
    var instructions: String?
    var command: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case cmd
        case sessionId = "session_id"
        case cwd
        case text
        case images
        case audio
        case dialogId = "dialog_id"
        case value
        case confirmed
        case cancelled
        case provider
        case modelId = "model_id"
        case level
        case instructions
        case command
    }
}

struct Envelope: Decodable {
    let id: Int?
    let ok: Bool?
    let error: String?
    let event: String?
}

struct Event: Decodable {
    let event: String
    let sessionId: String
    let pi: Record?
    let seq: Int?
    let dialogId: String?

    private enum CodingKeys: String, CodingKey {
        case event
        case sessionId = "session_id"
        case pi
        case seq
        case dialogId = "dialog_id"
    }
}

enum Wire {
    static let encoder = JSONEncoder()
    static let decoder = JSONDecoder()
}
