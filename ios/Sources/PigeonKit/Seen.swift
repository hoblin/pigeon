import Foundation

public struct Seen: Equatable, Sendable {
    private var since: Date
    private var looked: [Session.ID: Date] = [:]

    public init(since: Date = .now) {
        self.since = since
    }

    public mutating func look(at id: Session.ID, at time: Date = .now) {
        looked[id] = time
    }

    public func unseen(_ session: Session) -> Bool {
        guard session.activity != .working, let activeAt = session.activeAt else { return false }
        return activeAt > looked[session.id] ?? since
    }
}

extension Seen: RawRepresentable {
    private struct Stored: Codable {
        var since: Date
        var looked: [Session.ID: Date]
    }

    public init?(rawValue: String) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(rawValue.utf8)) else { return nil }
        since = stored.since
        looked = stored.looked
    }

    public var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try? encoder.encode(Stored(since: since, looked: looked))
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
