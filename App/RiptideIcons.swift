import SwiftUI

/// Official Riptide "Counter-Current R" geometric brand mark (normalized 530×594 aspect ~0.892).
struct RiptideMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let aspect: CGFloat = 530.0 / 594.0
        let drawW: CGFloat
        let drawH: CGFloat
        if rect.width / max(rect.height, 1e-4) > aspect {
            drawH = rect.height
            drawW = drawH * aspect
        } else {
            drawW = rect.width
            drawH = drawW / aspect
        }
        let ox = rect.minX + (rect.width - drawW) * 0.5
        let oy = rect.minY + (rect.height - drawH) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * drawW, y: oy + y * drawH)
        }

        var path = Path()

        // Upper counter-current ribbon
        path.move(to: pt(0.0792, 0.0690))
        path.addLine(to: pt(0.5628, 0.0686))
        path.addCurve(
            to: pt(0.8424, 0.1746),
            control1: pt(0.6800, 0.0685),
            control2: pt(0.7780, 0.1120)
        )
        path.addCurve(
            to: pt(0.9226, 0.3939),
            control1: pt(0.9032, 0.2354),
            control2: pt(0.9261, 0.3141)
        )
        path.addCurve(
            to: pt(0.8509, 0.5567),
            control1: pt(0.9180, 0.4580),
            control2: pt(0.8920, 0.5120)
        )
        path.addCurve(
            to: pt(0.7226, 0.6448),
            control1: pt(0.8188, 0.5936),
            control2: pt(0.7732, 0.6301)
        )
        path.addLine(to: pt(0.5623, 0.5000))
        path.addCurve(
            to: pt(0.6784, 0.4680),
            control1: pt(0.6080, 0.4995),
            control2: pt(0.6460, 0.4910)
        )
        path.addCurve(
            to: pt(0.7286, 0.3753),
            control1: pt(0.7080, 0.4450),
            control2: pt(0.7265, 0.4130)
        )
        path.addCurve(
            to: pt(0.6312, 0.2487),
            control1: pt(0.7295, 0.3240),
            control2: pt(0.6920, 0.2680)
        )
        path.addCurve(
            to: pt(0.5361, 0.2418),
            control1: pt(0.6002, 0.2406),
            control2: pt(0.5681, 0.2417)
        )
        path.addLine(to: pt(0.3380, 0.2416))
        path.addCurve(
            to: pt(0.2220, 0.1980),
            control1: pt(0.2920, 0.2416),
            control2: pt(0.2520, 0.2260)
        )
        path.addLine(to: pt(0.0792, 0.0690))
        path.closeSubpath()

        // Lower counter-current ribbon
        path.move(to: pt(0.0774, 0.3283))
        path.addCurve(
            to: pt(0.3204, 0.3995),
            control1: pt(0.1650, 0.3285),
            control2: pt(0.2520, 0.3540)
        )
        path.addCurve(
            to: pt(0.4214, 0.4835),
            control1: pt(0.3573, 0.4241),
            control2: pt(0.3889, 0.4545)
        )
        path.addLine(to: pt(0.9208, 0.9310))
        path.addLine(to: pt(0.7454, 0.9315))
        path.addCurve(
            to: pt(0.5898, 0.8784),
            control1: pt(0.6825, 0.9319),
            control2: pt(0.6352, 0.9184)
        )
        path.addLine(to: pt(0.2566, 0.5803))
        path.addCurve(
            to: pt(0.0774, 0.5000),
            control1: pt(0.2025, 0.5316),
            control2: pt(0.1545, 0.5073)
        )
        path.addLine(to: pt(0.0774, 0.3283))
        path.closeSubpath()

        return path
    }
}

struct RiptideBrandMark: View {
    var size: CGFloat = 22
    var color: Color = ChatTheme.sidebarAccent

    var body: some View {
        RiptideMarkShape()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Cohesive minimalist geometric icon library crafted on a 24×24 architectural grid.
/// Replaces generic SF Symbols across primary Riptide navigation, headers, cards, and settings.
enum RiptideGlyph {
    case threads
    case agents
    case settings
    case compose
    case bell
    case plus
    case search
    case terminal
    case arrowUp
    case arrowUpRight
    case chevronRight
    case chevronDown
    case environments
    case steer
    case storage
    case cache
    case trash
    case reconnect
    case expand
    case shield
    case link
    case canvas
    case video
    case vector
    case waveform
    case host
    case wrench
    case globe
    case lock
    case pin
    case ellipsis
    case check
    case close
}

struct RiptideIcon: View {
    let glyph: RiptideGlyph
    var size: CGFloat = 18
    var weight: CGFloat = 1.55
    var filled: Bool = false

    var body: some View {
        RiptideGlyphShape(glyph: glyph, filled: filled)
            .stroke(
                style: StrokeStyle(
                    lineWidth: weight,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct RiptideGlyphShape: Shape {
    let glyph: RiptideGlyph
    let filled: Bool

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24.0
        let ox = rect.minX + (rect.width - 24.0 * s) * 0.5
        let oy = rect.minY + (rect.height - 24.0 * s) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, r: CGFloat = 0) -> Path {
            Path(roundedRect: CGRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s), cornerRadius: r * s)
        }

        var p = Path()

        switch glyph {
        case .threads:
            // Minimal architectural stacked message frame + crisp offset signal line
            p.addPath(box(3.2, 4.2, 17.6, 12.2, r: 3.0))
            p.move(to: pt(7.2, 8.6))
            p.addLine(to: pt(16.8, 8.6))
            p.move(to: pt(7.2, 12.2))
            p.addLine(to: pt(13.2, 12.2))
            p.move(to: pt(6.5, 19.6))
            p.addLine(to: pt(17.5, 19.6))

        case .agents:
            // Architectural 4-point node ring / command aperture
            p.addEllipse(in: CGRect(x: ox + 8.0 * s, y: oy + 8.0 * s, width: 8.0 * s, height: 8.0 * s))
            p.move(to: pt(12, 3.0)); p.addLine(to: pt(12, 6.2))
            p.move(to: pt(12, 17.8)); p.addLine(to: pt(12, 21.0))
            p.move(to: pt(3.0, 12)); p.addLine(to: pt(6.2, 12))
            p.move(to: pt(17.8, 12)); p.addLine(to: pt(21.0, 12))
            if filled {
                p.addEllipse(in: CGRect(x: ox + 10.6 * s, y: oy + 10.6 * s, width: 2.8 * s, height: 2.8 * s))
            }

        case .settings:
            // Precision twin horizontal architectural sliders
            p.move(to: pt(3.5, 8.0)); p.addLine(to: pt(8.5, 8.0))
            p.move(to: pt(13.5, 8.0)); p.addLine(to: pt(20.5, 8.0))
            p.addEllipse(in: CGRect(x: ox + 8.5 * s, y: oy + 5.5 * s, width: 5.0 * s, height: 5.0 * s))
            p.move(to: pt(3.5, 16.0)); p.addLine(to: pt(11.5, 16.0))
            p.move(to: pt(16.5, 16.0)); p.addLine(to: pt(20.5, 16.0))
            p.addEllipse(in: CGRect(x: ox + 11.5 * s, y: oy + 13.5 * s, width: 5.0 * s, height: 5.0 * s))

        case .compose:
            // Clean architectural open square + precision diagonal nib
            p.move(to: pt(12.2, 4.5))
            p.addLine(to: pt(6.5, 4.5))
            p.addQuadCurve(to: pt(4.5, 6.5), control: pt(4.5, 4.5))
            p.addLine(to: pt(4.5, 17.5))
            p.addQuadCurve(to: pt(6.5, 19.5), control: pt(4.5, 19.5))
            p.addLine(to: pt(17.5, 19.5))
            p.addQuadCurve(to: pt(19.5, 17.5), control: pt(19.5, 19.5))
            p.addLine(to: pt(19.5, 11.8))
            p.move(to: pt(11.0, 13.0))
            p.addLine(to: pt(19.6, 4.4))
            p.move(to: pt(16.6, 4.4))
            p.addLine(to: pt(19.6, 4.4))
            p.addLine(to: pt(19.6, 7.4))

        case .bell:
            p.move(to: pt(6.2, 15.8))
            p.addLine(to: pt(6.2, 10.6))
            p.addCurve(to: pt(12.0, 4.4), control1: pt(6.2, 6.8), control2: pt(8.6, 4.4))
            p.addCurve(to: pt(17.8, 10.6), control1: pt(15.4, 4.4), control2: pt(17.8, 6.8))
            p.addLine(to: pt(17.8, 15.8))
            p.addLine(to: pt(19.4, 17.4))
            p.addLine(to: pt(4.6, 17.4))
            p.closeSubpath()
            p.move(to: pt(9.8, 20.0))
            p.addQuadCurve(to: pt(14.2, 20.0), control: pt(12.0, 21.4))

        case .plus:
            p.move(to: pt(12.0, 5.2)); p.addLine(to: pt(12.0, 18.8))
            p.move(to: pt(5.2, 12.0)); p.addLine(to: pt(18.8, 12.0))

        case .search:
            p.addEllipse(in: CGRect(x: ox + 4.4 * s, y: oy + 4.4 * s, width: 12.2 * s, height: 12.2 * s))
            p.move(to: pt(15.2, 15.2))
            p.addLine(to: pt(19.8, 19.8))

        case .terminal:
            p.addPath(box(3.2, 4.6, 17.6, 14.8, r: 3.0))
            p.move(to: pt(7.2, 9.4))
            p.addLine(to: pt(10.4, 12.0))
            p.addLine(to: pt(7.2, 14.6))
            p.move(to: pt(12.2, 14.6))
            p.addLine(to: pt(16.6, 14.6))

        case .arrowUp:
            p.move(to: pt(12.0, 18.5)); p.addLine(to: pt(12.0, 5.8))
            p.move(to: pt(6.8, 10.8)); p.addLine(to: pt(12.0, 5.6)); p.addLine(to: pt(17.2, 10.8))

        case .arrowUpRight:
            // Exact Sable House 16x16 architectural diagonal arrow (replaces Unicode ↗)
            p.move(to: pt(6.5, 17.5)); p.addLine(to: pt(17.5, 6.5))
            p.move(to: pt(9.2, 6.5)); p.addLine(to: pt(17.5, 6.5)); p.addLine(to: pt(17.5, 14.8))

        case .chevronRight:
            p.move(to: pt(9.5, 6.5)); p.addLine(to: pt(15.0, 12.0)); p.addLine(to: pt(9.5, 17.5))

        case .chevronDown:
            p.move(to: pt(6.5, 9.5)); p.addLine(to: pt(12.0, 15.0)); p.addLine(to: pt(17.5, 9.5))

        case .environments:
            p.addPath(box(4.0, 4.4, 16.0, 6.2, r: 2.0))
            p.addPath(box(4.0, 13.4, 16.0, 6.2, r: 2.0))
            p.move(to: pt(7.4, 7.5)); p.addLine(to: pt(7.8, 7.5))
            p.move(to: pt(7.4, 16.5)); p.addLine(to: pt(7.8, 16.5))

        case .steer:
            p.addEllipse(in: CGRect(x: ox + 3.6 * s, y: oy + 3.6 * s, width: 16.8 * s, height: 16.8 * s))
            p.move(to: pt(12.0, 15.6)); p.addLine(to: pt(12.0, 8.6))
            p.move(to: pt(8.8, 11.6)); p.addLine(to: pt(12.0, 8.4)); p.addLine(to: pt(15.2, 11.6))

        case .storage:
            p.move(to: pt(4.5, 13.5))
            p.addLine(to: pt(6.2, 6.2))
            p.addQuadCurve(to: pt(8.2, 4.8), control: pt(6.6, 4.8))
            p.addLine(to: pt(15.8, 4.8))
            p.addQuadCurve(to: pt(17.8, 6.2), control: pt(17.4, 4.8))
            p.addLine(to: pt(19.5, 13.5))
            p.addPath(box(4.2, 13.5, 15.6, 5.7, r: 2.0))
            p.move(to: pt(15.6, 16.3)); p.addLine(to: pt(16.6, 16.3))

        case .cache:
            p.addPath(box(4.2, 5.0, 15.6, 14.0, r: 2.6))
            p.move(to: pt(4.2, 13.4)); p.addLine(to: pt(9.0, 13.4))
            p.addLine(to: pt(10.3, 15.4)); p.addLine(to: pt(13.7, 15.4))
            p.addLine(to: pt(15.0, 13.4)); p.addLine(to: pt(19.8, 13.4))

        case .trash:
            p.move(to: pt(4.6, 6.8)); p.addLine(to: pt(19.4, 6.8))
            p.move(to: pt(9.2, 6.8)); p.addLine(to: pt(9.2, 4.6)); p.addLine(to: pt(14.8, 4.6)); p.addLine(to: pt(14.8, 6.8))
            p.move(to: pt(6.6, 6.8)); p.addLine(to: pt(7.6, 19.2)); p.addLine(to: pt(16.4, 19.2)); p.addLine(to: pt(17.4, 6.8))
            p.move(to: pt(10.4, 10.6)); p.addLine(to: pt(10.4, 15.8))
            p.move(to: pt(13.6, 10.6)); p.addLine(to: pt(13.6, 15.8))

        case .reconnect:
            p.addArc(center: pt(12, 12), radius: 7.4 * s, startAngle: .degrees(-40), endAngle: .degrees(245), clockwise: false)
            p.move(to: pt(17.8, 4.6)); p.addLine(to: pt(18.0, 8.6)); p.addLine(to: pt(14.0, 8.4))

        case .expand:
            p.move(to: pt(14.2, 5.0)); p.addLine(to: pt(19.0, 5.0)); p.addLine(to: pt(19.0, 9.8))
            p.move(to: pt(19.0, 5.0)); p.addLine(to: pt(13.5, 10.5))
            p.move(to: pt(9.8, 19.0)); p.addLine(to: pt(5.0, 19.0)); p.addLine(to: pt(5.0, 14.2))
            p.move(to: pt(5.0, 19.0)); p.addLine(to: pt(10.5, 13.5))

        case .shield:
            p.move(to: pt(12.0, 3.8))
            p.addLine(to: pt(18.6, 6.6))
            p.addLine(to: pt(18.6, 12.2))
            p.addCurve(to: pt(12.0, 20.2), control1: pt(18.6, 16.4), control2: pt(15.6, 18.8))
            p.addCurve(to: pt(5.4, 12.2), control1: pt(8.4, 18.8), control2: pt(5.4, 16.4))
            p.addLine(to: pt(5.4, 6.6))
            p.closeSubpath()
            p.move(to: pt(9.2, 12.0)); p.addLine(to: pt(11.2, 14.0)); p.addLine(to: pt(15.2, 9.8))

        case .link:
            p.move(to: pt(10.2, 13.8)); p.addLine(to: pt(13.8, 10.2))
            p.move(to: pt(8.6, 15.4))
            p.addLine(to: pt(6.6, 17.4))
            p.addCurve(to: pt(6.6, 11.4), control1: pt(4.8, 15.6), control2: pt(4.8, 13.2))
            p.addLine(to: pt(9.6, 8.4))
            p.move(to: pt(15.4, 8.6))
            p.addLine(to: pt(17.4, 6.6))
            p.addCurve(to: pt(17.4, 12.6), control1: pt(19.2, 8.4), control2: pt(19.2, 10.8))
            p.addLine(to: pt(14.4, 15.6))

        case .canvas:
            p.addPath(box(3.8, 4.8, 16.4, 14.4, r: 2.8))
            p.move(to: pt(7.8, 14.8))
            p.addCurve(to: pt(16.2, 9.2), control1: pt(10.5, 14.8), control2: pt(13.5, 9.2))
            p.addEllipse(in: CGRect(x: ox + 7.2 * s, y: oy + 7.6 * s, width: 2.6 * s, height: 2.6 * s))

        case .video:
            p.addPath(box(3.8, 5.2, 16.4, 13.6, r: 2.8))
            p.move(to: pt(10.2, 9.2)); p.addLine(to: pt(15.2, 12.0)); p.addLine(to: pt(10.2, 14.8)); p.closeSubpath()

        case .vector:
            p.move(to: pt(5.5, 18.5)); p.addCurve(to: pt(18.5, 5.5), control1: pt(5.5, 10.0), control2: pt(14.0, 14.0))
            p.addPath(box(4.0, 17.0, 3.0, 3.0, r: 0.6))
            p.addPath(box(17.0, 4.0, 3.0, 3.0, r: 0.6))

        case .waveform:
            p.move(to: pt(4.5, 12.0)); p.addLine(to: pt(4.5, 12.0))
            p.move(to: pt(7.5, 9.2)); p.addLine(to: pt(7.5, 14.8))
            p.move(to: pt(10.5, 6.0)); p.addLine(to: pt(10.5, 18.0))
            p.move(to: pt(13.5, 8.0)); p.addLine(to: pt(13.5, 16.0))
            p.move(to: pt(16.5, 9.6)); p.addLine(to: pt(16.5, 14.4))
            p.move(to: pt(19.5, 11.2)); p.addLine(to: pt(19.5, 12.8))

        case .host:
            p.addPath(box(4.0, 5.2, 16.0, 10.6, r: 2.2))
            p.move(to: pt(2.6, 18.6)); p.addLine(to: pt(21.4, 18.6))

        case .wrench:
            p.move(to: pt(5.8, 18.2)); p.addLine(to: pt(13.8, 10.2))
            p.addArc(center: pt(16.0, 8.0), radius: 3.4 * s, startAngle: .degrees(35), endAngle: .degrees(245), clockwise: false)

        case .globe:
            p.addEllipse(in: CGRect(x: ox + 4.0 * s, y: oy + 4.0 * s, width: 16.0 * s, height: 16.0 * s))
            p.move(to: pt(4.0, 12.0)); p.addLine(to: pt(20.0, 12.0))
            p.addEllipse(in: CGRect(x: ox + 8.4 * s, y: oy + 4.0 * s, width: 7.2 * s, height: 16.0 * s))

        case .lock:
            p.addPath(box(5.6, 10.8, 12.8, 8.8, r: 2.2))
            p.move(to: pt(8.6, 10.8)); p.addLine(to: pt(8.6, 7.8))
            p.addArc(center: pt(12.0, 7.8), radius: 3.4 * s, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            p.addLine(to: pt(15.4, 10.8))

        case .pin:
            p.move(to: pt(14.5, 4.5)); p.addLine(to: pt(19.5, 9.5))
            p.move(to: pt(16.5, 6.5)); p.addLine(to: pt(11.5, 11.5))
            p.move(to: pt(9.0, 9.0)); p.addLine(to: pt(15.0, 15.0))
            p.move(to: pt(11.5, 12.5)); p.addLine(to: pt(5.5, 18.5))

        case .ellipsis:
            p.addEllipse(in: CGRect(x: ox + 4.8 * s, y: oy + 10.8 * s, width: 2.4 * s, height: 2.4 * s))
            p.addEllipse(in: CGRect(x: ox + 10.8 * s, y: oy + 10.8 * s, width: 2.4 * s, height: 2.4 * s))
            p.addEllipse(in: CGRect(x: ox + 16.8 * s, y: oy + 10.8 * s, width: 2.4 * s, height: 2.4 * s))

        case .check:
            p.move(to: pt(5.2, 12.4)); p.addLine(to: pt(9.8, 17.0)); p.addLine(to: pt(18.8, 7.2))

        case .close:
            p.move(to: pt(6.5, 6.5)); p.addLine(to: pt(17.5, 17.5))
            p.move(to: pt(17.5, 6.5)); p.addLine(to: pt(6.5, 17.5))
        }

        return p
    }
}
