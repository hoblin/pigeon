import Foundation

public struct Computer: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var url: URL

    public var id: String { address }

    public var address: String { "\(url.host ?? ""):\(url.port ?? 8780)" }
}

extension Computer {
    public init?(address: String) {
        guard let url = URL(pigeond: address), let host = url.host else { return nil }
        self.init(name: host, url: url)
    }

    public init?(pairing link: URL) {
        guard link.scheme == "pigeon", link.host == "pair",
              var components = URLComponents(url: link, resolvingAgainstBaseURL: false)
        else { return nil }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        guard let query = components.queryItems,
              let address = query.first(where: { $0.name == "address" })?.value,
              var computer = Computer(address: address)
        else { return nil }
        if let name = query.first(where: { $0.name == "name" })?.value, !name.isEmpty {
            computer.name = name
        }
        self = computer
    }
}

public struct Pairings: Equatable, Sendable {
    public private(set) var computers: [Computer] = []
    private var selected: Computer.ID?

    public init() {}

    public var current: Computer? {
        computers.first { $0.id == selected } ?? computers.first
    }

    public mutating func follow(_ computer: Computer) -> Computer? {
        guard computers.contains(where: { $0.id == computer.id }) else { return computer }
        pair(computer)
        return nil
    }

    public mutating func pair(_ computer: Computer) {
        if let index = computers.firstIndex(where: { $0.id == computer.id }) {
            computers[index] = computer
        } else {
            computers.append(computer)
        }
        selected = computer.id
    }

    public mutating func select(_ computer: Computer) {
        selected = computer.id
    }

    public mutating func forget(_ computer: Computer) {
        computers.removeAll { $0.id == computer.id }
    }
}

extension Pairings: RawRepresentable {
    private struct Stored: Codable {
        var computers: [Computer]
        var selected: Computer.ID?
    }

    public init?(rawValue: String) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(rawValue.utf8)) else { return nil }
        computers = stored.computers
        selected = stored.selected
    }

    public var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try? encoder.encode(Stored(computers: computers, selected: selected))
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
