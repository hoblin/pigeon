import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
public final class Socket: CoreTransport {
    public var onMessage: ((Data) -> Void)?
    public var onClose: ((Error?) -> Void)?

    private let url: URL
    private var task: URLSessionWebSocketTask?
    private var partial = Data()

    public init(url: URL) {
        self.url = url
    }

    public func open() async throws {
        let task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 64 << 20
        self.task = task
        partial = Data()
        task.resume()
        receive(on: task)
    }

    public func send(_ message: Data) throws {
        guard let task else { throw CoreError("not connected") }
        task.send(.string(String(decoding: message, as: UTF8.self))) { error in
            guard let error else { return }
            Task { @MainActor in if self.task === task { self.fail(task, error) } }
        }
    }

    public func close() {
        close(because: nil)
    }

    private func close(because error: Error?) {
        guard let task else { return }
        self.task = nil
        task.cancel(with: .goingAway, reason: nil)
        onClose?(error)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { result in
            Task { @MainActor in
                guard self.task === task else { return }
                switch result {
                case let .success(.string(text)): self.deliver(Data(text.utf8))
                case let .success(.data(data)): self.deliver(data)
                case .success: break
                case let .failure(error): return self.fail(task, error)
                }
                self.receive(on: task)
            }
        }
    }

    private func fail(_ task: URLSessionWebSocketTask, _ error: Error) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        close(because: ConnectionFailure(url: url, status: status, error: error))
    }

    private func deliver(_ chunk: Data) {
        #if canImport(FoundationNetworking)
        // Linux Foundation hands over each ~4 KB curl chunk as its own message; a message is whole once it parses.
        partial += chunk
        guard (try? JSONSerialization.jsonObject(with: partial)) != nil else { return }
        let message = partial
        partial = Data()
        #else
        let message = chunk
        #endif
        onMessage?(message)
    }
}

public struct ConnectionFailure: LocalizedError, Equatable {
    public let errorDescription: String?

    public init(url: URL, status: Int?, error: Error) {
        let error = error as NSError
        let reason = "\(error.localizedDescription) (\(error.domain) \(error.code))"
        errorDescription = switch status {
        case nil: "Connecting to \(url.absoluteString) failed before the WebSocket handshake: \(reason)"
        case 101: "The connection to \(url.absoluteString) dropped: \(reason)"
        case let status?: "\(url.absoluteString) refused the WebSocket handshake with HTTP \(status)."
        }
    }
}

extension URL {
    public init?(pigeond address: String) {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard var components = URLComponents(string: address.contains("://") ? address : "ws://\(address)"),
              ["ws", "wss"].contains(components.scheme),
              components.host?.isEmpty == false
        else { return nil }
        if components.port == nil { components.port = 8780 }
        guard let url = components.url else { return nil }
        self = url
    }
}
