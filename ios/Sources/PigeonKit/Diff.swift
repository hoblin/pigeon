public struct Diff: Equatable, Sendable {
    public enum Change: Sendable {
        case added
        case removed
        case kept
    }

    public struct Line: Equatable, Identifiable, Sendable {
        public let id: Int
        public let change: Change
        public let text: String
    }

    static let shown = 200

    public let lines: [Line]
    public let more: Int

    init(_ diff: String) {
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        self.init(lines.prefix(Self.shown).map(String.init), of: lines.count)
    }

    init(written content: String) {
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        let width = String(lines.count).count
        self.init(lines.prefix(Self.shown).enumerated().map { index, line in
            let number = String(index + 1)
            return "+" + String(repeating: " ", count: width - number.count) + number + " " + line
        }, of: lines.count)
    }

    private init(_ shown: [String], of total: Int) {
        lines = shown.enumerated().map { index, text in
            let change: Change = switch text.first {
            case "+": .added
            case "-": .removed
            default: .kept
            }
            return Line(id: index, change: change, text: text)
        }
        more = total - shown.count
    }
}
