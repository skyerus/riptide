import ActivityKit
import RiptideCore
import SwiftUI
import WidgetKit

struct AgentActivityLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiveActivityAttributes.self) { context in
            AgentActivityBannerContainer(context: context)
        } dynamicIsland: { context in
            let model = AgentActivityLiveModel(context: context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        RiptideMarkLogo(height: 15, color: model.tint(for: .dark, monochrome: false))
                        Text(model.allDone || context.isStale ? model.activeLabel : "\(model.activeCount)")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(model.tint(for: .dark, monochrome: false))
                    }
                    .padding(.leading, 4)
                    .padding(.vertical, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(model.ordered.prefix(3).enumerated()), id: \.offset) { _, row in
                            AgentActivityCompactRow(
                                row: row,
                                colorScheme: .dark,
                                monochrome: false,
                                isLuminanceReduced: false
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 8)
                    .widgetURL(model.deepLinkURL)
                }
            } compactLeading: {
                RiptideMarkLogo(height: 14, color: model.tint(for: .dark, monochrome: false))
                    .widgetURL(model.deepLinkURL)
            } compactTrailing: {
                if model.showCompactGlyph {
                    Image(systemName: AgentPhaseStyle.symbol(model.heroRow?.phase ?? "running"))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 14, height: 14)
                        .foregroundStyle(model.tint(for: .dark, monochrome: false))
                        .accessibilityLabel(model.agentsLabel)
                        .widgetURL(model.deepLinkURL)
                } else {
                    Text(model.compactTrailingLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.tint(for: .dark, monochrome: false))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .widgetURL(model.deepLinkURL)
                }
            } minimal: {
                if let hero = model.heroRow {
                    Image(systemName: AgentPhaseStyle.symbol(hero.phase))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 13, height: 13)
                        .foregroundStyle(
                            AgentPhaseStyle.color(hero.phase, colorScheme: .dark, monochrome: false)
                        )
                        .widgetURL(model.deepLinkURL)
                } else {
                    RiptideMarkLogo(height: 11, color: model.tint(for: .dark, monochrome: false))
                        .widgetURL(model.deepLinkURL)
                }
            }
            .widgetURL(model.deepLinkURL)
        }
        .supplementalActivityFamilies([.small, .medium])
    }
}

private struct AgentActivityLiveModel {
    let payload: AgentActivityPayload
    let ordered: [AgentActivityRow]
    let attentionRows: [AgentActivityRow]
    let attentionRow: AgentActivityRow?
    let failedRow: AgentActivityRow?
    let heroRow: AgentActivityRow?
    let activeCount: Int
    let allDone: Bool
    let isStale: Bool
    let deepLinkURL: URL?

    init(context: ActivityViewContext<LiveActivityAttributes>) {
        let decoded = AgentActivityPayload.decode(from: context.state.props) ?? AgentActivityPayload()
        self.payload = decoded
        self.isStale = context.isStale

        let rawActivities = decoded.activities ?? []
        let activities = context.isStale
            ? AgentPhaseStyle.staleRows(rawActivities, outOfDateLabel: decoded.text?.outOfDate ?? "Out of date")
            : rawActivities
        self.ordered = activities.sorted {
            AgentActivityPhase.priority(for: $0.phase) < AgentActivityPhase.priority(for: $1.phase)
        }
        self.attentionRows = activities.filter {
            $0.phase == AgentActivityPhase.waitingForApproval.rawValue
                || $0.phase == AgentActivityPhase.waitingForInput.rawValue
        }
        self.attentionRow = attentionRows.first
        self.failedRow = activities.first { $0.phase == AgentActivityPhase.failed.rawValue }
        self.heroRow = attentionRow ?? failedRow ?? ordered.first
        self.activeCount = decoded.activeCount ?? 0
        self.allDone = activeCount == 0

        let scheme = (Bundle.main.object(forInfoDictionaryKey: "APP_URL_SCHEME") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedScheme = (scheme?.isEmpty == false ? scheme! : AgentActivityConstants.urlScheme)
        let linkRow = attentionRow ?? ordered.first
        self.deepLinkURL = AgentActivityDeepLink.url(from: linkRow?.deepLink, scheme: resolvedScheme)
            ?? context.attributes.url.flatMap(URL.init(string:))
    }

    var text: AgentActivityText? { payload.text }

    var doneLabel: String {
        failedRow != nil ? (text?.failed ?? "Failed") : (text?.done ?? "Done")
    }

    var outcomeLabel: String {
        failedRow != nil
            ? (text?.workFailed ?? "Agent work failed")
            : (text?.workCompleted ?? "Agent work completed")
    }

    var agentsLabel: String {
        if allDone { return outcomeLabel }
        if isStale { return text?.statusOutOfDate ?? "Agent status out of date" }
        return text?.activeAgents?[String(activeCount)]
            ?? "\(activeCount) active \(activeCount == 1 ? "agent" : "agents")"
    }

    var attentionSuffix: String {
        guard !attentionRows.isEmpty else { return "" }
        return text?.needAttention?[String(attentionRows.count)]
            ?? "\(attentionRows.count) need\(attentionRows.count == 1 ? "s" : "") attention"
    }

    var activeLabel: String {
        if allDone { return doneLabel }
        if isStale { return text?.outOfDate ?? "Out of date" }
        return text?.active?[String(activeCount)] ?? "\(activeCount) active"
    }

    var showCompactGlyph: Bool {
        attentionRow == nil && failedRow == nil && !allDone && !isStale
    }

    var summary: String {
        attentionSuffix.isEmpty ? activeLabel : attentionSuffix
    }

    var compactTrailingLabel: String {
        if let attentionRow {
            return attentionRow.phase == AgentActivityPhase.waitingForApproval.rawValue
                ? (text?.approval ?? "Approval")
                : (text?.input ?? "Input")
        }
        if failedRow != nil {
            return text?.failed ?? "Failed"
        }
        return activeLabel
    }

    func tint(for colorScheme: ColorScheme, monochrome: Bool, isLuminanceReduced: Bool = false) -> Color {
        AgentPhaseStyle.color(
            heroRow?.phase,
            colorScheme: colorScheme,
            monochrome: monochrome,
            isLuminanceReduced: isLuminanceReduced
        )
    }

    func headerTint(for colorScheme: ColorScheme, monochrome: Bool, isLuminanceReduced: Bool = false) -> Color {
        let phase = attentionRow?.phase ?? failedRow?.phase ?? heroRow?.phase
        return AgentPhaseStyle.color(
            phase,
            colorScheme: colorScheme,
            monochrome: monochrome,
            isLuminanceReduced: isLuminanceReduced
        )
    }
}

private struct AgentActivityBannerContainer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.activityFamily) private var activityFamily
    let context: ActivityViewContext<LiveActivityAttributes>

    var body: some View {
        let model = AgentActivityLiveModel(context: context)
        let monochrome = renderingMode == .accented || renderingMode == .vibrant
        if activityFamily == .small {
            AgentActivitySmallBanner(
                model: model,
                colorScheme: colorScheme,
                monochrome: monochrome,
                isLuminanceReduced: isLuminanceReduced
            )
        } else {
            AgentActivityMediumBanner(
                model: model,
                colorScheme: colorScheme,
                monochrome: monochrome,
                isLuminanceReduced: isLuminanceReduced
            )
        }
    }
}

private struct AgentActivityMediumBanner: View {
    let model: AgentActivityLiveModel
    let colorScheme: ColorScheme
    let monochrome: Bool
    let isLuminanceReduced: Bool

    var body: some View {
        let headerColor = model.headerTint(
            for: colorScheme,
            monochrome: monochrome,
            isLuminanceReduced: isLuminanceReduced
        )
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                HStack(spacing: 0) {
                    RiptideMarkLogo(height: 13, color: .primary)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Text(model.agentsLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.allDone ? headerColor : .primary)
                        .lineLimit(1)
                    if !model.attentionSuffix.isEmpty {
                        Text("·")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text(model.attentionSuffix)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(headerColor)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            ForEach(Array(model.ordered.prefix(5).enumerated()), id: \.offset) { _, row in
                AgentActivityCompactRow(
                    row: row,
                    colorScheme: colorScheme,
                    monochrome: monochrome,
                    isLuminanceReduced: isLuminanceReduced
                )
            }
        }
        .padding(14)
        .widgetURL(model.deepLinkURL)
    }
}

private struct AgentActivitySmallBanner: View {
    let model: AgentActivityLiveModel
    let colorScheme: ColorScheme
    let monochrome: Bool
    let isLuminanceReduced: Bool

    var body: some View {
        let headerColor = model.headerTint(
            for: colorScheme,
            monochrome: monochrome,
            isLuminanceReduced: isLuminanceReduced
        )
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                RiptideMarkLogo(height: 14, color: .primary)
                Text(model.attentionRows.isEmpty ? model.activeLabel : model.summary)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(headerColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
            }
            if let row = model.ordered.first {
                HStack(spacing: 7) {
                    Text(row.threadTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(row.status)
                        .font(.system(size: 11))
                        .foregroundStyle(
                            AgentPhaseStyle.color(
                                row.phase,
                                colorScheme: colorScheme,
                                monochrome: monochrome,
                                isLuminanceReduced: isLuminanceReduced
                            )
                        )
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .widgetURL(model.deepLinkURL)
    }
}

private struct AgentActivityCompactRow: View {
    let row: AgentActivityRow
    let colorScheme: ColorScheme
    let monochrome: Bool
    let isLuminanceReduced: Bool

    var body: some View {
        HStack(spacing: 7) {
            Text(row.threadTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(row.projectTitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(row.status)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(
                    AgentPhaseStyle.color(
                        row.phase,
                        colorScheme: colorScheme,
                        monochrome: monochrome,
                        isLuminanceReduced: isLuminanceReduced
                    )
                )
                .layoutPriority(1)
        }
    }
}

private enum AgentPhaseStyle {
    static func symbol(_ phase: String) -> String {
        switch phase {
        case "waiting_for_approval": "exclamationmark.circle.fill"
        case "waiting_for_input": "questionmark.circle.fill"
        case "failed": "xmark.octagon.fill"
        case "completed": "checkmark.circle.fill"
        case "starting": "circle.dotted"
        case "stale": "clock.arrow.circlepath"
        default: "circle.dashed"
        }
    }

    static func color(
        _ phase: String?,
        colorScheme: ColorScheme,
        monochrome: Bool,
        isLuminanceReduced: Bool = false
    ) -> Color {
        if isLuminanceReduced { return .secondary }
        if monochrome { return .primary }
        let light = colorScheme == .light
        switch phase {
        case "waiting_for_approval": return Color(hex: light ? "#d97706" : "#fcd34d")
        case "waiting_for_input": return Color(hex: light ? "#4f46e5" : "#a5b4fc")
        case "failed": return Color(hex: light ? "#dc2626" : "#fca5a5")
        case "completed": return Color(hex: light ? "#059669" : "#6ee7b7")
        case "stale": return .secondary
        default: return Color(hex: light ? "#0284c7" : "#7dd3fc")
        }
    }

    static func staleRows(
        _ rows: [AgentActivityRow],
        outOfDateLabel: String
    ) -> [AgentActivityRow] {
        rows.map { row in
            if row.phase == "completed" || row.phase == "failed" { return row }
            var copy = row
            copy.phase = "stale"
            copy.status = outOfDateLabel
            return copy
        }
    }
}

/// Riptide twin-wave mark rendered as a crisp tintable vector.
private struct RiptideMarkLogo: View {
    let height: CGFloat
    let color: Color

    var body: some View {
        RiptideWaveShape()
            .stroke(
                color,
                style: StrokeStyle(
                    lineWidth: max(1.6, height * 0.175),
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: height * 1.48, height: height)
            .accessibilityHidden(true)
    }
}

private struct RiptideWaveShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()

        // Upper crest
        path.move(to: CGPoint(x: w * 0.08, y: h * 0.56))
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.18),
            control1: CGPoint(x: w * 0.25, y: h * 0.56),
            control2: CGPoint(x: w * 0.33, y: h * 0.18)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.92, y: h * 0.56),
            control1: CGPoint(x: w * 0.67, y: h * 0.18),
            control2: CGPoint(x: w * 0.75, y: h * 0.56)
        )

        // Lower crest
        path.move(to: CGPoint(x: w * 0.18, y: h * 0.84))
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.50),
            control1: CGPoint(x: w * 0.31, y: h * 0.84),
            control2: CGPoint(x: w * 0.37, y: h * 0.50)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.82, y: h * 0.84),
            control1: CGPoint(x: w * 0.63, y: h * 0.50),
            control2: CGPoint(x: w * 0.69, y: h * 0.84)
        )

        return path
    }
}

private extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b, a: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b, a) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF, 255)
        case 8:
            (r, g, b, a) = ((int >> 24) & 0xFF, (int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b, a) = (128, 128, 128, 255)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }
}
