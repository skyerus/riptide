import Foundation

/// Astronomical solar position computed via the NOAA / Jean Meeus low-precision ephemeris
/// (accurate to ~0.01° in elevation and under 1 minute for sunrise/sunset across 1950–2050).
public struct SolarPosition: Equatable, Sendable {
    /// Geometric elevation of the sun's center at official sunrise and sunset
    /// (accounting for 0.566° atmospheric refraction and 0.267° solar semi-diameter).
    public static let sunriseElevation: Double = -0.833

    /// Geometric solar elevation angle above the horizon, in degrees (-90...90).
    public let elevation: Double
    /// Solar azimuth angle clockwise from true North, in degrees (0..<360).
    public let azimuth: Double
    /// True solar hour angle in degrees (-180...180). Negative before solar noon, positive after.
    public let hourAngle: Double
    /// Solar declination in degrees (-23.44...23.44).
    public let declination: Double

    public init(at date: Date, coordinates: SolarCoordinates) {
        let unixSeconds = date.timeIntervalSince1970
        let julianDay = unixSeconds / 86_400.0 + 2_440_587.5
        let centuries = (julianDay - 2_451_545.0) / 36_525.0

        let meanLong = Self.positiveModulo(
            280.46646 + centuries * (36_000.76983 + 0.0003032 * centuries),
            360.0
        )
        let meanAnomaly = 357.52911 + centuries * (35_999.05029 - 0.0001537 * centuries)
        let eccentricity = 0.016708634 - centuries * (0.000042037 + 0.0000001267 * centuries)

        let meanAnomalyRad = meanAnomaly * .pi / 180.0
        let equationOfCenter =
            sin(meanAnomalyRad) * (1.914602 - centuries * (0.004817 + 0.000014 * centuries))
            + sin(2.0 * meanAnomalyRad) * (0.019993 - 0.000101 * centuries)
            + sin(3.0 * meanAnomalyRad) * 0.000289

        let trueLong = meanLong + equationOfCenter
        let omegaRad = (125.04 - 1934.136 * centuries) * .pi / 180.0
        let apparentLong = trueLong - 0.00569 - 0.00478 * sin(omegaRad)

        let meanObliquity =
            23.0 + (26.0 + (21.448 - centuries * (46.8150 + centuries * (0.00059 - centuries * 0.001813))) / 60.0) / 60.0
        let obliquity = meanObliquity + 0.00256 * cos(omegaRad)

        let obliquityRad = obliquity * .pi / 180.0
        let apparentLongRad = apparentLong * .pi / 180.0
        let sinDecl = sin(obliquityRad) * sin(apparentLongRad)
        let declRad = asin(max(-1.0, min(1.0, sinDecl)))

        let tanHalfObliquity = tan(obliquityRad / 2.0)
        let y = tanHalfObliquity * tanHalfObliquity
        let meanLongRad = meanLong * .pi / 180.0
        let equationOfTimeMinutes = 4.0 * (180.0 / .pi) * (
            y * sin(2.0 * meanLongRad)
            - 2.0 * eccentricity * sin(meanAnomalyRad)
            + 4.0 * eccentricity * y * sin(meanAnomalyRad) * cos(2.0 * meanLongRad)
            - 0.5 * y * y * sin(4.0 * meanLongRad)
            - 1.25 * eccentricity * eccentricity * sin(2.0 * meanAnomalyRad)
        )

        let utcMinutes = Self.positiveModulo(unixSeconds, 86_400.0) / 60.0
        let trueSolarTime = Self.positiveModulo(utcMinutes + equationOfTimeMinutes + 4.0 * coordinates.longitude, 1440.0)
        let hourAngleDeg = trueSolarTime / 4.0 - 180.0

        let latRad = coordinates.latitude * .pi / 180.0
        let hourAngleRad = hourAngleDeg * .pi / 180.0
        let sinElev = sin(latRad) * sin(declRad) + cos(latRad) * cos(declRad) * cos(hourAngleRad)
        let clampedSinElev = max(-1.0, min(1.0, sinElev))
        let elevRad = asin(clampedSinElev)

        let denom = cos(latRad) * cos(elevRad)
        let azimuthDeg: Double
        if abs(denom) < 1e-10 {
            azimuthDeg = coordinates.latitude >= 0 ? 180.0 : 0.0
        } else {
            let cosAz = max(-1.0, min(1.0, (sin(declRad) - sin(latRad) * clampedSinElev) / denom))
            let baseAz = acos(cosAz) * 180.0 / .pi
            azimuthDeg = hourAngleDeg > 0 ? Self.positiveModulo(360.0 - baseAz, 360.0) : baseAz
        }

        self.elevation = elevRad * 180.0 / .pi
        self.azimuth = azimuthDeg
        self.hourAngle = hourAngleDeg
        self.declination = declRad * 180.0 / .pi
    }

    private static func positiveModulo(_ value: Double, _ modulus: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: modulus)
        return remainder < 0 ? remainder + modulus : remainder
    }
}

/// Key local solar events and Moonpool presets for a specific calendar day and location.
public struct SolarSchedule: Equatable, Sendable {
    public let sunriseMinute: Int?
    public let sunsetMinute: Int?
    public let solarNoonMinute: Int
    public let solarMidnightMinute: Int
    public let dawnMinute: Int
    public let dayMinute: Int
    public let duskMinute: Int
    public let nightMinute: Int
    public let maxElevation: Double
    public let minElevation: Double

    public init(for date: Date, calendar: Calendar = .autoupdatingCurrent, coordinates: SolarCoordinates? = nil) {
        let resolved = coordinates ?? SolarCoordinates.approximate(for: calendar.timeZone, date: date)
        let step = 15

        func eval(_ minute: Int) -> SolarPosition {
            let sampleDate = MoonpoolLight.localDate(forMinute: minute, on: date, calendar: calendar)
            return SolarPosition(at: sampleDate, coordinates: resolved)
        }

        var coarse: [(minute: Int, pos: SolarPosition)] = []
        coarse.reserveCapacity(1440 / step + 1)
        var minute = 0
        while minute <= 1440 {
            coarse.append((minute, eval(minute)))
            minute += step
        }

        var maxEntry = coarse[0]
        var minEntry = coarse[0]
        for entry in coarse where entry.minute < 1440 {
            if entry.pos.elevation > maxEntry.pos.elevation { maxEntry = entry }
            if entry.pos.elevation < minEntry.pos.elevation { minEntry = entry }
        }

        var bestNoonMinute = maxEntry.minute
        var bestNoonElev = maxEntry.pos.elevation
        for m in max(0, maxEntry.minute - step)...min(1439, maxEntry.minute + step) {
            let elev = eval(m).elevation
            if elev > bestNoonElev {
                bestNoonElev = elev
                bestNoonMinute = m
            }
        }

        var bestMidnightMinute = minEntry.minute
        var bestMidnightElev = minEntry.pos.elevation
        for m in max(0, minEntry.minute - step)...min(1439, minEntry.minute + step) {
            let elev = eval(m).elevation
            if elev < bestMidnightElev {
                bestMidnightElev = elev
                bestMidnightMinute = m
            }
        }

        func findCrossing(target: Double, rising: Bool) -> Int? {
            for index in 0..<(coarse.count - 1) {
                let a = coarse[index]
                let b = coarse[index + 1]
                let crossed = rising
                    ? (a.pos.elevation < target && b.pos.elevation >= target)
                    : (a.pos.elevation >= target && b.pos.elevation < target)
                if crossed {
                    var bestMinute = a.minute
                    var bestDiff = abs(a.pos.elevation - target)
                    for m in a.minute...min(1439, b.minute) {
                        let diff = abs(eval(m).elevation - target)
                        if diff < bestDiff {
                            bestDiff = diff
                            bestMinute = m
                        }
                    }
                    return bestMinute % 1440
                }
            }
            return nil
        }

        let sunrise = findCrossing(target: SolarPosition.sunriseElevation, rising: true)
        let sunset = findCrossing(target: SolarPosition.sunriseElevation, rising: false)
        let dawnCrossing = findCrossing(target: 3.8, rising: true)
        let duskCrossing = findCrossing(target: -5.0, rising: false)

        self.sunriseMinute = sunrise
        self.sunsetMinute = sunset
        self.solarNoonMinute = bestNoonMinute
        self.solarMidnightMinute = bestMidnightMinute
        self.maxElevation = bestNoonElev
        self.minElevation = bestMidnightElev
        self.dayMinute = bestNoonMinute
        self.nightMinute = bestMidnightMinute
        self.dawnMinute = dawnCrossing ?? sunrise ?? ((bestNoonMinute + 1440 - 360) % 1440)
        self.duskMinute = duskCrossing ?? sunset ?? ((bestNoonMinute + 360) % 1440)
    }
}
