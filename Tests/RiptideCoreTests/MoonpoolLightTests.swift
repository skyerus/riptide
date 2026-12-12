import Foundation
import Testing
@testable import RiptideCore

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

@Test func moonpoolPreservesSkyOrderAndContinuityAcrossMidnight() {
    for (index, minute) in [0, 396, 720, 1095].enumerated() {
        let state = MoonpoolLight(minute: minute)
        #expect(state.weights[index] == 1)
        #expect(state.isLight == (index == 1 || index == 2))
    }
    var previous = MoonpoolLight(minute: 1439)
    for m in 0..<1440 {
        let light = MoonpoolLight(minute: m)
        #expect(light.weights.min() >= 0)
        #expect(abs(light.weights.sum() - 1) < 0.00001)
        #expect(light.ground.min() >= 0 && light.ground.max() <= 1)
        let difference = light.ground - previous.ground
        #expect(max(difference.max(), -difference.min()) < 0.05)
        let luminance = MoonpoolLight.luminance(light.ground)
        let contrast = light.isLight ? (luminance + 0.05) / 0.05 : 1.05 / (luminance + 0.05)
        #expect(contrast >= 4.5)
        previous = light
    }
}
