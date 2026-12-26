import Foundation
import PigeonKit
import Testing

@MainActor
final class FakeCore: CoreTransport {
    var onMessage: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private var unread: [Data] = []
    private var reader: CheckedContinuation<Data, Error>?

    func open() async throws {}

    func send(_ message: Data) throws {
        if let reader {
            self.reader = nil
            reader.resume(returning: message)
        } else {
            unread.append(message)
        }
    }

    private(set) var closed = false

    func close() {
        drop(nil)
    }

    func drop(_ error: Error?) {
        closed = true
        onClose?(error)
    }

    func nextRequest() async throws -> [String: Any] {
        let message = unread.isEmpty ? try await unsent() : unread.removeFirst()
        return try #require(JSONSerialization.jsonObject(with: message) as? [String: Any])
    }

    private func unsent() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader in
                if Task.isCancelled { reader.resume(throwing: CancellationError()) } else { self.reader = reader }
            }
        } onCancel: {
            Task { @MainActor in self.stopReading() }
        }
    }

    private func stopReading() {
        reader?.resume(throwing: CancellationError())
        reader = nil
    }

    var sentNothing: Bool { unread.isEmpty }

    func emit(_ json: String) {
        onMessage?(Data(json.utf8))
    }

    func greet(speaking version: Int = CoreClient.protocolVersion) async throws {
        try await answer("hello", with: #""protocol":\#(version)"#)
    }

    func answer(_ command: String, with payload: String) async throws {
        let request = try await nextRequest()
        try #require(request["cmd"] as? String == command, "expected \(command), got \(request)")
        let id = try #require(request["id"] as? Int)
        emit(#"{"id":\#(id),"ok":true,\#(payload)}"#)
    }
}
