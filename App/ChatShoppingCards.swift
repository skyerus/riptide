import RiptideCore
import SafariServices
import SwiftUI
import UIKit

/// Native horizontal scrollable product shelf embedded inline inside Riptide chat messages.
struct ChatShoppingCardsView: View {
    let shelf: ShoppingShelf
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil

    @State private var browsingItem: ShoppingCardItem?

    private var hasAnyImage: Bool {
        shelf.items.contains { $0.imageURL != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = shelf.title, !title.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "bag")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                }
                .accessibilityAddTraits(.isHeader)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(shelf.items) { item in
                        ShoppingProductCard(
                            item: item,
                            thumbnailHeight: hasAnyImage ? 136 : 76,
                            openItem: { browsingItem = item },
                            buyItem: requestBuy.map { handler in { handler(item) } }
                        )
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, ChatTheme.gutter, for: .scrollContent)
            .padding(.horizontal, -ChatTheme.gutter)
            .scrollTargetBehavior(.viewAligned)
            .accessibilityIdentifier("shopping-cards-carousel")
        }
        .sheet(item: $browsingItem) { item in
            ShoppingSafariSheet(url: item.url)
                .ignoresSafeArea()
        }
    }
}

private struct ShoppingProductCard: View {
    let item: ShoppingCardItem
    let thumbnailHeight: CGFloat
    let openItem: () -> Void
    let buyItem: (() -> Void)?

    @ScaledMetric(relativeTo: .body) private var scaledCardWidth: CGFloat = 248

    private var cardWidth: CGFloat {
        min(max(scaledCardWidth, 232), 320)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: openItem) {
                VStack(alignment: .leading, spacing: 10) {
                    thumbnail
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(ChatTheme.border.opacity(0.6))
                                .frame(height: 0.5)
                        }

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .center, spacing: 6) {
                            Text(item.merchant)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)

                            if let badge = item.badge {
                                Spacer(minLength: 4)
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(ChatTheme.sidebarAccent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let variant = item.variant {
                            Text(variant)
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)
                        }

                        Text(item.summary)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.title), \(item.price) at \(item.merchant)")
            .accessibilityHint("Opens product page")
            .accessibilityIdentifier("shopping-card-\(item.id)")

            Spacer(minLength: 12)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.price)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if let rating = item.rating {
                        Text(rating)
                            .font(.caption2)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button(action: openItem) {
                    Image(systemName: "safari")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .frame(width: 36, height: 36)
                        .background(ChatTheme.raised, in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View \(item.title) in Safari")

                if let buyItem {
                    Button(action: buyItem) {
                        Text("Buy")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Buy \(item.title)")
                    .accessibilityIdentifier("shopping-card-buy-\(item.id)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(width: cardWidth, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape.strokeBorder(ChatTheme.border, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .clipShape(shape)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let imageURL = item.imageURL {
            AsyncImage(url: imageURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                case .failure:
                    placeholderImage
                case .empty:
                    ZStack {
                        ChatTheme.raised
                        ProgressView()
                            .controlSize(.small)
                            .tint(ChatTheme.muted)
                    }
                @unknown default:
                    placeholderImage
                }
            }
            .frame(width: cardWidth, height: thumbnailHeight)
            .clipped()
        } else {
            placeholderImage
                .frame(width: cardWidth, height: thumbnailHeight)
        }
    }

    private var placeholderImage: some View {
        ZStack {
            LinearGradient(
                colors: [ChatTheme.raised, ChatTheme.surface],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "bag")
                .font(.title3)
                .foregroundStyle(ChatTheme.muted.opacity(0.65))
                .accessibilityHidden(true)
        }
    }
}

private struct ShoppingSafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        config.barCollapsingEnabled = true
        let controller = SFSafariViewController(url: url, configuration: config)
        controller.overrideUserInterfaceStyle = .dark
        controller.preferredBarTintColor = UIColor(ChatTheme.background)
        controller.preferredControlTintColor = UIColor(ChatTheme.sidebarAccent)
        controller.dismissButtonStyle = .done
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
