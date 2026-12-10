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

/// Official Riptide Counter-Current R mark rendered as a crisp tintable vector.
private struct RiptideMarkLogo: View {
    let height: CGFloat
    let color: Color

    var body: some View {
        RiptideCounterCurrentShape()
            .fill(color)
            .frame(width: height * (530.0 / 594.0), height: height)
            .accessibilityHidden(true)
    }
}

private struct RiptideCounterCurrentShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * w, y: rect.minY + y * h)
        }
        var path = Path()

        // Upper counter-current ribbon
        path.move(to: pt(0.0792, 0.0690))
        path.addLine(to: pt(0.5628, 0.0686))
        path.addCurve(to: pt(0.8424, 0.1746), control1: pt(0.6800, 0.0685), control2: pt(0.7780, 0.1120))
        path.addCurve(to: pt(0.9226, 0.3939), control1: pt(0.9032, 0.2354), control2: pt(0.9261, 0.3141))
        path.addCurve(to: pt(0.8509, 0.5567), control1: pt(0.9180, 0.4580), control2: pt(0.8920, 0.5120))
        path.addCurve(to: pt(0.7226, 0.6448), control1: pt(0.8188, 0.5936), control2: pt(0.7732, 0.6301))
        path.addLine(to: pt(0.5623, 0.5000))
        path.addCurve(to: pt(0.6784, 0.4680), control1: pt(0.6080, 0.4995), control2: pt(0.6460, 0.4910))
        path.addCurve(to: pt(0.7286, 0.3753), control1: pt(0.7080, 0.4450), control2: pt(0.7265, 0.4130))
        path.addCurve(to: pt(0.6312, 0.2487), control1: pt(0.7295, 0.3240), control2: pt(0.6920, 0.2680))
        path.addCurve(to: pt(0.5361, 0.2418), control1: pt(0.6002, 0.2406), control2: pt(0.5681, 0.2417))
        path.addLine(to: pt(0.3380, 0.2416))
        path.addCurve(to: pt(0.2220, 0.1980), control1: pt(0.2920, 0.2416), control2: pt(0.2520, 0.2260))
        path.addLine(to: pt(0.0792, 0.0690))
        path.closeSubpath()

        // Lower counter-current ribbon
        path.move(to: pt(0.0774, 0.3283))
        path.addCurve(to: pt(0.3204, 0.3995), control1: pt(0.1650, 0.3285), control2: pt(0.2520, 0.3540))
        path.addCurve(to: pt(0.4214, 0.4835), control1: pt(0.3573, 0.4241), control2: pt(0.3889, 0.4545))
        path.addLine(to: pt(0.9208, 0.9310))
        path.addLine(to: pt(0.7454, 0.9315))
        path.addCurve(to: pt(0.5898, 0.8784), control1: pt(0.6825, 0.9319), control2: pt(0.6352, 0.9184))
        path.addLine(to: pt(0.2566, 0.5803))
        path.addCurve(to: pt(0.0774, 0.5000), control1: pt(0.2025, 0.5316), control2: pt(0.1545, 0.5073))
        path.addLine(to: pt(0.0774, 0.3283))
        path.closeSubpath()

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
