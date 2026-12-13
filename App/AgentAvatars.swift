import CryptoKit
import ImageIO
import Observation
import PhotosUI
import RiptideCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor @Observable
final class AgentAvatarStore {
    private struct Record: Codable {
        let jpeg: Data?
        let agentRevision: UUID?
    }

    private let directory: URL
    @ObservationIgnored private var loaded = Set<String>()
    @ObservationIgnored private var agentRevisions: [String: UUID] = [:]
    private var images: [String: UIImage] = [:]
    private var auraColors: [String: Color] = [:]

    init(namespace: UUID?) {
        let folder = URL.applicationSupportDirectory.appending(path: "RiptideAgentAvatars", directoryHint: .isDirectory)
        directory = namespace.map { folder.appending(path: $0.uuidString, directoryHint: .isDirectory) } ?? folder
    }

    func image(for id: String) -> UIImage? { images[id] }

    func auraColor(for id: String) -> Color? {
        if let cached = auraColors[id] { return cached }
        guard let image = images[id] else { return nil }
        let sampled = Self.sampleAuraColor(from: image)
        auraColors[id] = sampled
        return sampled
    }

    @ObservationIgnored private var loadingIDs: Set<String> = []

    func load(_ id: String) {
        guard !loaded.contains(id), !loadingIDs.contains(id) else { return }
        loadingIDs.insert(id)
        let avatarURL = file(for: id, extension: "avatar")
        let legacyURL = file(for: id, extension: "jpg")
        Task.detached(priority: .userInitiated) {
            let result = Self.readStoredAvatar(avatarURL: avatarURL, legacyURL: legacyURL)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loadingIDs.remove(id)
                guard !self.loaded.contains(id) else { return }
                switch result {
                case .loaded(let image, let aura, let revision):
                    self.images[id] = image
                    self.auraColors[id] = aura
                    self.agentRevisions[id] = revision
                    self.loaded.insert(id)
                case .missing:
                    self.loaded.insert(id)
                case .retryableError:
                    break
                }
            }
        }
    }

    private func loadSynchronouslyIfNeeded(_ id: String) {
        guard !loaded.contains(id) else { return }
        switch Self.readStoredAvatar(avatarURL: file(for: id, extension: "avatar"),
                                     legacyURL: file(for: id, extension: "jpg")) {
        case .loaded(let image, let aura, let revision):
            images[id] = image
            auraColors[id] = aura
            agentRevisions[id] = revision
            loaded.insert(id)
        case .missing:
            loaded.insert(id)
        case .retryableError:
            break
        }
    }

    private enum LoadResult: Sendable {
        case loaded(UIImage?, Color?, UUID?)
        case missing
        case retryableError
    }

    nonisolated private static func readStoredAvatar(avatarURL: URL, legacyURL: URL) -> LoadResult {
        do {
            let data = try Data(contentsOf: avatarURL)
            let record = try PropertyListDecoder().decode(Record.self, from: data)
            let img = record.jpeg.flatMap(UIImage.init(data:))
            let aura = img.map(Self.sampleAuraColor(from:))
            return .loaded(img, aura, record.agentRevision)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            do {
                let img = UIImage(data: try Data(contentsOf: legacyURL))
                let aura = img.map(Self.sampleAuraColor(from:))
                return .loaded(img, aura, nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return .missing
            } catch {
                return .retryableError
            }
        } catch {
            return .retryableError
        }
    }

    func setPhoto(_ data: Data, for id: String) async throws {
        let bytes = try await Task.detached(priority: .userInitiated) { try Self.avatarJPEG(from: data) }.value
        try Task.checkCancellation()
        loadSynchronouslyIfNeeded(id)
        try save(Record(jpeg: bytes, agentRevision: agentRevisions[id]), for: id)
    }

    func removePhoto(for id: String) throws {
        loadSynchronouslyIfNeeded(id)
        try save(Record(jpeg: nil, agentRevision: agentRevisions[id]), for: id)
    }

    func applyProfilePhoto(_ data: Data, revision: UUID, for id: String) async {
        loadSynchronouslyIfNeeded(id)
        guard agentRevisions[id] != revision else { return }
        do {
            let bytes = try await Task.detached(priority: .utility) {
                try Self.avatarJPEG(from: data, maxSourceEdge: 512)
            }.value
            try Task.checkCancellation()
            guard agentRevisions[id] != revision else { return }
            try save(Record(jpeg: bytes, agentRevision: revision), for: id)
        } catch { }
    }

    private func save(_ record: Record, for id: String) throws {
        let image = record.jpeg.flatMap(UIImage.init(data:))
        guard record.jpeg == nil || image != nil else { throw AvatarPhotoError.unreadable }
        let data = try PropertyListEncoder().encode(record)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file(for: id, extension: "avatar"), options: [.atomic, .completeFileProtection])
        try? FileManager.default.removeItem(at: file(for: id, extension: "jpg"))
        loaded.insert(id)
        agentRevisions[id] = record.agentRevision
        images[id] = image
        auraColors[id] = image.map(Self.sampleAuraColor(from:))
    }

    /// Extracts a restrained, obsidian-compatible dominant hue from an agent's profile photo
    /// so its floating orb halo harmonizes naturally with the image.
    nonisolated private static func sampleAuraColor(from image: UIImage) -> Color {
        guard let cg = image.cgImage else { return Color(red: 0.22, green: 0.94, blue: 0.70) }
        let dim = 8
        var pixels = [UInt8](repeating: 0, count: dim * dim * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Color(red: 0.22, green: 0.94, blue: 0.70)
        }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        var bestR: CGFloat = 0.22, bestG: CGFloat = 0.94, bestB: CGFloat = 0.70
        var sumR: CGFloat = 0, sumG: CGFloat = 0, sumB: CGFloat = 0, sumWeight: CGFloat = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = CGFloat(pixels[i + 3]) / 255.0
            guard a > 0.25 else { continue }
            let r = CGFloat(pixels[i]) / 255.0
            let g = CGFloat(pixels[i + 1]) / 255.0
            let b = CGFloat(pixels[i + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            guard luma > 0.09 else { continue }
            let sat = maxC > 0 ? (maxC - minC) / maxC : 0
            let weight = (0.25 + sat * 1.6) * (0.4 + luma * 0.6) * a
            sumR += r * weight
            sumG += g * weight
            sumB += b * weight
            sumWeight += weight
        }

        if sumWeight > 0.01 {
            bestR = sumR / sumWeight
            bestG = sumG / sumWeight
            bestB = sumB / sumWeight
        }

        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, al: CGFloat = 1
        UIColor(red: bestR, green: bestG, blue: bestB, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &al)
        // Lift luminance softly so dark avatars still cast a crisp, tasteful ethereal halo
        let tunedS = min(max(s, 0.14), 0.72)
        let tunedV = min(max(v * 1.25, 0.74), 0.96)
        return Color(UIColor(hue: h, saturation: tunedS, brightness: tunedV, alpha: 1))
    }

    private func file(for id: String, extension pathExtension: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: key).appendingPathExtension(pathExtension)
    }

    nonisolated private static func avatarJPEG(from data: Data, maxSourceEdge: Int? = nil) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw AvatarPhotoError.unreadable }
        if let maxSourceEdge {
            guard CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...maxSourceEdge).contains(width), (1...maxSourceEdge).contains(height) else {
                throw AvatarPhotoError.unreadable
            }
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw AvatarPhotoError.unreadable
        }
        let edge = min(image.width, image.height)
        let bounds = CGRect(x: (image.width - edge) / 2, y: (image.height - edge) / 2, width: edge, height: edge)
        let bytes = NSMutableData()
        guard let crop = image.cropping(to: bounds),
              let target = CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AvatarPhotoError.unreadable
        }
        CGImageDestinationAddImage(target, crop, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw AvatarPhotoError.unreadable }
        return bytes as Data
    }
}

private enum AvatarPhotoError: Error { case unreadable }

struct AgentAvatar: View {
    let agent: WorkspaceAgent
    let size: CGFloat
    var working = false
    @Environment(AgentAvatarStore.self) private var avatars

    var body: some View {
        let photo = avatars.image(for: agent.id)
        MoonpoolPearl(id: agent.id, photo: photo, working: working)
            .frame(width: size, height: size)
            .overlay { Circle().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.5) }
            .background {
                if photo != nil {
                    let tint = Color(moonpool: MoonpoolIdentity(agent.id).tint)
                    Circle()
                        .fill(RadialGradient(
                            colors: [tint.opacity(0.42), tint.opacity(0.14), .clear],
                            center: .center,
                            startRadius: size * 0.22,
                            endRadius: size * 0.68
                        ))
                        .frame(width: size * 1.36, height: size * 1.36)
                        .allowsHitTesting(false)
                }
            }
            .task(id: agent.id) { avatars.load(agent.id) }
            .accessibilityHidden(true)
    }
}

struct AgentEtherealOrb: View {
    let agent: WorkspaceAgent
    let diameter: CGFloat
    let isWorking: Bool
    let needsAttention: Bool
    var hasReplyWaiting: Bool = false
    let isOffline: Bool

    @Environment(WorkspaceState.self) private var workspace

    var body: some View {
        let glow = needsAttention ? ChatTheme.attention : workspace.avatars.auraColor(for: agent.id) ?? ChatTheme.sidebarAccent
        AgentAvatar(agent: agent, size: diameter, working: isWorking)
            .opacity(isOffline ? 0.55 : 1)
            .background {
                if needsAttention || hasReplyWaiting || isWorking {
                    Circle()
                        .fill(RadialGradient(
                            colors: [glow.opacity(0.46), glow.opacity(0.16), .clear],
                            center: .center,
                            startRadius: diameter * 0.2,
                            endRadius: diameter * 0.85
                        ))
                        .frame(width: diameter * 1.7, height: diameter * 1.7)
                        .allowsHitTesting(false)
                        .phaseAnimator(MoonpoolClock.shared.motion ? [false, true] : [false]) { view, pulse in
                            view.scaleEffect(pulse ? 1.15 : 0.96)
                        } animation: { _ in .easeInOut(duration: 1.6) }
                }
            }
    }
}

struct AgentAvatarEditor: View {
    let agent: WorkspaceAgent
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var showingPhotoPicker = false
    @State private var selection: NSItemProvider?
    @State private var loading = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 12) {
                        AgentEtherealOrb(
                            agent: agent,
                            diameter: 86,
                            isWorking: false,
                            needsAttention: false,
                            isOffline: false
                        )
                        Text(agent.name)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                    }
                    VStack(spacing: 0) {
                        Button {
                            showingPhotoPicker = true
                        } label: {
                            AgentAvatarPhotoAction(title: hasPhoto ? "Change photo" : "Choose photo", symbol: "photo.on.rectangle")
                        }
                        .accessibilityIdentifier("choose-agent-photo")
                        if hasPhoto {
                            Divider().overlay(ChatTheme.sidebarDivider)
                                .padding(.leading, WorkspaceRow.textInset + 14)
                            Button {
                                do {
                                    try workspace.avatars.removePhoto(for: agent.id)
                                    issue = nil
                                } catch {
                                    issue = "Couldn’t remove this photo. Try again."
                                }
                            } label: {
                                AgentAvatarPhotoAction(title: "Use default avatar", symbol: "person.crop.circle")
                            }
                            .accessibilityIdentifier("reset-agent-photo")
                        }
                    }
                    .buttonStyle(.plain)
                    .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                    .opacity(loading ? 0.55 : 1)
                    .disabled(loading)
                    if loading { ProgressView("Saving photo…").font(.footnote) }
                    if let issue { Text(issue).font(.footnote).foregroundStyle(ChatTheme.warning) }
                }
                .frame(maxWidth: 360)
                .padding(.horizontal, ChatTheme.gutter)
                .padding(.vertical, 22)
                .frame(maxWidth: .infinity)
            }
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("Profile photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(loading)
                }
            }
        }
        .interactiveDismissDisabled(loading)
        .presentationDetents([.medium, .large])
        .sheet(isPresented: $showingPhotoPicker) {
            AgentPhotoPicker { provider in
                showingPhotoPicker = false
                selection = provider
            }
        }
        .task(id: selection) {
            guard let selection else { return }
            loading = true
            issue = nil
            defer {
                loading = false
                self.selection = nil
            }
            do {
                guard let type = selection.registeredContentTypes.first(where: { $0.conforms(to: .image) }) else {
                    throw AvatarPhotoError.unreadable
                }
                let data: Data = try await withCheckedThrowingContinuation { continuation in
                    selection.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                        if let data { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: error ?? AvatarPhotoError.unreadable) }
                    }
                }
                try Task.checkCancellation()
                guard workspace.agent(agent.id) != nil else { return }
                try await workspace.avatars.setPhoto(data, for: agent.id)
            } catch is CancellationError {
                return
            } catch {
                issue = "Couldn’t use this photo. Choose another image or try again."
            }
        }
    }

    private var hasPhoto: Bool { workspace.avatars.image(for: agent.id) != nil }
}

private struct AgentPhotoPicker: UIViewControllerRepresentable {
    let finish: (NSItemProvider?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let finish: (NSItemProvider?) -> Void

        init(finish: @escaping (NSItemProvider?) -> Void) { self.finish = finish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            finish(results.first?.itemProvider)
        }
    }
}

private struct AgentAvatarPhotoAction: View {
    let title: String
    let symbol: String

    var body: some View {
        WorkspaceRow(title: title, subtitle: "", symbol: symbol, color: ChatTheme.muted)
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
    }
}
