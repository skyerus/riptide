/// A repeatable appearance for one workspace. Only its stable ID is needed, so
/// renaming an agent, reordering the roster and changing the clock have no effect.
public struct MoonpoolIdentity: Equatable, Sendable {
    /// Raw values are shared with the filament equations in Moonpool.metal.
    public enum Pattern: Int, CaseIterable, Sendable {
        case curtain = 0, spiral, braid, orbit, bloom
    }

    public let tint: SIMD3<Float>
    public let accent: SIMD3<Float>
    public let pattern: Pattern
    public let tilt: Float
    public let variation: Float
    public let phase: Float
    public let speed: Float
    public let breathingRate: Float

    public init(_ agentID: String) {
        var source = Seed("moonpool/" + agentID)
        let hue = source.unit()
        let patterns = Pattern.allCases
        pattern = patterns[Int(source.unit() * Float(patterns.count))]
        let offset = source.unit() < 0.5 ? Float(-1) : 1
        tilt = (source.unit() - 0.5) * 1.72
        variation = source.unit()
        let rate = 0.65 + 0.85 * source.unit()
        speed = source.unit() < 0.5 ? -rate : rate
        phase = 2 * .pi * source.unit()
        tint = Self.pigment(hue)
        accent = Self.pigment(hue + offset * (0.11 + 0.13 * source.unit()))
        breathingRate = 1.1 + 0.95 * source.unit()
    }

    /// Interpolate around a closed wheel, keeping highlights bright and avoiding
    /// the yellow-green band that becomes muddy against the warm daytime sky.
    private static let pigments: [SIMD3<Float>] = [
        [0.22, 0.92, 0.98], [0.28, 0.63, 1], [0.51, 0.43, 1], [0.85, 0.42, 1],
        [1, 0.36, 0.65], [1, 0.52, 0.29], [1, 0.81, 0.30], [0.19, 0.96, 0.70]
    ]

    private static func pigment(_ hue: Float) -> SIMD3<Float> {
        let position = (hue - hue.rounded(.down)) * Float(pigments.count)
        let i = Int(position)
        let a = pigments[i % pigments.count]
        return a + (pigments[(i + 1) % pigments.count] - a) * (position - Float(i))
    }

    /// FNV-1a followed by SplitMix64. Swift's Hasher is randomized at launch.
    private struct Seed {
        var state: UInt64

        init(_ id: String) {
            state = id.utf8.reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        }

        mutating func unit() -> Float {
            state &+= 0x9e3779b97f4a7c15
            var x = state
            x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
            x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
            return Float((x ^ (x >> 31)) >> 40) / 16_777_216
        }
    }
}
