import Observation
import SwiftUI
import UIKit
import WebKit

extension View {
    func transcriptTimestampReveal() -> some View {
        modifier(TranscriptTimestampReveal())
    }

    @ViewBuilder
    func transcriptTimestamp(
        _ date: Date?,
        outgoing: Bool = false,
        alignment: VerticalAlignment = .top,
        trailingInset: CGFloat = 0
    ) -> some View {
        if let date {
            modifier(TranscriptTimestamp(
                date: date,
                outgoing: outgoing,
                alignment: alignment,
                trailingInset: trailingInset
            ))
        } else {
            self
        }
    }
}

enum TranscriptTimestampLayout {
    static let defaultWidth: CGFloat = 70
    static let maxWidth: CGFloat = 124
    static let gap: CGFloat = 10
    static let maxOvershoot: CGFloat = 16

    static func revealWidth(for scaledWidth: CGFloat) -> CGFloat {
        min(scaledWidth, maxWidth)
    }

    static func clampedReveal(for translation: CGFloat, revealWidth: CGFloat) -> CGFloat {
        guard translation > 0 else { return 0 }
        if translation <= revealWidth { return translation }
        let extra = translation - revealWidth
        let damped = (extra * maxOvershoot) / (extra + maxOvershoot * 2.2)
        return revealWidth + damped
    }

    static func dateLine(for date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) {
            return "Today"
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

@MainActor
@Observable
private final class TranscriptTimestampRevealState {
    var offset: CGFloat = 0
}

private extension EnvironmentValues {
    @Entry var transcriptTimestampRevealState: TranscriptTimestampRevealState? = nil
}

private struct TranscriptTimestampReveal: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption2) private var scaledWidth: CGFloat = TranscriptTimestampLayout.defaultWidth
    @State private var state = TranscriptTimestampRevealState()
    @State private var dragStartOffset: CGFloat = 0

    func body(content: Content) -> some View {
        let direction: CGFloat = layoutDirection == .leftToRight ? -1 : 1
        let width = TranscriptTimestampLayout.revealWidth(for: scaledWidth)
        content
            .environment(\.transcriptTimestampRevealState, state)
            .gesture(TranscriptTimestampPan(direction: direction) { phase in
                switch phase {
                case .began:
                    dragStartOffset = state.offset
                case .changed(let translation):
                    let next = TranscriptTimestampLayout.clampedReveal(
                        for: dragStartOffset + translation,
                        revealWidth: width
                    )
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        state.offset = next
                    }
                case .ended:
                    dragStartOffset = 0
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                        state.offset = 0
                    }
                }
            })
            .onDisappear {
                dragStartOffset = 0
                state.offset = 0
            }
    }
}

private struct TranscriptTimestamp: ViewModifier {
    @Environment(\.transcriptTimestampRevealState) private var state
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .caption2) private var scaledWidth: CGFloat = TranscriptTimestampLayout.defaultWidth
    @State private var contentWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0
    let date: Date
    let outgoing: Bool
    let alignment: VerticalAlignment
    let trailingInset: CGFloat

    func body(content: Content) -> some View {
        let reveal = state?.offset ?? 0
        let width = TranscriptTimestampLayout.revealWidth(for: scaledWidth)
        let labelWidth = max(48, width - TranscriptTimestampLayout.gap)
        let direction: CGFloat = layoutDirection == .leftToRight ? 1 : -1
        let shift: CGFloat = {
            guard reveal > 0 else { return 0 }
            if outgoing { return reveal }
            guard rowWidth > 0, contentWidth > 0 else { return reveal }
            let slack = max(0, rowWidth - contentWidth) + trailingInset
            return max(0, reveal - slack)
        }()
        let opacity = min(1, max(0, (reveal - 2) / max(1, width * 0.35)))

        Group {
            if outgoing {
                content
                    .offset(x: -shift * direction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                content
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        if abs(contentWidth - $0) > 0.5 { contentWidth = $0 }
                    }
                    .offset(x: -shift * direction)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        if abs(rowWidth - $0) > 0.5 { rowWidth = $0 }
                    }
            }
        }
        .overlay(alignment: Alignment(horizontal: .trailing, vertical: alignment)) {
            if opacity > 0.001 {
                TranscriptTimestampLabel(date: date)
                    .equatable()
                    .padding(.top, alignment == .top ? 2 : 0)
                    .frame(width: labelWidth, alignment: .trailing)
                    .offset(x: (width - reveal) * direction)
                    .opacity(opacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityCustomContent(
            "Date and time",
            Text(date, format: .dateTime.year().month().day().hour().minute())
        )
    }
}

private struct TranscriptTimestampLabel: View, Equatable {
    let date: Date

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.date == rhs.date
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(TranscriptTimestampLayout.dateLine(for: date))
            Text(date, format: .dateTime.hour().minute())
        }
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(ChatTheme.muted)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
}

private enum TranscriptTimestampPanPhase {
    case began
    case changed(CGFloat)
    case ended
}

private struct TranscriptTimestampPan: UIGestureRecognizerRepresentable {
    let direction: CGFloat
    let changed: (TranscriptTimestampPanPhase) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(direction: direction)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.direction = direction
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began:
            recognizer.setTranslation(.zero, in: recognizer.view)
            changed(.began)
        case .changed:
            changed(.changed(recognizer.translation(in: recognizer.view).x * direction))
        case .ended, .cancelled, .failed:
            changed(.ended)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var direction: CGFloat

        init(direction: CGFloat) { self.direction = direction }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            let horizontal = velocity.x * direction
            let vertical = abs(velocity.y)
            if horizontal > 0 && horizontal > vertical * 1.25 {
                return true
            }
            let translation = pan.translation(in: pan.view)
            let dx = translation.x * direction
            let dy = abs(translation.y)
            return dx > 6 && dx > dy * 1.5
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Let native controls, active text selection, web demos, and horizontal scrollers handle their own touches.
            var view = touch.view
            while let current = view {
                if current is UIControl || current is WKWebView { return false }
                if let textView = current as? UITextView, textView.selectedRange.length > 0 { return false }
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled {
                    if scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                    if scroll.isDecelerating { return false }
                }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let scroll = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scroll.panGestureRecognizer else { return false }
            return scroll.contentSize.width <= scroll.bounds.width + 1
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}
