import Foundation

public struct Provision: Equatable, Sendable {
    public var expires: Date

    public init(expires: Date) {
        self.expires = expires
    }

    public init?(profile: Data) {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListDecoder().decode(Plist.self, from: profile[start.lowerBound..<end.upperBound])
        else { return nil }
        expires = plist.ExpirationDate
    }

    public static let installed = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap(Provision.init(profile:))

    public func warning(at now: Date = .now) -> String? {
        let days = Int((expires.timeIntervalSince(now) / 86400).rounded(.up))
        guard days <= 3 else { return nil }
        return "Expires in \(days) \(days == 1 ? "day" : "days")"
    }

    private struct Plist: Decodable {
        var ExpirationDate: Date
    }
}
