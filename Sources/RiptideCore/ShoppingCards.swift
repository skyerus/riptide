import Foundation

/// A single product recommendation rendered in Riptide's inline horizontal shopping carousel.
public struct ShoppingCardItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let price: String
    public let merchant: String
    public let summary: String
    public let url: URL
    public let imageURL: URL?
    public let badge: String?
    public let variant: String?
    public let rating: String?

    public init(
        id: String,
        title: String,
        price: String,
        merchant: String,
        summary: String,
        url: URL,
        imageURL: URL? = nil,
        badge: String? = nil,
        variant: String? = nil,
        rating: String? = nil
    ) {
        self.id = id
        self.title = title
        self.price = price
        self.merchant = merchant
        self.summary = summary
        self.url = url
        self.imageURL = imageURL
        self.badge = badge
        self.variant = variant
        self.rating = rating
    }

    /// Clean follow-up message sent when the user taps "Buy" on a card.
    public var checkoutPrompt: String {
        var parts = ["Prepare checkout for \(title) (\(price) at \(merchant)): \(url.absoluteString)"]
        if let variant, !variant.isEmpty {
            parts.append("Variant: \(variant)")
        }
        parts.append("Stop at the final checkout screen and request my purchase approval before placing the order.")
        return parts.joined(separator: "\n")
    }
}

/// Parsed payload of a fenced ```shopping (or ```products) JSON block in assistant markdown.
public struct ShoppingShelf: Equatable, Sendable {
    public let title: String?
    public let items: [ShoppingCardItem]

    public init(title: String? = nil, items: [ShoppingCardItem]) {
        self.title = title
        self.items = items
    }

    private struct RawShelf: Decodable {
        let title: String?
        let items: [RawItem]
    }

    private struct RawItem: Decodable {
        let id: String?
        let title: String
        let price: String
        let merchant: String?
        let summary: String
        let url: String
        let imageURL: String?
        let imageUrl: String?
        let image: String?
        let badge: String?
        let variant: String?
        let rating: String?

        enum CodingKeys: String, CodingKey {
            case id, title, price, merchant, summary, url, badge, variant, rating, image
            case imageURL = "image_url"
            case imageUrl
        }
    }

    public init?(jsonSource: String) {
        let trimmed = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()

        let shelfTitle: String?
        let rawItems: [RawItem]
        if let wrapped = try? decoder.decode(RawShelf.self, from: data) {
            shelfTitle = wrapped.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            rawItems = wrapped.items
        } else if let direct = try? decoder.decode([RawItem].self, from: data) {
            shelfTitle = nil
            rawItems = direct
        } else {
            return nil
        }

        guard !rawItems.isEmpty else { return nil }
        var seen = Set<String>()
        var parsed: [ShoppingCardItem] = []
        for (index, raw) in rawItems.prefix(20).enumerated() {
            guard let title = raw.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  let price = raw.price.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  let summary = raw.summary.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  let url = Self.validWebURL(raw.url, requireHTTPS: false) else {
                continue
            }
            let merchant = raw.merchant?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? Self.displayHost(for: url)
            let rawImage = raw.imageURL ?? raw.imageUrl ?? raw.image
            let imageURL = rawImage.flatMap { Self.validWebURL($0, requireHTTPS: true) }
            let candidateID = raw.id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "\(index)-\(url.absoluteString)"
            let uniqueID = seen.insert(candidateID).inserted ? candidateID : "\(candidateID)-\(index)"
            parsed.append(ShoppingCardItem(
                id: uniqueID,
                title: String(title.prefix(160)),
                price: String(price.prefix(40)),
                merchant: String(merchant.prefix(80)),
                summary: String(summary.prefix(280)),
                url: url,
                imageURL: imageURL,
                badge: raw.badge?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(40)) },
                variant: raw.variant?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(100)) },
                rating: raw.rating?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(32)) }
            ))
        }
        guard !parsed.isEmpty else { return nil }
        self.title = shelfTitle.map { String($0.prefix(120)) }
        self.items = parsed
    }

    private static func validWebURL(_ raw: String, requireHTTPS: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            return nil
        }
        if requireHTTPS {
            return scheme == "https" ? url : nil
        }
        return (scheme == "https" || scheme == "http") ? url : nil
    }

    private static func displayHost(for url: URL) -> String {
        let host = (url.host ?? "Store").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
