public struct TranscriptFollow: Equatable, Sendable {
    public enum Interaction: Equatable, Sendable { case idle, touching, scrolling }

    public private(set) var following = true
    public private(set) var interaction: Interaction = .idle

    public init(following: Bool = true) {
        self.following = following
    }

    public var canScrollAutomatically: Bool { following && interaction == .idle }

    public mutating func phaseChanged(_ interaction: Interaction, nearBottom: Bool) {
        if self.interaction == .scrolling || interaction == .scrolling { following = nearBottom }
        self.interaction = interaction
    }

    public mutating func geometryChanged(nearBottom: Bool) {
        if interaction == .scrolling { following = nearBottom }
    }

    public mutating func jumpToLatest() {
        following = true
        interaction = .idle
    }
}

public struct TranscriptScrollMetrics: Equatable, Sendable {
    public let latestOffset: Double
    public let atLatest: Bool
    public let overshot: Bool

    public init(contentHeight: Double, containerHeight: Double, contentOffsetY: Double, topInset: Double) {
        let latest = max(0, contentHeight - containerHeight)
        let offset = max(0, contentOffsetY + topInset)
        self.latestOffset = latest
        // Allow rounding at the bottom while preserving even a short scroll into history.
        self.atLatest = offset >= latest - 1
        self.overshot = offset > latest + 1
    }

    public func needsBottomSync(after previous: TranscriptScrollMetrics, bottomSentinelVisible: Bool) -> Bool {
        let shrank = latestOffset < previous.latestOffset - 1
        return !atLatest || overshot || shrank || (latestOffset > 0 && !bottomSentinelVisible)
    }
}
