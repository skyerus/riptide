import RiptideCore
import SwiftUI

struct AppearanceSettings: View {
    @AppStorage("moonpool.minute") private var minute = MoonpoolClock.automatic
    @AppStorage("moonpool.motion") private var motion = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var followSun: Binding<Bool> {
        Binding(get: { minute == MoonpoolClock.automatic }, set: { follow in
            minute = follow ? MoonpoolClock.automatic : ChatTheme.light.minute
        })
    }

    private var useLocation: Binding<Bool> {
        Binding(
            get: { MoonpoolLocation.shared.isEnabled },
            set: { MoonpoolLocation.shared.setEnabled($0) }
        )
    }

    private var schedule: SolarSchedule {
        MoonpoolClock.shared.schedule
    }

    private func formattedMinute(_ value: Int) -> String {
        // Format civil time on a day without a daylight-saving gap.
        let date = Date(timeIntervalSinceReferenceDate: TimeInterval(value * 60))
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: .gmt))
    }

    private var timeLabel: String {
        formattedMinute(ChatTheme.light.minute)
    }

    private var solarFooter: String {
        let location = MoonpoolLocation.shared
        let sourceLabel: String = if location.usingDeviceLocation {
            "your approximate location"
        } else if let city = SolarCoordinates.displayName(for: .autoupdatingCurrent) {
            "\(city) time zone"
        } else {
            "your time zone"
        }

        let summary: String
        if let rise = schedule.sunriseMinute, let set = schedule.sunsetMinute {
            summary = "Sunrise \(formattedMinute(rise)) · Sunset \(formattedMinute(set)) (\(sourceLabel))."
        } else if schedule.maxElevation < SolarPosition.sunriseElevation {
            summary = "Polar night — the sun stays below the horizon today (\(sourceLabel))."
        } else {
            summary = "Midnight sun — the sun stays above the horizon today (\(sourceLabel))."
        }

        if location.deniedNotice {
            return "\(summary) Allow Location access in iOS Settings to match your exact horizon."
        }
        if !followSun.wrappedValue {
            return "\(summary) Turn Follow the sun back on to match the real sky."
        }
        return "\(summary) Turn off Follow the sun to keep your favourite light all day."
    }

    var body: some View {
        List {
            MoonpoolScene(layout: .preview)
                .frame(height: 224)
                .listRowInsets(EdgeInsets())
                .listRowBackground(ChatTheme.background)
            Section {
                Toggle("Follow the sun", isOn: followSun)
                    .foregroundStyle(ChatTheme.ink)
                    .accessibilityIdentifier("appearance-automatic")
                if followSun.wrappedValue {
                    Toggle("Use current location", isOn: useLocation)
                        .foregroundStyle(ChatTheme.ink)
                        .accessibilityIdentifier("appearance-location")
                } else {
                    VStack(spacing: 13) {
                        Text(timeLabel).font(.title3.monospacedDigit()).foregroundStyle(ChatTheme.ink)
                        Slider(value: Binding(get: { Double(minute) }, set: { minute = Int($0) }),
                               in: 0...1439, step: 1)
                            .accessibilityLabel("Time of day")
                            .accessibilityValue(timeLabel)
                        HStack {
                            preset("Dawn", symbol: "sunrise", value: schedule.dawnMinute)
                            Spacer()
                            preset("Day", symbol: "sun.max", value: schedule.dayMinute)
                            Spacer()
                            preset("Dusk", symbol: "sunset", value: schedule.duskMinute)
                            Spacer()
                            preset("Night", symbol: "moon.stars", value: schedule.nightMinute)
                        }
                    }
                    .padding(.vertical, 6)
                }
            } footer: {
                Text(solarFooter)
                    .foregroundStyle(ChatTheme.muted)
            }
            .listRowBackground(ChatTheme.surface)
            Section {
                Toggle("Animate the scene", isOn: $motion)
                    .foregroundStyle(ChatTheme.ink)
                    .accessibilityIdentifier("appearance-motion")
                    .disabled(reduceMotion)
            } footer: {
                if reduceMotion { Text("Reduce Motion is on in iOS Accessibility settings.") }
            }
            .listRowBackground(ChatTheme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(ChatTheme.light.isLight ? .light : .dark, for: .navigationBar)
    }

    private func preset(_ name: String, symbol: String, value: Int) -> some View {
        Button { minute = value } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                Text(name).font(.caption)
            }
            .foregroundStyle(minute == value ? ChatTheme.accent : ChatTheme.muted)
            .frame(minWidth: 44, minHeight: 48)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(minute == value ? .isSelected : [])
        .accessibilityIdentifier("appearance-\(name.lowercased())")
    }
}
