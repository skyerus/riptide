import RiptideCore
import SafariServices
import SwiftUI
import UIKit

/// Native horizontal scrollable product shelf embedded inline inside Riptide chat messages.
struct ChatShoppingCardsView: View {
    let shelf: ShoppingShelf
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil

    @State private var browsingItem: ShoppingCardItem?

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
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(shelf.items) { item in
                        ShoppingProductCard(
                            item: item,
                            openItem: { browsingItem = item },
                            buyItem: requestBuy.map { handler in { handler(item) } }
                        )
                    }
                }
                .padding(.vertical, 2)
            }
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
    let openItem: () -> Void
    let buyItem: (() -> Void)?

    private let cardWidth: CGFloat = 244

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: openItem) {
                VStack(alignment: .leading, spacing: 10) {
                    thumbnail

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(item.merchant)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)

                            if let badge = item.badge {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(ChatTheme.sidebarAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                                    .lineLimit(1)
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

            Spacer(minLength: 10)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.price)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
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
                        .frame(width: 32, height: 32)
                        .background(ChatTheme.raised, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View \(item.title)")

                if let buyItem {
                    Button(action: buyItem) {
                        Text("Buy")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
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
            .frame(width: cardWidth, height: 132)
            .clipped()
        } else {
            placeholderImage
                .frame(width: cardWidth, height: 84)
        }
    }

    private var placeholderImage: some View {
        ZStack {
            ChatTheme.raised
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
        controller.preferredBarTintColor = UIColor(ChatTheme.background)
        controller.preferredControlTintColor = UIColor(ChatTheme.sidebarAccent)
        controller.dismissButtonStyle = .done
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
