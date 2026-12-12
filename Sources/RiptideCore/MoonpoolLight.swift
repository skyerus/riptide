import Foundation

/// A local civil-time cycle, independent of location, network and daylight-saving day length.
/// Components are the four sky textures in order: night, dawn, daylight, sunset.
public struct MoonpoolLight: Equatable, Sendable {
    public let minute: Int
    public let weights: SIMD4<Float>
    public let ground: SIMD3<Float>
    public let isLight: Bool

    private static let stops: [(Int, SIMD4<Float>)] = [
        (0, [1, 0, 0, 0]), (240, [1, 0, 0, 0]),
        (303, [0.49, 0, 0, 0.51]), (337, [0.09, 0.22, 0, 0.69]),
        (396, [0, 1, 0, 0]), (438, [0, 0.97, 0.03, 0]),
        (576, [0, 0.16, 0.84, 0]), (720, [0, 0, 1, 0]),
        (876, [0, 0, 1, 0]), (996, [0, 0.59, 0.41, 0]),
        (1026, [0, 0.69, 0.17, 0.14]), (1095, [0, 0, 0, 1]),
        (1140, [0.09, 0, 0, 0.91]), (1224, [0.77, 0, 0, 0.23]),
        (1290, [1, 0, 0, 0]), (1440, [1, 0, 0, 0])
    ]

    public init(at date: Date, calendar: Calendar = .autoupdatingCurrent) {
        self.init(minute: calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date))
    }

    public init(minute: Int) {
        let m = ((minute % 1440) + 1440) % 1440
        self.minute = m
        let index = Self.stops.lastIndex { $0.0 <= m } ?? 0
        let (start, a) = Self.stops[index]
        let (end, b) = Self.stops[index + 1]
        let t = Float(m - start) / Float(end - start)
        let w = a + (b - a) * (t * t * (3 - 2 * t))
        weights = w

        let bright = w.y + w.z
        let cold: SIMD3<Float> = [3, 9, 16]
        let warm: SIMD3<Float> = [255, 246, 236]
        let night = cold + SIMD3<Float>(33, 16, 33) * (w.w / max(0.001, w.x + w.w))
        let day = warm + SIMD3<Float>(-19, 1, 13) * (w.z / max(0.001, bright))
        let ramp: [(Float, SIMD3<Float>)] = [
            (0, night), (0.23, [63, 42, 67]), (0.4, [98, 63, 84]),
            (0.51, [146, 106, 119]), (0.62, [205, 153, 142]), (0.78, [248, 208, 182]), (1, day)
        ]
        let hi = ramp.firstIndex { $0.0 >= bright && $0.0 > 0 } ?? ramp.count - 1
        let (loLevel, loColor) = ramp[hi - 1]
        let (hiLevel, hiColor) = ramp[hi]
        ground = (loColor + (hiColor - loColor) * ((bright - loLevel) / (hiLevel - loLevel))) / 255
        isLight = Self.luminance(ground) > 0.179
    }

    public static func luminance(_ color: SIMD3<Float>) -> Float {
        func linear(_ v: Float) -> Float {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return linear(color.x) * 0.2126 + linear(color.y) * 0.7152 + linear(color.z) * 0.0722
    }
}
