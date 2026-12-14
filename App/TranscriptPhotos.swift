import ImageIO
import RiptideCore
import SwiftUI
import UIKit

struct TranscriptPhotoStrip: View {
    let photos: [TranscriptPhoto]
    var photoClient: CodexLiveClient? = nil
    @State private var preview: Preview?

    private struct Preview: Identifiable {
        let id: Int
    }

    var body: some View {
        if !photos.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(photos.indices, id: \.self) { index in
                        let photo = photos[index]
                        Button {
                            preview = Preview(id: index)
                        } label: {
                            TranscriptPhotoImage(photo: photo, client: photoClient, thumbnail: true)
                                .frame(width: 86, height: 78)
                                .background(ChatTheme.raised, in: .rect(cornerRadius: 11))
                                .clipShape(.rect(cornerRadius: 11))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open photo \(index + 1) of \(photos.count), \(photo.name)")
                        .accessibilityIdentifier("sent-photo-\(index)")
                    }
                }
            }
            .defaultScrollAnchor(.trailing, for: .alignment)
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("sent-photos")
            .sheet(item: $preview) { selected in
                TranscriptPhotoPreview(photos: photos, client: photoClient, selection: selected.id)
            }
        }
    }
}

private struct TranscriptPhotoPreview: View {
    let photos: [TranscriptPhoto]
    let client: CodexLiveClient?
    @State var selection: Int
    var loadedImage: UIImage? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(photos.indices, id: \.self) { index in
                    Group {
                        if let loadedImage {
                            Image(uiImage: loadedImage).resizable().scaledToFit()
                                .accessibilityLabel(photos[index].name)
                                .accessibilityIdentifier("generated-image-preview")
                        } else {
                            TranscriptPhotoImage(photo: photos[index], client: client, thumbnail: false)
                        }
                    }
                        .padding(.horizontal, 12)
                        .padding(.bottom, photos.count > 1 ? 40 : 0)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: photos.count > 1 ? .always : .never))
            .background(.black)
            .preferredColorScheme(.dark)
            .navigationTitle(photos[selection].name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .accessibilityIdentifier("sent-photo-preview")
        }
    }
}

private struct TranscriptPhotoImage: View {
    let photo: TranscriptPhoto
    let client: CodexLiveClient?
    let thumbnail: Bool
    @State private var image: UIImage?
    @State private var loading = true
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let image {
                if thumbnail {
                    Image(uiImage: image).resizable().scaledToFill().accessibilityHidden(true)
                        .transition(.opacity)
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel(photo.name)
                        .accessibilityIdentifier("sent-photo-preview-image")
                        .transition(.opacity)
                }
            } else if loading {
                if thumbnail {
                    SkeletonImage(cornerRadius: 11, symbol: "photo", symbolSize: 16, showBorder: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("sent-photo-skeleton")
                } else {
                    SkeletonImage(cornerRadius: 18, style: .dark, symbol: "photo", symbolSize: 28)
                        .aspectRatio(4 / 3, contentMode: .fit)
                        .frame(maxWidth: 420)
                        .accessibilityLabel("Loading photo")
                        .accessibilityIdentifier("sent-photo-preview-skeleton")
                }
            } else if thumbnail {
                Image(systemName: "photo").foregroundStyle(ChatTheme.muted)
                    .accessibilityHidden(true)
            } else {
                ContentUnavailableView("Photo unavailable", systemImage: "photo")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: image != nil)
        .task(id: photo.source) {
            let maxPixelSize = thumbnail ? Int(86 * displayScale) : 0
            let cacheKey = TranscriptPhotoDecodeCache.key(for: photo.source, maxPixelSize: maxPixelSize)
            if let cacheKey, let cached = TranscriptPhotoDecodeCache.get(cacheKey) {
                image = cached
                loading = false
                return
            }
            loading = true
            image = nil
            let data: Data? = switch photo.source {
            case .data(let bytes): bytes
            case .codexPath(let path): try? await client?.readTranscriptPhoto(at: path)
            case .codexGeneratedPath(let path): try? await client?.readGeneratedImage(at: path)
            case .agentImage, .unavailable: nil
            }
            if let data, !Task.isCancelled {
                let decoded = await Task.detached(priority: .userInitiated) {
                    if maxPixelSize > 0 {
                        let options = [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                        ] as CFDictionary
                        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil as UIImage? }
                        return UIImage(cgImage: thumb)
                    } else {
                        return UIImage(data: data)
                    }
                }.value
                if !Task.isCancelled {
                    if let decoded, let cacheKey {
                        TranscriptPhotoDecodeCache.set(decoded, for: cacheKey)
                    }
                    image = decoded
                }
            }
            if !Task.isCancelled { loading = false }
        }
    }
}

struct TranscriptAssistantMessage: View {
    let text: String
    let photos: [TranscriptPhoto]
    let streaming: Bool
    var photoClient: CodexLiveClient?
    var imageLoader: ((UUID) async throws -> Data)?
    var openLink: ((URL) -> Void)?
    var requestBuy: ((ShoppingCardItem) -> Void)?
    var purchaseApprovalModel: AgentChatModel?
    var onPurchaseApproved: ((PurchaseMandate) -> Void)?
    var onSignetConnected: ((SignetOAuthCompletion) -> Void)?
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)?
    var onOpenBrowser: ((ActionCard) -> Void)?
    var onOpenJobs: ((String?) -> Void)?
    var demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)?
    var timestamp: Date?
    var citationSource: AssistantCitationSource? = nil
    var onCite: ((AssistantCitation) -> Void)? = nil
    var highlightedCitation: AssistantCitation? = nil
    var allowsCopy = true
    var onLinkedReply: (() -> Void)? = nil
    var linkedReplyIdentifier: String? = nil

    var body: some View {
        let copyableText = (streaming || !allowsCopy) ? "" : AssistantMessageCopyText.copyableText(from: text)
        let showsActions = !streaming && (!copyableText.isEmpty || onLinkedReply != nil)
        VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 10) {
                if !text.isEmpty {
                    ChatMarkdown(
                        source: text,
                        streaming: streaming,
                        openLink: openLink,
                        requestBuy: requestBuy,
                        purchaseApprovalModel: purchaseApprovalModel,
                        onPurchaseApproved: onPurchaseApproved,
                        onSignetConnected: onSignetConnected,
                        actionCardResolutions: actionCardResolutions,
                        onActionCardSubmit: onActionCardSubmit,
                        onOpenBrowser: onOpenBrowser,
                        onOpenJobs: onOpenJobs,
                        demoMediaLoader: demoMediaLoader,
                        citationSource: citationSource,
                        onCite: onCite,
                        highlightedCitation: highlightedCitation
                    )
                }
                ForEach(photos.indices, id: \.self) { index in
                    AssistantPhoto(photo: photos[index], client: photoClient, imageLoader: imageLoader)
                        .id(photos[index].source)
                }
            }
            if showsActions {
                HStack(spacing: 4) {
                    if !copyableText.isEmpty {
                        AssistantMessageCopyButton(text: copyableText)
                    }
                    if let onLinkedReply {
                        Button(action: onLinkedReply) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                                .frame(minWidth: 32, minHeight: 28, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Ask in linked chat")
                        .accessibilityIdentifier(linkedReplyIdentifier ?? "codex-ask-in-linked-chat")
                    }
                }
            }
        }
        .transcriptTimestamp(timestamp)
    }
}

struct AssistantMessageCopyButton: View {
    let text: String
    var accessibilityIdentifier = "copy-assistant-message"
    @State private var copied = false
    @State private var copyTrigger = 0
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            copyTrigger += 1
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.8))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    copied = false
                }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundStyle(copied ? ChatTheme.accent : ChatTheme.muted)
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: 32, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.success, trigger: copyTrigger)
        .accessibilityLabel(copied ? "Copied message" : "Copy message")
        .accessibilityIdentifier(accessibilityIdentifier)
        .onChange(of: text) { _, _ in
            resetTask?.cancel()
            copied = false
        }
        .onDisappear {
            resetTask?.cancel()
        }
    }
}

private struct AssistantPhoto: View {
    let photo: TranscriptPhoto
    let client: CodexLiveClient?
    let imageLoader: ((UUID) async throws -> Data)?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var loading = true
    @State private var showingPreview = false
    @State private var retry = 0

    private struct Load: Equatable {
        let available: Bool
        let retry: Int
    }

    var body: some View {
        Group {
            if let image {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                Button {
                    showingPreview = true
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(shape)
                        .contentShape(shape)
                        .accessibilityHidden(true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Enlarge \(photo.name.lowercased())")
                .accessibilityIdentifier("generated-image")
                .frame(maxHeight: 340, alignment: .leading)
                .transition(.opacity)
                .sheet(isPresented: $showingPreview) {
                    TranscriptPhotoPreview(photos: [photo], client: client, selection: 0, loadedImage: image)
                        .presentationDetents([.large])
                }
            } else if loading {
                SkeletonImage(cornerRadius: 18, symbol: "photo", symbolSize: 26)
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 280, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading image")
                    .accessibilityIdentifier("assistant-photo-skeleton")
            } else if case .unavailable = photo.source {
                Label("Image unavailable", systemImage: "photo")
                    .foregroundStyle(.secondary)
            } else {
                Button("Retry loading image", systemImage: "arrow.clockwise") { retry += 1 }
                    .font(.footnote)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: image != nil)
        .task(id: Load(available: canLoad, retry: retry)) {
            guard image == nil, canLoad else { return }
            let maxPixelSize = min(1536, max(720, Int(ceil(340 * displayScale * 1.5))))
            let cacheKey = TranscriptPhotoDecodeCache.key(for: photo.source, maxPixelSize: maxPixelSize)
            if let cacheKey, let cached = TranscriptPhotoDecodeCache.get(cacheKey) {
                image = cached
                loading = false
                return
            }
            loading = true
            let data: Data? = switch photo.source {
            case .data(let bytes): bytes
            case .codexPath(let path): try? await client?.readTranscriptPhoto(at: path)
            case .codexGeneratedPath(let path): try? await client?.readGeneratedImage(at: path)
            case .agentImage(let id): try? await imageLoader?(id)
            case .unavailable: nil
            }
            guard !Task.isCancelled else { return }
            if let data {
                let decoded = await Task.detached(priority: .userInitiated) {
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                    let options = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                    ] as CFDictionary
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
                }.value
                guard !Task.isCancelled else { return }
                let uiImage = decoded.map { UIImage(cgImage: $0) }
                if let uiImage, let cacheKey {
                    TranscriptPhotoDecodeCache.set(uiImage, for: cacheKey)
                }
                image = uiImage
            }
            loading = false
        }
    }

    private var canLoad: Bool {
        switch photo.source {
        case .agentImage: imageLoader != nil
        case .codexPath, .codexGeneratedPath: client != nil
        case .data, .unavailable: true
        }
    }
}

@MainActor
private enum TranscriptPhotoDecodeCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    static func key(for source: TranscriptPhoto.Source, maxPixelSize: Int) -> NSString? {
        switch source {
        case .agentImage(let id):
            return "agent|\(id.uuidString)|\(maxPixelSize)" as NSString
        case .codexPath(let path):
            return "codex|\(path)|\(maxPixelSize)" as NSString
        case .codexGeneratedPath(let path):
            return "codex-gen|\(path)|\(maxPixelSize)" as NSString
        case .data(let bytes):
            var hasher = Hasher()
            hasher.combine(bytes.count)
            hasher.combine(bytes.prefix(64))
            hasher.combine(bytes.suffix(64))
            return "data|\(bytes.count)|\(hasher.finalize())|\(maxPixelSize)" as NSString
        case .unavailable:
            return nil
        }
    }

    static func get(_ key: NSString) -> UIImage? {
        cache.object(forKey: key)
    }

    static func set(_ image: UIImage, for key: NSString) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key, cost: max(1, cost))
    }
}
