import Foundation
import Observation
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

@MainActor
public protocol Recorder: AnyObject {
    func start() async throws
    func stop() throws -> Data
    func cancel()
}

@MainActor
@Observable
public final class Draft {
    public enum Voice: Equatable, Sendable {
        case idle
        case recording
        case transcribing
        case failed(String)
    }

    public var text: String
    public private(set) var images: [Data]
    public private(set) var voice = Voice.idle
    public private(set) var sending = false

    static let maximumImageBytes = 45 << 20

    @ObservationIgnored private let recorder: any Recorder
    @ObservationIgnored private let transcribe: (Data) async throws -> String
    @ObservationIgnored private var audio: Data?

    public init(
        text: String = "",
        images: [Data] = [],
        recorder: any Recorder,
        transcribe: @escaping (Data) async throws -> String
    ) {
        self.text = text
        self.images = images
        self.recorder = recorder
        self.transcribe = transcribe
    }

    isolated deinit {
        if voice == .recording { recorder.cancel() }
    }

    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty
    }

    public var composing: Bool {
        !isEmpty || voice != .idle
    }

    public var shellCommand: String? {
        guard text.hasPrefix("!"), images.isEmpty else { return nil }
        let command = text.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        return command.isEmpty ? nil : command
    }

    public func suggestions(from commands: [SlashCommand]) -> [SlashCommand] {
        guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
        let query = text.dropFirst()
        return query.isEmpty ? commands : commands.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    public func choose(_ command: SlashCommand) {
        text = "/\(command.name) "
    }

    public func attach(_ image: Data) throws {
        let image = try Self.jpegOrPNG(image)
        guard images.reduce(image.count, { $0 + $1.count }) <= Self.maximumImageBytes else {
            throw CoreError("One message carries at most \(Self.maximumImageBytes >> 20) MB of images.")
        }
        images.append(image)
    }

    public func detach(at index: Int) {
        images.remove(at: index)
    }

    public func record() async {
        do {
            try await recorder.start()
            voice = .recording
        } catch {
            voice = .failed(error.localizedDescription)
        }
    }

    public func finish() async {
        guard voice == .recording else { return }
        do {
            audio = try recorder.stop()
        } catch {
            voice = .failed(error.localizedDescription)
            return
        }
        await transcribeAudio()
    }

    public func finish(then deliver: () -> Void) async {
        await finish()
        if voice == .idle, !isEmpty { deliver() }
    }

    public func retry() async {
        if audio == nil { await record() } else { await transcribeAudio() }
    }

    public func discard() {
        if voice == .recording { recorder.cancel() }
        audio = nil
        voice = .idle
    }

    public func send(_ deliver: (String, [Data]) async -> Bool) async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        let (sentText, sentImages) = (text, images)
        guard await deliver(sentText, sentImages) else { return }
        if text == sentText { text = "" }
        if images.starts(with: sentImages) { images.removeFirst(sentImages.count) }
    }

    private func transcribeAudio() async {
        guard let audio else { return }
        voice = .transcribing
        do {
            let transcript = try await transcribe(audio)
            text = [text, transcript].filter { !$0.isEmpty }.joined(separator: " ")
            self.audio = nil
            voice = .idle
        } catch {
            voice = .failed(error.localizedDescription)
        }
    }

    static func jpegOrPNG(_ image: Data) throws -> Data {
        if image.starts(with: [0xFF, 0xD8, 0xFF]) || image.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return image }
        #if canImport(ImageIO)
        let jpeg = NSMutableData()
        if let source = CGImageSourceCreateWithData(image as CFData, nil),
           let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)
        {
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            if CGImageDestinationFinalize(destination) { return jpeg as Data }
        }
        #endif
        throw CoreError("Pigeon cannot read this image.")
    }
}
