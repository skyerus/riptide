import Foundation
import Testing
@testable import RiptideCore

private func makeCalendar(identifier: String) throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: identifier))
    return calendar
}

private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 0, calendar: Calendar) throws -> Date {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    components.second = 0
    return try #require(calendar.date(from: components))
}

@Test func moonpoolRefreshesUsingLocalWallTime() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: -8 * 3600))
    let instant = Date(timeIntervalSince1970: 0)
    #expect(MoonpoolLight(at: instant, calendar: calendar).minute == 960)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 19800))
    #expect(MoonpoolLight(at: instant, calendar: calendar).minute == 330)
    #expect(MoonpoolLight(minute: -1) == MoonpoolLight(minute: 1439))
    #expect(MoonpoolLight(minute: 1440) == MoonpoolLight(minute: 0))
}

@Test func solarPositionTracksLondonWinterAndSummerSolstices() throws {
    let london = try makeCalendar(identifier: "Europe/London")

    // Winter solstice (Dec 21, 2026 GMT): sunrise ~08:04, noon ~11:59 (+15.1°), sunset ~15:54.
    let winterNoon = try makeDate(year: 2026, month: 12, day: 21, hour: 12, minute: 0, calendar: london)
    let winterSchedule = MoonpoolLight.schedule(for: winterNoon, calendar: london)
    let winterRise = try #require(winterSchedule.sunriseMinute)
    let winterSet = try #require(winterSchedule.sunsetMinute)
    #expect(abs(winterRise - (8 * 60 + 4)) <= 3)
    #expect(abs(winterSet - (15 * 60 + 54)) <= 3)
    #expect(abs(winterSchedule.maxElevation - 15.1) < 0.6)

    // 06:30 in London winter is still dark night/twilight; 16:30 is already dark dusk.
    let winterEarlyMorning = MoonpoolLight(minute: 6 * 60 + 30, on: winterNoon, calendar: london)
    let winterMidday = MoonpoolLight(minute: 12 * 60, on: winterNoon, calendar: london)
    let winterLateAfternoon = MoonpoolLight(minute: 16 * 60 + 30, on: winterNoon, calendar: london)
    #expect(!winterEarlyMorning.isLight)
    #expect(winterMidday.isLight)
    #expect(winterMidday.weights.z > 0.95)
    #expect(!winterLateAfternoon.isLight)

    // Summer solstice (Jun 21, 2026 BST): sunrise ~04:44, noon ~13:02 (+61.9°), sunset ~21:22.
    let summerNoon = try makeDate(year: 2026, month: 6, day: 21, hour: 13, minute: 0, calendar: london)
    let summerSchedule = MoonpoolLight.schedule(for: summerNoon, calendar: london)
    let summerRise = try #require(summerSchedule.sunriseMinute)
    let summerSet = try #require(summerSchedule.sunsetMinute)
    #expect(abs(summerRise - (4 * 60 + 44)) <= 3)
    #expect(abs(summerSet - (21 * 60 + 22)) <= 3)
    #expect(abs(summerSchedule.maxElevation - 61.9) < 0.6)

    // 20:30 BST in June is still bright daylight, and summer solar height exceeds winter.
    let summerEvening = MoonpoolLight(minute: 20 * 60 + 30, on: summerNoon, calendar: london)
    let summerMidday = MoonpoolLight(minute: 13 * 60, on: summerNoon, calendar: london)
    #expect(summerEvening.isLight)
    #expect(summerMidday.solarHeight > winterMidday.solarHeight + 0.5)
}

@Test func solarPositionTracksSouthernHemisphereAndNorthAmerica() throws {
    let sydney = try makeCalendar(identifier: "Australia/Sydney")
    let sydneyDec = try makeDate(year: 2026, month: 12, day: 13, hour: 12, minute: 0, calendar: sydney)
    let sydneySchedule = MoonpoolLight.schedule(for: sydneyDec, calendar: sydney)
    let sydneyRise = try #require(sydneySchedule.sunriseMinute)
    let sydneySet = try #require(sydneySchedule.sunsetMinute)
    #expect(abs(sydneyRise - (5 * 60 + 38)) <= 3)
    #expect(abs(sydneySet - (20 * 60 + 1)) <= 3)
    #expect(MoonpoolLight(minute: 19 * 60, on: sydneyDec, calendar: sydney).isLight)

    let newYork = try makeCalendar(identifier: "America/New_York")
    let nyDec = try makeDate(year: 2026, month: 12, day: 13, hour: 12, minute: 0, calendar: newYork)
    let nySchedule = MoonpoolLight.schedule(for: nyDec, calendar: newYork)
    let nyRise = try #require(nySchedule.sunriseMinute)
    let nySet = try #require(nySchedule.sunsetMinute)
    #expect(abs(nyRise - (7 * 60 + 12)) <= 3)
    #expect(abs(nySet - (16 * 60 + 29)) <= 3)
    #expect(!MoonpoolLight(minute: 17 * 60, on: nyDec, calendar: newYork).isLight)
}

@Test func solarPositionHandlesPolarNightAndMidnightSunContinuously() throws {
    let oslo = try makeCalendar(identifier: "Europe/Oslo")
    let tromso = SolarCoordinates(latitude: 69.65, longitude: 18.96)

    // Polar night: sun stays below horizon all day, remains dark, no discontinuities across noon or midnight.
    let polarNightDate = try makeDate(year: 2026, month: 12, day: 21, calendar: oslo)
    let polarNightSchedule = MoonpoolLight.schedule(for: polarNightDate, calendar: oslo, coordinates: tromso)
    #expect(polarNightSchedule.sunriseMinute == nil)
    #expect(polarNightSchedule.sunsetMinute == nil)
    #expect(polarNightSchedule.maxElevation < SolarPosition.sunriseElevation)

    var prevNight = MoonpoolLight(minute: 1439, on: polarNightDate, calendar: oslo, coordinates: tromso)
    for m in 0..<1440 {
        let state = MoonpoolLight(minute: m, on: polarNightDate, calendar: oslo, coordinates: tromso)
        #expect(!state.isLight)
        let diff = state.ground - prevNight.ground
        #expect(max(diff.max(), -diff.min()) < 0.02)
        prevNight = state
    }

    // Midnight sun: sun stays above horizon all day, remains light, no discontinuities across midnight.
    let midnightSunDate = try makeDate(year: 2026, month: 6, day: 21, calendar: oslo)
    let midnightSunSchedule = MoonpoolLight.schedule(for: midnightSunDate, calendar: oslo, coordinates: tromso)
    #expect(midnightSunSchedule.sunriseMinute == nil)
    #expect(midnightSunSchedule.sunsetMinute == nil)
    #expect(midnightSunSchedule.minElevation > 0)

    var prevDay = MoonpoolLight(minute: 1439, on: midnightSunDate, calendar: oslo, coordinates: tromso)
    for m in 0..<1440 {
        let state = MoonpoolLight(minute: m, on: midnightSunDate, calendar: oslo, coordinates: tromso)
        #expect(state.isLight)
        let diff = state.ground - prevDay.ground
        #expect(max(diff.max(), -diff.min()) < 0.02)
        prevDay = state
    }
}

@Test func solarCoordinatesCoverAllKnownTimeZonesAndFixedOffsets() throws {
    for identifier in TimeZone.knownTimeZoneIdentifiers {
        guard let tz = TimeZone(identifier: identifier) else { continue }
        let coords = SolarCoordinates.approximate(for: tz)
        #expect(coords.latitude >= -90 && coords.latitude <= 90)
        #expect(coords.longitude >= -180 && coords.longitude <= 180)
        if identifier != "GMT" {
            #expect(SolarCoordinates.displayName(for: tz) != nil, "Missing coordinate mapping for \(identifier)")
        }
    }

    let utcMinus8 = try #require(TimeZone(secondsFromGMT: -8 * 3600))
    #expect(SolarCoordinates.approximate(for: utcMinus8) == SolarCoordinates(latitude: 0, longitude: -120))
    let ist = try #require(TimeZone(secondsFromGMT: 19800))
    #expect(SolarCoordinates.approximate(for: ist) == SolarCoordinates(latitude: 0, longitude: 82.5))
}

@Test func moonpoolPreservesSkyOrderContinuityAndContrastAcrossSeasons() throws {
    let london = try makeCalendar(identifier: "Europe/London")
    let decDate = try makeDate(year: 2026, month: 12, day: 13, calendar: london)
    let junDate = try makeDate(year: 2026, month: 6, day: 21, calendar: london)
    let marDate = try makeDate(year: 2026, month: 3, day: 20, calendar: london)

    for sampleDate in [decDate, junDate, marDate] {
        let schedule = MoonpoolLight.schedule(for: sampleDate, calendar: london)
        let presetMinutes = [schedule.nightMinute, schedule.dawnMinute, schedule.dayMinute, schedule.duskMinute]
        for (index, minute) in presetMinutes.enumerated() {
            let state = MoonpoolLight(minute: minute, on: sampleDate, calendar: london)
            #expect(state.weights[index] > 0.98)
            #expect(state.isLight == (index == 1 || index == 2))
        }

        var previous = MoonpoolLight(minute: 1439, on: sampleDate, calendar: london)
        for m in 0..<1440 {
            let light = MoonpoolLight(minute: m, on: sampleDate, calendar: london)
            #expect(light.weights.min() >= 0)
            #expect(abs(light.weights.sum() - 1) < 0.00001)
            #expect(light.ground.min() >= 0 && light.ground.max() <= 1)
            let difference = light.ground - previous.ground
            #expect(max(difference.max(), -difference.min()) < 0.06)
            let luminance = MoonpoolLight.luminance(light.ground)
            let contrast = light.isLight ? (luminance + 0.05) / 0.05 : 1.05 / (luminance + 0.05)
            #expect(contrast >= 4.5)
            previous = light
        }
    }

    // Also verify stateless equinox fallback preserves all invariants.
    #expect(!MoonpoolLight(minute: 0).isLight)
    #expect(MoonpoolLight(minute: 0).weights.x == 1)
    #expect(MoonpoolLight(minute: 720).isLight)
    #expect(MoonpoolLight(minute: 720).weights.z == 1)
    for m in 0..<1440 {
        let light = MoonpoolLight(minute: m)
        #expect(light.weights.min() >= 0)
        #expect(abs(light.weights.sum() - 1) < 0.00001)
        let luminance = MoonpoolLight.luminance(light.ground)
        let contrast = light.isLight ? (luminance + 0.05) / 0.05 : 1.05 / (luminance + 0.05)
        #expect(contrast >= 4.5)
    }
}
