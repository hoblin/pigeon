import Foundation

@MainActor
public protocol CoreTransport: AnyObject {
    var onMessage: ((Data) -> Void)? { get set }
    var onClose: ((Error?) -> Void)? { get set }
    func open() async throws
    func send(_ message: Data) throws
    func close()
}

@MainActor
public final class CoreClient {
    public nonisolated static let protocolVersion = 1

    var onEvent: ((Event) -> Void)?

    private let transport: CoreTransport
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var connected = false
    private var closed: CheckedContinuation<Error?, Never>?
    private var dropped: Error?

    public init(transport: CoreTransport) {
        self.transport = transport
        transport.onMessage = { [weak self] message in self?.receive(message) }
        transport.onClose = { [weak self] error in self?.lost(error) }
    }

    func connect() async throws {
        try await transport.open()
        connected = true
        dropped = nil
    }

    func greet() async throws {
        let spoken: Int
        do {
            spoken = try await request(.hello, as: HelloReply.self).version
        } catch let error as CoreError where error.message.hasPrefix("unknown variant `hello`") {
            spoken = 0
        }
        guard spoken == Self.protocolVersion else { throw ProtocolMismatch(pigeondVersion: spoken) }
    }

    func untilDisconnected() async -> Error? {
        guard connected else { return dropped }
        return await withCheckedContinuation { closed = $0 }
    }

    func disconnect() {
        transport.close()
    }

    public func request(_ command: Command) async throws -> Data {
        nextID += 1
        let id = nextID
        let message = try command.message(id: id)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do { try transport.send(message) }
            catch { pending.removeValue(forKey: id)?.resume(throwing: error) }
        }
    }

    func request<Reply: Decodable>(_ command: Command, as _: Reply.Type) async throws -> Reply {
        try await Wire.decoder.decode(Reply.self, from: request(command))
    }

    private func receive(_ message: Data) {
        guard let envelope = try? Wire.decoder.decode(Envelope.self, from: message) else { return }
        if envelope.event != nil {
            if let event = try? Wire.decoder.decode(Event.self, from: message) { onEvent?(event) }
            return
        }
        guard let id = envelope.id, let continuation = pending.removeValue(forKey: id) else { return }
        if envelope.ok == true { continuation.resume(returning: message) }
        else { continuation.resume(throwing: CoreError(envelope.error ?? "unknown error")) }
    }

    private func lost(_ error: Error?) {
        connected = false
        dropped = error
        let waiting = pending
        pending = [:]
        for continuation in waiting.values { continuation.resume(throwing: error ?? CoreError("connection lost")) }
        closed?.resume(returning: error)
        closed = nil
    }
}
