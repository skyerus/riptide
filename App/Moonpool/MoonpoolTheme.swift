import RiptideCore
import SwiftUI

/// One observable palette for existing SwiftUI views and presented controllers.
/// Only the sky renders at frame rate. The rest of the app updates once a minute.
@MainActor @Observable
final class MoonpoolClock {
    static let shared = MoonpoolClock()
    static let automatic = -1
    private(set) var light: MoonpoolLight
    private(set) var schedule: SolarSchedule
    private(set) var motion = true
    private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservationIgnored private var lastSelected = MoonpoolClock.automatic
    @ObservationIgnored private var lastFixtureOverride = false

    private init() {
        let now = Date.now
        let coordinates = MoonpoolLocation.shared.activeCoordinates
        self.light = MoonpoolLight(at: now, coordinates: coordinates)
        self.schedule = MoonpoolLight.schedule(for: now, coordinates: coordinates)
        MoonpoolLocation.shared.onUpdate = { [weak self] in
            self?.refreshForLocationChange()
        }
    }

    func update(minute: Int, motion: Bool, fixtureOverride: Bool = false) {
        let selected = (0..<1440).contains(minute) ? minute : Self.automatic
        lastSelected = selected
        lastFixtureOverride = fixtureOverride
        let now = Date.now
        let coordinates = MoonpoolLocation.shared.activeCoordinates
        let newValue: MoonpoolLight
        if fixtureOverride && selected != Self.automatic {
            // Deterministic equatorial equinox reference for UI test fixture overrides.
            newValue = MoonpoolLight(minute: selected)
        } else if selected == Self.automatic {
            newValue = MoonpoolLight(at: now, coordinates: coordinates)
        } else {
            newValue = MoonpoolLight(minute: selected, on: now, coordinates: coordinates)
        }
        let newSchedule = MoonpoolLight.schedule(for: now, coordinates: coordinates)
        if newValue != light { light = newValue }
        if newSchedule != schedule { schedule = newSchedule }
        if self.motion != motion { self.motion = motion }
        let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        if lowPower != saving { lowPower = saving }
    }

    private func refreshForLocationChange() {
        update(minute: lastSelected, motion: motion, fixtureOverride: lastFixtureOverride)
    }
}

struct MoonpoolAppearance: ViewModifier {
    @AppStorage("moonpool.minute") private var minute = MoonpoolClock.automatic
    @AppStorage("moonpool.motion") private var motion = true
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .moonpoolColorScheme()
            .tint(ChatTheme.accent)
            .onChange(of: minute, initial: true) { refresh() }
            .onChange(of: motion) { refresh() }
            .onChange(of: reduceMotion) { refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                MoonpoolLocation.shared.refreshIfNeeded()
                refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                refresh()
            }
            .task(id: phase) {
                guard phase == .active else { return }
                MoonpoolLocation.shared.refreshIfNeeded()
                while !Task.isCancelled {
                    refresh()
                    let seconds = Date.now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
                    do { try await Task.sleep(for: .seconds(60.05 - seconds)) } catch { return }
                }
            }
    }

    private func refresh() {
        var selected = minute
        var fixtureOverride = false
        #if DEBUG
        if let fixed = ProcessInfo.processInfo.environment["RIPTIDE_MOONPOOL_MINUTE"],
           let value = Int(fixed), ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_NAMESPACE"] != nil {
            selected = value
            fixtureOverride = true
        }
        #endif
        MoonpoolClock.shared.update(minute: selected, motion: motion && !reduceMotion, fixtureOverride: fixtureOverride)
    }
}

extension Color {
    init(moonpool rgb: SIMD3<Float>) {
        self.init(.sRGB, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}

@MainActor
enum ChatTheme {
    nonisolated static let gutter: CGFloat = 20
    nonisolated static let readingWidth: CGFloat = 680
    static var light: MoonpoolLight { MoonpoolClock.shared.light }
    static var background: Color { Color(moonpool: light.ground) }
    static var ink: Color { foreground([238,247,250], [255,244,240], [13,41,58], [53,33,39]) }
    static var muted: Color { foreground([164,182,196], [217,187,194], [68,94,109], [106,79,70]) }
    static var sidebarAccent: Color { foreground([178,243,237], [255,202,161], [10,93,110], [133,61,36]) }
    static var attention: Color { foreground([255,211,171], [255,211,171], [137,59,25], [137,59,25]) }
    static var warning: Color { foreground([255,171,180], [255,194,202], [153,24,49], [145,27,50]) }
    static var accent: Color { sidebarAccent }
    static var surface: Color { layer(0.068, day: 0.52) }
    static var raised: Color { layer(0.12, day: 0.86) }
    static var selected: Color { raised }
    static var inset: Color { ink.opacity(0.046) }
    static var border: Color { ink.opacity(0.13) }
    static var sidebarDivider: Color { ink.opacity(0.09) }
    static var bubble: Color {
        let cool: SIMD3<Float> = light.isLight ? [213,233,240] : [19,45,55]
        let warm: SIMD3<Float> = light.isLight ? [243,224,208] : [69,44,66]
        return Color(moonpool: (cool + (warm - cool) * warmth) / 255)
    }
    static var veil: Color {
        let cool: SIMD3<Float> = light.isLight ? [246,253,255] : [3,12,22]
        let warm: SIMD3<Float> = light.isLight ? [255,247,234] : [36,25,57]
        return Color(moonpool: (cool + (warm - cool) * warmth) / 255)
    }

    private static var warmth: Float { light.weights.y + light.weights.w }
    private static func layer(_ night: Float, day: Float) -> Color {
        let ground = light.ground
        let toward: SIMD3<Float> = light.isLight ? [1,1,1] : [0.54,0.71,0.83]
        let opacity = light.isLight ? day : night
        let target = ground + (toward - ground) * opacity
        // Keep light text on deep surfaces even during the short twilight crossing.
        return Color(moonpool: !light.isLight && MoonpoolLight.luminance(target) > 0.17 ? ground * 0.82 : target)
    }
    private static func foreground(_ night: SIMD3<Float>, _ sunset: SIMD3<Float>,
                                   _ day: SIMD3<Float>, _ dawn: SIMD3<Float>) -> Color {
        let cool = light.isLight ? day : night
        let warm = light.isLight ? dawn : sunset
        let base = (cool + (warm - cool) * warmth) / 255
        let daylight = light.weights.y + light.weights.z
        let crossing = min(1, max(0, 1 - abs(daylight - 0.51) * 3.5) * 1.4)
        let end = SIMD3<Float>(repeating: light.isLight ? 0 : 1)
        return Color(moonpool: base + (end - base) * crossing)
    }
}

extension View {
    /// Sheets can keep the presenting controller’s old scheme until dismissal.
    /// Apply both the native preference and the SwiftUI environment at the boundary.
    func moonpoolColorScheme() -> some View {
        let scheme: ColorScheme = ChatTheme.light.isLight ? .light : .dark
        return environment(\.colorScheme, scheme).preferredColorScheme(scheme)
    }

    /// Preserve native row layouts, selection, accessibility and dismissal in utility sheets.
    func moonpoolList() -> some View {
        scrollContentBackground(.hidden)
            .background(ChatTheme.background.ignoresSafeArea())
    }
}
