import CryptoKit
import ImageIO
import Observation
import PhotosUI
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

    func load(_ id: String) {
        guard !loaded.contains(id) else { return }
        do {
            let data = try Data(contentsOf: file(for: id, extension: "avatar"))
            let record = try PropertyListDecoder().decode(Record.self, from: data)
            let img = record.jpeg.flatMap(UIImage.init(data:))
            images[id] = img
            auraColors[id] = img.map(Self.sampleAuraColor(from:))
            agentRevisions[id] = record.agentRevision
            loaded.insert(id)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            do {
                let img = UIImage(data: try Data(contentsOf: file(for: id, extension: "jpg")))
                images[id] = img
                auraColors[id] = img.map(Self.sampleAuraColor(from:))
                loaded.insert(id)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                loaded.insert(id)
            } catch { }
        } catch {
            // Allow another read if the device is locked or the file is temporarily inaccessible.
        }
    }

    func setPhoto(_ data: Data, for id: String) async throws {
        let bytes = try await Task.detached(priority: .userInitiated) { try Self.avatarJPEG(from: data) }.value
        try Task.checkCancellation()
        load(id)
        try save(Record(jpeg: bytes, agentRevision: agentRevisions[id]), for: id)
    }

    func removePhoto(for id: String) throws {
        load(id)
        try save(Record(jpeg: nil, agentRevision: agentRevisions[id]), for: id)
    }

    func applyProfilePhoto(_ data: Data, revision: UUID, for id: String) async {
        load(id)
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
    private static func sampleAuraColor(from image: UIImage) -> Color {
        guard let cg = image.cgImage else { return ChatTheme.sidebarAccent }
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
            return ChatTheme.sidebarAccent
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
    @Environment(WorkspaceState.self) private var workspace

    // Workspace IDs survive launch and reorder. Swift's hashValue is process-specific.
    // Restrained dark mineral-obsidian tonal pairs so avatars stay architectural and calm.
    private static let mineralPalettes: [(top: Color, bottom: Color, ink: Color)] = [
        (Color(red: 23 / 255, green: 37 / 255, blue: 34 / 255), Color(red: 14 / 255, green: 21 / 255, blue: 20 / 255), Color(red: 130 / 255, green: 232 / 255, blue: 196 / 255)),
        (Color(red: 26 / 255, green: 31 / 255, blue: 40 / 255), Color(red: 15 / 255, green: 18 / 255, blue: 24 / 255), Color(red: 184 / 255, green: 206 / 255, blue: 232 / 255)),
        (Color(red: 33 / 255, green: 29 / 255, blue: 39 / 255), Color(red: 19 / 255, green: 17 / 255, blue: 23 / 255), Color(red: 206 / 255, green: 195 / 255, blue: 226 / 255)),
        (Color(red: 34 / 255, green: 33 / 255, blue: 27 / 255), Color(red: 20 / 255, green: 19 / 255, blue: 16 / 255), Color(red: 222 / 255, green: 210 / 255, blue: 176 / 255)),
        (Color(red: 24 / 255, green: 34 / 255, blue: 38 / 255), Color(red: 14 / 255, green: 20 / 255, blue: 23 / 255), Color(red: 168 / 255, green: 214 / 255, blue: 224 / 255)),
        (Color(red: 36 / 255, green: 28 / 255, blue: 31 / 255), Color(red: 21 / 255, green: 16 / 255, blue: 18 / 255), Color(red: 226 / 255, green: 188 / 255, blue: 196 / 255)),
    ]

    static func mineralPalette(for id: String) -> (top: Color, bottom: Color, ink: Color) {
        let seed = Array(SHA256.hash(data: Data(id.utf8)).prefix(2))
        let index = Int(seed[0]) % mineralPalettes.count
        return mineralPalettes[index]
    }

    private var palette: (top: Color, bottom: Color, ink: Color) {
        Self.mineralPalette(for: agent.id)
    }

    private var gradient: LinearGradient {
        LinearGradient(
            colors: [palette.top, palette.bottom],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var initials: String {
        let words = agent.name.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        return words.prefix(2).map { word in
            String(word.prefix(word.allSatisfy(\.isNumber) ? 2 : 1))
        }.joined().uppercased()
    }

    var body: some View {
        ZStack {
            if let photo = workspace.avatars.image(for: agent.id) {
                Image(uiImage: photo).resizable().scaledToFill()
            } else {
                gradient
                Text(initials)
                    .font(.system(size: size * 0.34, weight: .medium))
                    .tracking(0.3)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .padding(.horizontal, size * 0.14)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.5) }
        .task(id: agent.id) { workspace.avatars.load(agent.id) }
        .accessibilityHidden(true)
    }
}

/// Ethereal smoked-glass orbital sphere used on the Agents tab.
/// Encapsulates the agent's assigned profile picture with a color-matched atmospheric halo
/// and falls back cleanly to a pure luminous mist orb when no custom photo is set.
struct AgentEtherealOrb: View {
    let agent: WorkspaceAgent
    let diameter: CGFloat
    let isWorking: Bool
    let needsAttention: Bool
    let isOffline: Bool
    let isFocused: Bool
    let phase: Double
    var animated: Bool = true

    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var photo: UIImage? {
        workspace.avatars.image(for: agent.id)
    }

    private var baseAura: Color {
        if needsAttention { return ChatTheme.attention }
        if isWorking { return ChatTheme.sidebarAccent }
        if let sampled = workspace.avatars.auraColor(for: agent.id) {
            return sampled
        }
        return AgentAvatar.mineralPalette(for: agent.id).ink
    }

    private var auraStrength: Double {
        if isOffline { return 0.14 }
        if needsAttention || isWorking { return 0.36 }
        if isFocused { return 0.32 }
        return 0.24
    }

    var body: some View {
        Group {
            if animated && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
                    orbContent(t: timeline.date.timeIntervalSinceReferenceDate, animate: true)
                }
            } else {
                orbContent(t: 0, animate: false)
            }
        }
        .task(id: agent.id) { workspace.avatars.load(agent.id) }
        .accessibilityHidden(true)
    }

    private func orbContent(t: Double, animate: Bool) -> some View {
        let breathe = animate ? (1.0 + 0.032 * sin(t * (isWorking ? 2.1 : 1.05) + phase)) : 1.0
        let driftX = animate ? (sin(t * 0.68 + phase) * 2.8) : 0.0
        let driftY = animate ? (cos(t * 0.82 + phase * 0.85) * 3.4) : 0.0
        let auraRadius = diameter * (isFocused ? 1.24 : 1.08)

        return ZStack {
            // 1. Wide feathered atmospheric mist aura radiating into obsidian
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: baseAura.opacity(auraStrength), location: 0.18),
                            .init(color: baseAura.opacity(auraStrength * 0.32), location: 0.56),
                            .init(color: baseAura.opacity(0.0), location: 1.0),
                        ],
                        center: .center,
                        startRadius: diameter * 0.16,
                        endRadius: auraRadius
                    )
                )
                .frame(width: auraRadius * 2, height: auraRadius * 2)
                .scaleEffect(breathe)
                .offset(x: driftX, y: driftY)
                .allowsHitTesting(false)

            // 2. Slow concentric presence ripple for working / needs-attention agents
            if (isWorking || needsAttention) && animate {
                let u = (t * 0.38 + phase * 0.2).truncatingRemainder(dividingBy: 1.0)
                let progress = u < 0 ? u + 1.0 : u
                let ringScale = 1.05 + progress * 0.68
                let ringOpacity = (1.0 - progress) * (1.0 - progress) * 0.44
                Circle()
                    .strokeBorder(baseAura.opacity(ringOpacity), lineWidth: 1.1)
                    .frame(width: diameter, height: diameter)
                    .scaleEffect(ringScale)
                    .offset(x: driftX, y: driftY)
                    .allowsHitTesting(false)
            }

            // 3. Core orb: encapsulated custom photo OR pure ethereal mist sphere
            Group {
                if let photo {
                    Image(uiImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: diameter, height: diameter)
                        .clipShape(Circle())
                        .overlay {
                            // Subtle smoked-glass specular dome over the avatar
                            Circle()
                                .fill(
                                    RadialGradient(
                                        stops: [
                                            .init(color: Color.white.opacity(0.24), location: 0.0),
                                            .init(color: Color.white.opacity(0.03), location: 0.42),
                                            .init(color: Color.black.opacity(0.32), location: 1.0),
                                        ],
                                        center: UnitPoint(x: 0.30, y: 0.24),
                                        startRadius: 1,
                                        endRadius: diameter * 0.68
                                    )
                                )
                        }
                        .overlay {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.65)
                        }
                        .shadow(color: Color.black.opacity(0.65), radius: 14, y: 6)
                } else {
                    etherealMistSphere(t: t)
                        .frame(width: diameter, height: diameter)
                }
            }
            .offset(x: driftX, y: driftY)

            // 4. Delicate luminous ring for the currently focused quick-bar agent
            if isFocused {
                Circle()
                    .strokeBorder(baseAura.opacity(0.36), lineWidth: 0.9)
                    .frame(width: diameter + 8, height: diameter + 8)
                    .offset(x: driftX, y: driftY)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: diameter + 18, height: diameter + 18)
    }

    private func etherealMistSphere(t: Double) -> some View {
        let palette = AgentAvatar.mineralPalette(for: agent.id)
        let tint = (isWorking || needsAttention) ? baseAura : palette.ink
        return ZStack {
            Canvas { context, size in
                let r = min(size.width, size.height) * 0.5
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

                // Deep smoked-glass obsidian sphere body
                let shellGrad = Gradient(stops: [
                    .init(color: tint.opacity(0.20), location: 0.0),
                    .init(color: tint.opacity(0.30), location: 0.62),
                    .init(color: Color.white.opacity(0.14), location: 0.92),
                    .init(color: tint.opacity(0.0), location: 1.0),
                ])
                context.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(shellGrad, center: center, startRadius: r * 0.08, endRadius: r)
                )

                // Drifting volumetric mist lobes clipped inside sphere
                context.clip(to: Path(ellipseIn: rect.insetBy(dx: 0.5, dy: 0.5)))
                context.blendMode = .plusLighter

                let lobes: [(spd: Double, rad: CGFloat, dist: CGFloat, col: Color, alpha: Double)] = [
                    (0.72, 0.76, 0.24, tint, 0.64),
                    (-0.56, 0.58, 0.28, Color.white, 0.30),
                    (1.02, 0.48, 0.18, tint, 0.48),
                ]
                for (k, lb) in lobes.enumerated() {
                    let ang = t * lb.spd + phase + Double(k) * 2.1
                    let ox = center.x + CGFloat(cos(ang)) * r * lb.dist
                    let oy = center.y + CGFloat(sin(ang * 1.18)) * r * lb.dist
                    let lRad = r * lb.rad
                    let lRect = CGRect(x: ox - lRad, y: oy - lRad, width: lRad * 2, height: lRad * 2)
                    let lGrad = Gradient(stops: [
                        .init(color: lb.col.opacity(lb.alpha), location: 0.0),
                        .init(color: tint.opacity(lb.alpha * 0.28), location: 0.55),
                        .init(color: tint.opacity(0.0), location: 1.0),
                    ])
                    context.fill(
                        Path(ellipseIn: lRect),
                        with: .radialGradient(lGrad, center: CGPoint(x: ox, y: oy), startRadius: 0, endRadius: lRad)
                    )
                }
            }
            .clipShape(Circle())
            .overlay {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.20), location: 0.0),
                                .init(color: Color.clear, location: 0.45),
                                .init(color: Color.black.opacity(0.28), location: 1.0),
                            ],
                            center: UnitPoint(x: 0.28, y: 0.22),
                            startRadius: 1,
                            endRadius: diameter * 0.65
                        )
                    )
            }
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(isFocused ? 0.28 : 0.15), lineWidth: 0.7)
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
                            isOffline: false,
                            isFocused: false,
                            phase: 0,
                            animated: false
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
