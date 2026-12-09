import SwiftUI
import UIKit
import WebKit

extension View {
    func transcriptTimestampReveal() -> some View {
        modifier(TranscriptTimestampReveal())
    }

    @ViewBuilder
    func transcriptTimestamp(_ date: Date?, outgoing: Bool = false) -> some View {
        if let date {
            modifier(TranscriptTimestamp(date: date, outgoing: outgoing))
        } else {
            self
        }
    }
}

private extension EnvironmentValues {
    @Entry var transcriptTimestampOffset: CGFloat = 0
}

private struct TranscriptTimestampReveal: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption2) private var width: CGFloat = 104
    @State private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        let direction: CGFloat = layoutDirection == .leftToRight ? -1 : 1
        content
            .environment(\.transcriptTimestampOffset, offset)
            .gesture(TranscriptTimestampPan(direction: direction) { translation in
                if let translation {
                    offset = min(width, max(0, translation))
                } else {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { offset = 0 }
                }
            })
    }
}

private struct TranscriptTimestamp: ViewModifier {
    @Environment(\.transcriptTimestampOffset) private var reveal
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .caption2) private var width: CGFloat = 104
    let date: Date
    let outgoing: Bool

    func body(content: Content) -> some View {
        let direction: CGFloat = layoutDirection == .leftToRight ? 1 : -1
        content
            .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
            .padding(.trailing, reveal)
            .overlay(alignment: .topTrailing) {
                if reveal > 0 {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(date, format: .dateTime.day().month(.abbreviated).year())
                        Text(date, format: .dateTime.hour().minute())
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.leading, 8)
                    .frame(width: width, alignment: .trailing)
                    .offset(x: (width - reveal) * direction)
                    .opacity(reveal / width)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .accessibilityCustomContent("Date and time", Text(date, format: .dateTime.year().month().day().hour().minute()))
    }
}

private struct TranscriptTimestampPan: UIGestureRecognizerRepresentable {
    let direction: CGFloat
    let changed: (CGFloat?) -> Void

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
        case .began, .changed: changed(recognizer.translation(in: recognizer.view).x * direction)
        case .ended, .cancelled, .failed: changed(nil)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var direction: CGFloat

        init(direction: CGFloat) { self.direction = direction }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.x * direction > abs(velocity.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Let native controls, interactive demo canvases, and wide scrollable content handle their own touches.
            var view = touch.view
            while let current = view {
                if current is UIControl || current is WKWebView { return false }
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
                   scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }
    }
}
