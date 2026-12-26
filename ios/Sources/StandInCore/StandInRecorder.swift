import Foundation
import PigeonKit

@MainActor
public final class StandInRecorder: Recorder {
    public private(set) var recording = false
    public var refusal: String?

    public init(refusal: String? = nil) {
        self.refusal = refusal
    }

    public func start() async throws {
        if let refusal { throw CoreError(refusal) }
        recording = true
    }

    public func stop() throws -> Data {
        recording = false
        return Data("RIFF".utf8)
    }

    public func cancel() {
        recording = false
    }
}
