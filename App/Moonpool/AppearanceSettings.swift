import RiptideCore
import SwiftUI

struct AppearanceSettings: View {
    @AppStorage("moonpool.minute") private var minute = MoonpoolClock.automatic
    @AppStorage("moonpool.motion") private var motion = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var useLocalTime: Binding<Bool> {
        Binding(get: { minute == MoonpoolClock.automatic }, set: { follow in
            minute = follow ? MoonpoolClock.automatic : MoonpoolLight(at: .now).minute
        })
    }

    private var timeLabel: String {
        let time = ChatTheme.light.minute
        // Format civil time on a day without a daylight-saving gap.
        let date = Date(timeIntervalSinceReferenceDate: TimeInterval(time * 60))
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: .gmt))
    }

    var body: some View {
        List {
            MoonpoolScene(layout: .preview)
                .frame(height: 224)
                .listRowInsets(EdgeInsets())
                .listRowBackground(ChatTheme.background)
            Section {
                Toggle("Follow local time", isOn: useLocalTime)
                    .foregroundStyle(ChatTheme.ink)
                    .accessibilityIdentifier("appearance-automatic")
                if !useLocalTime.wrappedValue {
                    VStack(spacing: 13) {
                        Text(timeLabel).font(.title3.monospacedDigit()).foregroundStyle(ChatTheme.ink)
                        Slider(value: Binding(get: { Double(minute) }, set: { minute = Int($0) }),
                               in: 0...1439, step: 1)
                            .accessibilityLabel("Time of day")
                            .accessibilityValue(timeLabel)
                        HStack {
                            preset("Dawn", symbol: "sunrise", value: 396)
                            Spacer()
                            preset("Day", symbol: "sun.max", value: 720)
                            Spacer()
                            preset("Dusk", symbol: "sunset", value: 1095)
                            Spacer()
                            preset("Night", symbol: "moon.stars", value: 0)
                        }
                    }
                    .padding(.vertical, 6)
                }
            } footer: {
                Text("Turn off local time to keep your favourite light all day.")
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
