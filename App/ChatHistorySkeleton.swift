import SwiftUI

struct ChatHistorySkeleton: View {
    var compact: Bool = false

    var body: some View {
        Group {
            if compact {
                compactPlaceholders
            } else {
                placeholders
            }
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(compact ? "Loading earlier messages" : "Loading chat history")
        .accessibilityIdentifier(compact ? "chat-history-earlier-skeleton" : "chat-history-skeleton")
    }

    private var compactPlaceholders: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 410)
            VStack(spacing: 18) {
                prompt(width: width * 0.52)
                reply(width: width, lines: [0.88, 0.64])
            }
        }
        .frame(height: 112)
        .clipped()
    }

    private var placeholders: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 410)
            VStack(spacing: 25) {
                prompt(width: width * 0.59)
                reply(width: width, lines: [0.94, 0.86, 0.61])
                prompt(width: width * 0.40)
                reply(width: width, lines: [0.87, 0.96, 0.77, 0.50])
                prompt(width: width * 0.70)
                reply(width: width, lines: [0.93, 0.81, 0.65])
            }
            .padding(.top, 8)
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0.45),
                    .init(color: .black.opacity(0.25), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .clipped()
        .transcriptColumn()
    }

    private func prompt(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(ChatTheme.raised)
            .frame(width: width, height: 40)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func reply(width: CGFloat, lines: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(lines, id: \.self) { line in
                Capsule()
                    .fill(ChatTheme.inset)
                    .frame(width: width * line, height: 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
