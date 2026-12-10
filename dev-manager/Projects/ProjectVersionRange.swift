import Foundation

/// Deliberately stable versions only. Each arm is a closed interval over numeric triples;
/// intersections can distinguish contradictory constraints from an empty local cache.
nonisolated struct ProjectVersionRange: Equatable {
    private struct Version: Comparable {
        let major: UInt64
        let minor: UInt64
        let patch: UInt64

        static let first = Self(major: 0, minor: 0, patch: 0)
        static let last = Self(major: .max, minor: .max, patch: .max)

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }

        var previous: Self? {
            if patch > 0 { return .init(major: major, minor: minor, patch: patch - 1) }
            if minor > 0 { return .init(major: major, minor: minor - 1, patch: .max) }
            if major > 0 { return .init(major: major - 1, minor: .max, patch: .max) }
            return nil
        }

        func end(ofPrefix length: Int) -> Self {
            .init(major: length >= 1 ? major : .max, minor: length >= 2 ? minor : .max,
                  patch: length >= 3 ? patch : .max)
        }

        func next(afterPrefix length: Int) -> Self? {
            let end = end(ofPrefix: length)
            if end.patch < .max { return .init(major: end.major, minor: end.minor, patch: end.patch + 1) }
            if end.minor < .max { return .init(major: end.major, minor: end.minor + 1, patch: 0) }
            if end.major < .max { return .init(major: end.major + 1, minor: 0, patch: 0) }
            return nil
        }
    }

    private let arms: [ClosedRange<Version>]
    static let any = Self(arms: [Version.first...Version.last])
    var isEmpty: Bool { arms.isEmpty }

    private init(arms: [ClosedRange<Version>]) {
        // Normalize alternatives so equivalent selectors agree, and chained intersections stay small.
        var merged: [ClosedRange<Version>] = []
        for arm in arms.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, arm.lowerBound <= (last.upperBound.next(afterPrefix: 3) ?? .last) {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, arm.upperBound)
            } else {
                merged.append(arm)
            }
        }
        self.arms = merged
    }

    func intersection(_ other: Self) -> Self {
        Self(arms: arms.flatMap { left in
            other.arms.compactMap { right in
                let lower = max(left.lowerBound, right.lowerBound)
                let upper = min(left.upperBound, right.upperBound)
                return lower <= upper ? lower...upper : nil
            }
        })
    }

    private static func version(of pin: ManagedToolchain.Pin) -> Version {
        let parts = pin.version.split(separator: ".").compactMap { UInt64($0) }
        return Version(major: parts[0], minor: parts[1], patch: parts[2])
    }

    init(exact pin: ManagedToolchain.Pin) {
        let version = Self.version(of: pin)
        self.init(arms: [version...version])
    }

    init(majorVersions: Set<UInt64>) {
        self.init(arms: majorVersions.map { major in
            let start = Version(major: major, minor: 0, patch: 0)
            return start...start.end(ofPrefix: 1)
        })
    }

    func singleton(for tool: ManagedToolchain.Tool) -> ManagedToolchain.Pin? {
        guard arms.count == 1, let arm = arms.first, arm.lowerBound == arm.upperBound else { return nil }
        let v = arm.lowerBound
        return .init(tool: tool, version: "\(v.major).\(v.minor).\(v.patch)")
    }

    func matches(_ pin: ManagedToolchain.Pin) -> Bool {
        let version = Self.version(of: pin)
        return arms.contains { $0.contains(version) }
    }

    /// Plain triples, partials, trailing x/*, caret, tilde, and whitespace-separated
    /// comparisons; up to 4 OR arms of 8 terms. No tags, prereleases, URLs or hyphen ranges.
    init?(_ text: String) {
        guard text.utf8.count <= 256, text.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
        let alternatives = text.components(separatedBy: "||")
        guard alternatives.count <= 4 else { return nil }
        var result: [ClosedRange<Version>] = []
        for alternative in alternatives {
            let terms = alternative.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard !terms.isEmpty, terms.count <= 8 else { return nil }
            var arm = Self.any
            for term in terms {
                guard let range = Self.term(term) else { return nil }
                arm = arm.intersection(range)
            }
            result.append(contentsOf: arm.arms)
        }
        self.init(arms: result)
    }

    private static func term(_ token: Substring) -> Self? {
        let op = [">=", "<=", ">", "<", "=", "^", "~"].first { token.hasPrefix($0) } ?? ""
        let fields = token.dropFirst(op.count).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count) else { return nil }
        var numbers: [UInt64] = []
        var wildcard = false
        for field in fields {
            if ["*", "x", "X"].contains(field) {
                wildcard = true
            } else {
                guard !wildcard, !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) }),
                      field.count == 1 || field.first != "0", let number = UInt64(field) else { return nil }
                numbers.append(number)
            }
        }
        let length = numbers.count
        if wildcard, op != "", op != "=" { return nil }
        let v = Version(major: numbers.first ?? 0, minor: length >= 2 ? numbers[1] : 0, patch: length == 3 ? numbers[2] : 0)
        func interval(_ lower: Version?, _ upper: Version?) -> Self {
            guard let lower, let upper, lower <= upper else { return Self(arms: []) }
            return Self(arms: [lower...upper])
        }
        switch op {
        case ">=": return interval(v, .last)
        case ">": return interval(v.next(afterPrefix: length), .last)
        case "<=": return interval(.first, v.end(ofPrefix: length))
        case "<": return interval(.first, v.previous)
        case "~": return interval(v, v.end(ofPrefix: min(length, 2)))
        case "^":
            let prefix = v.major != 0 || length == 1 ? 1 : (v.minor != 0 || length == 2 ? 2 : 3)
            return interval(v, v.end(ofPrefix: prefix))
        default: return interval(v, v.end(ofPrefix: length))
        }
    }
}
