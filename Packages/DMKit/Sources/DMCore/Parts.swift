/// What of a file is here, by bytes or by seconds. An engine that can fetch any part goes by it (user decision 2026-12-24):
/// what somebody plays only says which missing part comes next, and it is not done before none is missing.
public struct Parts<Place: Comparable & Hashable & Sendable>: Hashable, Sendable {
    /// In order, none touching another.
    public private(set) var here: [Range<Place>] = []

    public init(_ parts: [Range<Place>] = []) { parts.forEach { add($0) } }

    public mutating func add(_ part: Range<Place>) {
        guard !part.isEmpty else { return }
        // Usually it goes on where the last one ended.
        let from = here.firstIndex { $0.upperBound >= part.lowerBound } ?? here.count
        var to = from, new = part
        while to < here.count, here[to].lowerBound <= part.upperBound {
            new = min(new.lowerBound, here[to].lowerBound)..<max(new.upperBound, here[to].upperBound)
            to += 1
        }
        here.replaceSubrange(from..<to, with: [new])
    }

    public func missing(in whole: Range<Place>) -> [Range<Place>] {
        var out: [Range<Place>] = [], at = whole.lowerBound
        for part in here where part.upperBound > at {
            if part.lowerBound >= whole.upperBound { break }
            if part.lowerBound > at { out.append(at..<part.lowerBound) }
            at = part.upperBound
        }
        if at < whole.upperBound { out.append(at..<whole.upperBound) }
        return out
    }

    /// What comes next: the first that is wanted, else what follows, else what was left out before; nil: nothing is missing.
    /// It goes to the end of the hole it lies in.
    public func next(in whole: Range<Place>, wanted: [Range<Place>], at place: Place) -> Range<Place>? {
        let missing = missing(in: whole)
        for want in wanted {
            if let hole = missing.first(where: { $0.overlaps(want) }) { return max(hole.lowerBound, want.lowerBound)..<hole.upperBound }
        }
        if let hole = missing.first(where: { $0.upperBound > place }) { return max(hole.lowerBound, place)..<hole.upperBound }
        return missing.first
    }
}
