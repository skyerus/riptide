import Foundation

/// A solar-driven day/night cycle computed from astronomical sun elevation and hour angle.
/// Components of `weights` are the four sky textures in order: night, dawn, daylight, sunset.
public struct MoonpoolLight: Equatable, Sendable {
    public let minute: Int
    public let weights: SIMD4<Float>
    public let ground: SIMD3<Float>
    public let isLight: Bool
    /// Geometric solar elevation angle in degrees (-90...90).
    public let solarElevation: Double
    /// Solar azimuth angle in degrees clockwise from true North (0..<360).
    public let solarAzimuth: Double
    /// Normalized vertical component of the sun direction (-1...1), used for orb lighting.
    public let solarHeight: Float

    // Morning (rising) elevation stops in degrees -> [night, dawn, day, sunset].
    // Crosses light/dark right around official sunrise (-0.833°), peaks at warm golden dawn (+3.8°),
    // and reaches full daylight by +13° (so winter midday at high latitudes still reaches clear day).
    private static let morningStops: [(Double, SIMD4<Float>)] = [
        (-15.0, [1.00, 0.00, 0.00, 0.00]),
        (-10.0, [0.50, 0.00, 0.00, 0.50]),
        ( -5.5, [0.10, 0.08, 0.00, 0.82]),
        (  3.8, [0.00, 1.00, 0.00, 0.00]),
        (  5.2, [0.00, 0.94, 0.06, 0.00]),
        (  8.8, [0.00, 0.34, 0.66, 0.00]),
        ( 13.0, [0.00, 0.00, 1.00, 0.00]),
    ]

    // Evening (setting) elevation stops in degrees -> [night, dawn, day, sunset].
    // Crosses light/dark right at official sunset (-0.833°), peaks at deep violet-amber twilight (-5.0°),
    // and settles into starry night by -15°.
    private static let eveningStops: [(Double, SIMD4<Float>)] = [
        (-15.0, [1.00, 0.00, 0.00, 0.00]),
        (-11.0, [0.62, 0.00, 0.00, 0.38]),
        ( -7.0, [0.14, 0.00, 0.00, 0.86]),
        ( -5.0, [0.00, 0.00, 0.00, 1.00]),
        (  3.2, [0.00, 0.82, 0.18, 0.00]),
        (  7.5, [0.00, 0.44, 0.56, 0.00]),
        ( 13.0, [0.00, 0.00, 1.00, 0.00]),
    ]

    // Canonical equatorial equinox day where solar noon is 12:00 UTC (compensating -7.5m EoT).
    private static let equinoxCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    private static let equinoxDate = Date(timeIntervalSince1970: 1_773_964_800) // 2026-03-20T00:00:00Z
    private static let equinoxCoordinates = SolarCoordinates(latitude: 0, longitude: 1.875)

    public init(at date: Date, calendar: Calendar = .autoupdatingCurrent, coordinates: SolarCoordinates? = nil) {
        let m = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let resolved = coordinates ?? SolarCoordinates.approximate(for: calendar.timeZone, date: date)
        self.init(minute: m, solarPosition: SolarPosition(at: date, coordinates: resolved))
    }

    public init(minute: Int, on date: Date, calendar: Calendar = .autoupdatingCurrent, coordinates: SolarCoordinates? = nil) {
        let m = ((minute % 1440) + 1440) % 1440
        let sampleDate = Self.localDate(forMinute: m, on: date, calendar: calendar)
        let resolved = coordinates ?? SolarCoordinates.approximate(for: calendar.timeZone, date: sampleDate)
        self.init(minute: m, solarPosition: SolarPosition(at: sampleDate, coordinates: resolved))
    }

    public init(minute: Int) {
        self.init(
            minute: minute,
            on: Self.equinoxDate,
            calendar: Self.equinoxCalendar,
            coordinates: Self.equinoxCoordinates
        )
    }

    public init(minute: Int, solarPosition: SolarPosition) {
        let m = ((minute % 1440) + 1440) % 1440
        self.minute = m
        self.solarElevation = solarPosition.elevation
        self.solarAzimuth = solarPosition.azimuth
        self.solarHeight = Float(sin(solarPosition.elevation * .pi / 180.0))

        let morning = Self.interpolate(Self.morningStops, at: solarPosition.elevation)
        let evening = Self.interpolate(Self.eveningStops, at: solarPosition.elevation)
        // Smoothly transition between rising and setting curves across solar noon (H = 0)
        // and solar midnight (H = ±180°) so high-latitude & polar days never jump discontinuously.
        let eveningBlend = Self.smoothstep(-0.35, 0.35, sin(solarPosition.hourAngle * .pi / 180.0))
        let w = morning + (evening - morning) * Float(eveningBlend)
        self.weights = w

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

    public static func schedule(
        for date: Date,
        calendar: Calendar = .autoupdatingCurrent,
        coordinates: SolarCoordinates? = nil
    ) -> SolarSchedule {
        SolarSchedule(for: date, calendar: calendar, coordinates: coordinates)
    }

    /// Maps a local minute-of-day (0...1440) onto the given calendar day, handling DST gaps safely.
    public static func localDate(forMinute minute: Int, on date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        if minute == 1440 {
            let start = calendar.startOfDay(for: date)
            if let nextDay = calendar.date(byAdding: .day, value: 1, to: start) {
                return nextDay
            }
            return start.addingTimeInterval(86_400)
        }
        let m = ((minute % 1440) + 1440) % 1440
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        components.hour = m / 60
        components.minute = m % 60
        components.second = 0
        if let exact = calendar.date(from: components) {
            return exact
        }
        return calendar.startOfDay(for: date).addingTimeInterval(TimeInterval(m * 60))
    }

    public static func luminance(_ color: SIMD3<Float>) -> Float {
        func linear(_ v: Float) -> Float {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return linear(color.x) * 0.2126 + linear(color.y) * 0.7152 + linear(color.z) * 0.0722
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    private static func interpolate(_ stops: [(Double, SIMD4<Float>)], at elevation: Double) -> SIMD4<Float> {
        guard let first = stops.first, let last = stops.last else { return [1, 0, 0, 0] }
        if elevation <= first.0 { return first.1 }
        if elevation >= last.0 { return last.1 }
        for index in 0..<(stops.count - 1) {
            let (start, a) = stops[index]
            let (end, b) = stops[index + 1]
            if elevation >= start && elevation <= end {
                let t = Float(smoothstep(start, end, elevation))
                return a + (b - a) * t
            }
        }
        return last.1
    }
}
