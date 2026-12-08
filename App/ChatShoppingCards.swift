import RiptideCore
import SafariServices
import SwiftUI
import UIKit

/// Native horizontal scrollable product shelf embedded inline inside Riptide chat messages.
struct ChatShoppingCardsView: View {
    let shelf: ShoppingShelf
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil

    @State private var expandedItem: ShoppingCardItem?
    @State private var browsingItem: ShoppingCardItem?

    private var hasAnyImage: Bool {
        shelf.items.contains { $0.imageURL != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "bag")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .accessibilityHidden(true)
                    Text(shelf.title ?? "Products")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                }
                .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 8)

                if let first = shelf.items.first {
                    Button {
                        expandedItem = first
                    } label: {
                        HStack(spacing: 3) {
                            Text(shelf.items.count > 1 ? "All \(shelf.items.count)" : "Expand")
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(ChatTheme.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(ChatTheme.surface, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open larger product carousel")
                    .accessibilityIdentifier("shopping-shelf-expand")
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(shelf.items) { item in
                        ShoppingProductCard(
                            item: item,
                            thumbnailHeight: hasAnyImage ? 236 : 88,
                            expandItem: { expandedItem = item },
                            openSafari: { browsingItem = item },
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
        .sheet(item: $expandedItem) { selected in
            ShoppingShelfSheet(
                shelf: shelf,
                initialItem: selected,
                requestBuy: requestBuy
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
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
    let expandItem: () -> Void
    let openSafari: () -> Void
    let buyItem: (() -> Void)?

    @ScaledMetric(relativeTo: .body) private var scaledCardWidth: CGFloat = 256

    private var cardWidth: CGFloat {
        min(max(scaledCardWidth, 236), 320)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: expandItem) {
                VStack(alignment: .leading, spacing: 10) {
                    ShoppingRemoteImage(url: item.imageURL, contentMode: .fill)
                        .frame(width: cardWidth, height: thumbnailHeight)
                        .clipped()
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
            .accessibilityHint("Opens larger product carousel")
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

                Button(action: openSafari) {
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
                .accessibilityIdentifier("shopping-card-safari-\(item.id)")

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
}

/// Larger interactive carousel sheet opened when tapping any inline shopping card.
private struct ShoppingShelfSheet: View {
    let shelf: ShoppingShelf
    let initialItem: ShoppingCardItem
    let requestBuy: ((ShoppingCardItem) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var activeItemID: String?
    @State private var browsingItem: ShoppingCardItem?
    @State private var lightboxItem: ShoppingCardItem?

    private var activeIndex: Int {
        guard let activeItemID,
              let index = shelf.items.firstIndex(where: { $0.id == activeItemID }) else {
            return shelf.items.firstIndex(where: { $0.id == initialItem.id }) ?? 0
        }
        return index
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let cardWidth = max(280, min(proxy.size.width - 40, 440))
                let imageHeight = max(280, min(proxy.size.height * 0.55, cardWidth * 1.1))

                VStack(spacing: 14) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(shelf.items) { item in
                                ExpandedShoppingProductCard(
                                    item: item,
                                    cardWidth: cardWidth,
                                    imageHeight: imageHeight,
                                    expandPhoto: {
                                        if item.imageURL != nil {
                                            lightboxItem = item
                                        }
                                    },
                                    openSafari: { browsingItem = item },
                                    buyItem: requestBuy.map { handler in
                                        {
                                            dismiss()
                                            handler(item)
                                        }
                                    }
                                )
                                .id(item.id)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.vertical, 4)
                    }
                    .contentMargins(.horizontal, 20, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $activeItemID)
                    .accessibilityIdentifier("shopping-expanded-carousel")

                    if shelf.items.count > 1 {
                        HStack(spacing: 10) {
                            Text("\(activeIndex + 1) of \(shelf.items.count)")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(ChatTheme.muted)

                            HStack(spacing: 6) {
                                ForEach(shelf.items) { item in
                                    let isSelected = item.id == shelf.items[activeIndex].id
                                    Button {
                                        withAnimation(.snappy) {
                                            activeItemID = item.id
                                        }
                                    } label: {
                                        Capsule()
                                            .fill(isSelected ? ChatTheme.sidebarAccent : ChatTheme.border)
                                            .frame(width: isSelected ? 18 : 6, height: 6)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Show \(item.title)")
                                }
                            }
                        }
                        .padding(.bottom, 10)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(ChatTheme.background)
            .navigationTitle(shelf.title ?? "Products")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("shopping-expanded-done")
                }
            }
            .onAppear {
                if activeItemID == nil {
                    activeItemID = initialItem.id
                }
            }
            .sheet(item: $browsingItem) { item in
                ShoppingSafariSheet(url: item.url)
                    .ignoresSafeArea()
            }
            .fullScreenCover(item: $lightboxItem) { item in
                ShoppingPhotoLightbox(item: item)
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ExpandedShoppingProductCard: View {
    let item: ShoppingCardItem
    let cardWidth: CGFloat
    let imageHeight: CGFloat
    let expandPhoto: () -> Void
    let openSafari: () -> Void
    let buyItem: (() -> Void)?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if item.imageURL != nil {
                Button(action: expandPhoto) {
                    ZStack(alignment: .bottomTrailing) {
                        ShoppingRemoteImage(url: item.imageURL, contentMode: .fill)
                            .frame(width: cardWidth, height: imageHeight)
                            .clipped()

                        Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.74), in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                            }
                            .padding(12)
                    }
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(ChatTheme.border.opacity(0.6))
                            .frame(height: 0.5)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand photo of \(item.title)")
                .accessibilityIdentifier("shopping-expanded-photo-\(item.id)")
            } else {
                ShoppingRemoteImage(url: nil, contentMode: .fill)
                    .frame(width: cardWidth, height: 140)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(ChatTheme.border.opacity(0.6))
                            .frame(height: 0.5)
                    }
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(item.merchant)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(1)

                        if let badge = item.badge {
                            Spacer(minLength: 4)
                            Text(badge)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    Text(item.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    if let variant = item.variant {
                        Text(variant)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(item.summary)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().overlay(ChatTheme.border.opacity(0.7))

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.price)
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if let rating = item.rating {
                        Text(rating)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                Button(action: openSafari) {
                    Label("Store", systemImage: "safari")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                        .padding(.horizontal, 13)
                        .frame(minHeight: 42)
                        .background(ChatTheme.raised, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(item.title) store page")
                .accessibilityIdentifier("shopping-expanded-safari-\(item.id)")

                if let buyItem {
                    Button(action: buyItem) {
                        Text("Buy")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .padding(.horizontal, 20)
                            .frame(minHeight: 42)
                            .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Buy \(item.title)")
                    .accessibilityIdentifier("shopping-expanded-buy-\(item.id)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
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
}

/// Full-screen, pinch-to-zoom photo lightbox for inspecting product imagery without cropping.
private struct ShoppingPhotoLightbox: View {
    let item: ShoppingCardItem
    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let loadedImage {
                    ZoomableProductImageView(image: loadedImage)
                        .ignoresSafeArea()
                } else if failed {
                    ContentUnavailableView("Photo unavailable", systemImage: "photo")
                        .foregroundStyle(ChatTheme.muted)
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("shopping-photo-lightbox-close")
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        Text(item.merchant)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        Text(item.price)
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    LinearGradient(
                        colors: [.black.opacity(0), .black.opacity(0.84)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .accessibilityIdentifier("shopping-photo-lightbox")
            .task(id: item.imageURL) {
                guard let url = item.imageURL else {
                    failed = true
                    return
                }
                if let cached = ShoppingImageCache.shared.image(for: url) {
                    loadedImage = cached
                    return
                }
                if let fetched = await ShoppingImageCache.shared.load(url) {
                    loadedImage = fetched
                } else {
                    failed = true
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ZoomableProductImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.backgroundColor = .clear
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.delegate = context.coordinator

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])

        context.coordinator.imageView = imageView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scrollView.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(
                    width: scrollView.bounds.width / 2.5,
                    height: scrollView.bounds.height / 2.5
                )
                let rect = CGRect(
                    x: point.x - size.width / 2,
                    y: point.y - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}

private struct ShoppingRemoteImage: View {
    let url: URL?
    let contentMode: ContentMode

    @State private var image: UIImage?
    @State private var loading = false

    var body: some View {
        Group {
            if let image {
                if contentMode == .fill {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                }
            } else if loading {
                ZStack {
                    ChatTheme.raised
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.muted)
                }
            } else {
                placeholder
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                loading = false
                return
            }
            if let cached = ShoppingImageCache.shared.image(for: url) {
                image = cached
                loading = false
                return
            }
            loading = true
            let fetched = await ShoppingImageCache.shared.load(url)
            if !Task.isCancelled {
                image = fetched
                loading = false
            }
        }
    }

    private var placeholder: some View {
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

@MainActor
private final class ShoppingImageCache {
    static let shared = ShoppingImageCache()

    private let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 48
        return cache
    }()

    func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func load(_ url: URL) async -> UIImage? {
        if let cached = image(for: url) {
            return cached
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let decoded = UIImage(data: data) else { return nil }
            cache.setObject(decoded, forKey: url as NSURL)
            return decoded
        } catch {
            return nil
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
