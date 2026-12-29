import Foundation

public struct LaunchAgentGuardConfig: Codable, Sendable, Equatable {
    public var watchNewAgents: Bool
    public var blockedLabels: [String]

    public init(
        watchNewAgents: Bool = true,
        blockedLabels: [String] = []
    ) {
        self.watchNewAgents = watchNewAgents
        self.blockedLabels = Self.normalize(blockedLabels)
    }

    private enum CodingKeys: String, CodingKey {
        case watchNewAgents
        case blockedLabels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.watchNewAgents = try c.decodeIfPresent(Bool.self, forKey: .watchNewAgents) ?? true
        let raw = try c.decodeIfPresent([String].self, forKey: .blockedLabels) ?? []
        self.blockedLabels = Self.normalize(raw)
    }

    public static func normalize(_ labels: [String]) -> [String] {
        Array(
            Set(
                labels
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        ).sorted()
    }

    public func isBlocked(_ label: String) -> Bool {
        blockedLabels.contains(label)
    }

    public mutating func block(_ label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        blockedLabels = Self.normalize(blockedLabels + [trimmed])
    }

    public mutating func unblock(_ label: String) {
        blockedLabels.removeAll { $0 == label }
    }
}

public struct LaunchAgentGuardEvaluation: Sendable, Equatable {
    public var newlyDiscovered: [UserLaunchAgentItem]
    public var resurrectedBlocked: [UserLaunchAgentItem]
    public var initializedBaseline: [String]?

    public init(
        newlyDiscovered: [UserLaunchAgentItem] = [],
        resurrectedBlocked: [UserLaunchAgentItem] = [],
        initializedBaseline: [String]? = nil
    ) {
        self.newlyDiscovered = newlyDiscovered
        self.resurrectedBlocked = resurrectedBlocked
        self.initializedBaseline = initializedBaseline
    }
}

/// Pure policy evaluator for real-time LaunchAgent discovery and permanent blocklist enforcement.
public enum LaunchAgentGuard {
    public static func evaluate(
        userAgents: [UserLaunchAgentItem],
        systemAgents: [UserLaunchAgentItem],
        knownLabels: [String]?,
        blockedLabels: [String]
    ) -> LaunchAgentGuardEvaluation {
        let blockedSet = Set(blockedLabels)
        let resurrectedBlocked = userAgents.filter { $0.scope == .userAgent && blockedSet.contains($0.label) }
        let allItems = userAgents + systemAgents

        guard let knownLabels else {
            let baseline = LaunchAgentGuardConfig.normalize(
                allItems
                    .filter { !blockedSet.contains($0.label) }
                    .map(\.label)
            )
            return LaunchAgentGuardEvaluation(
                newlyDiscovered: [],
                resurrectedBlocked: resurrectedBlocked,
                initializedBaseline: baseline
            )
        }

        let knownSet = Set(knownLabels)
        let newlyDiscovered = allItems.filter { item in
            !blockedSet.contains(item.label) && !knownSet.contains(item.label)
        }
        return LaunchAgentGuardEvaluation(
            newlyDiscovered: newlyDiscovered,
            resurrectedBlocked: resurrectedBlocked,
            initializedBaseline: nil
        )
    }

    public static func acknowledge(labels: [String], into knownLabels: [String]?) -> [String] {
        LaunchAgentGuardConfig.normalize((knownLabels ?? []) + labels)
    }
}
