import MetalKit
import RiptideCore
import SwiftUI

/// The same refracting volume is rendered at three scales. Positions are in the
/// scene's 390-point design space, never pixels or device-specific safe areas.
struct MoonpoolScene: View {
    enum Layout {
        case inbox, call, conversation, preview

        var geometry: SIMD4<Float> {
            switch self {
            case .inbox: [251, 41.5, 195, 170]
            case .call: [446, 92, 195, 301]
            // The chat avatar sits inside the native navigation title, above the water.
            case .conversation: [128, 24, 195, -100]
            case .preview: [177, 42, 195, 99]
            }
        }
        var height: CGFloat {
            switch self {
            case .inbox: 343
            case .call: 607
            case .conversation: 212
            case .preview: 254
            }
        }
    }

    var layout: Layout
    var agentID: String?
    var working = false
    var speech: Float = 0
    var visible = true
    @Environment(AgentAvatarStore.self) private var avatars
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let lighting = ChatTheme.light
        let clock = MoonpoolClock.shared
        let motion = clock.motion && !reduceMotion
        let lowPower = clock.lowPower
        // Conversation backgrounds draw only sky and water behind the title.
        let portraitID = layout == .conversation ? nil : agentID
        let photo = portraitID.flatMap { avatars.image(for: $0) }
        let configuration = SceneConfiguration(
            layout: layout, light: lighting, identity: agentID.map(MoonpoolIdentity.init),
            photo: photo, working: working, speech: speech, motion: motion,
            lowPower: lowPower, running: visible && appeared && phase == .active
        )
        ZStack {
            if let renderer = MoonpoolRendererLoader.shared.renderer {
                MetalScene(renderer: renderer, configuration: configuration)
            } else {
                fallback(lighting, photo: photo)
            }
            LinearGradient(stops: [
                .init(color: ChatTheme.veil.opacity(layout == .conversation ? 0.7 : (lighting.isLight ? 0.35 : 0.58)), location: 0),
                .init(color: .clear, location: layout == .conversation ? 0.72 : 0.41),
                .init(color: .clear, location: layout == .conversation ? 0.73 : 0.76),
                .init(color: Color(moonpool: lighting.ground), location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
        }
        .clipped()
        .accessibilityHidden(true)
        .task(id: portraitID) {
            if let portraitID { avatars.load(portraitID) }
        }
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
    }

    private func fallback(_ light: MoonpoolLight, photo: UIImage?) -> some View {
        let g = layout.geometry
        return GeometryReader { proxy in
            let y = proxy.size.height / layout.height
            let diameter = min(y, proxy.size.width / 390) * CGFloat(g.y * 2)
            let horizon = y * CGFloat(g.x)
            ZStack(alignment: .top) {
                Color(moonpool: light.ground)
                LinearGradient(colors: [ChatTheme.veil, ChatTheme.sidebarAccent.opacity(0.42)],
                               startPoint: .top, endPoint: .bottom).frame(height: horizon)
                MoonpoolPearl(id: agentID, photo: photo, working: working)
                    .frame(width: diameter, height: diameter)
                    .shadow(color: ChatTheme.sidebarAccent.opacity(0.5), radius: 18)
                    .position(x: CGFloat(g.z) * proxy.size.width / 390, y: CGFloat(g.w) * y)
            }
        }
    }
}

private extension MoonpoolIdentity {
    var shape: SIMD4<Float> { [Float(pattern.rawValue), tilt, variation, phase] }

    func pearl(diameter: CGFloat, elapsed: Float, hasPortrait: Bool, activity: Double) -> Shader {
        ShaderLibrary.moonpoolPearl(
            .float(diameter), .float4(tint.x, tint.y, tint.z, 1),
            .float4(accent.x, accent.y, accent.z, 1), .float4(shape.x, shape.y, shape.z, shape.w),
            .float(elapsed * 0.64 * speed + phase), .float(hasPortrait ? 1 : 0), .float(activity)
        )
    }
}

/// The small avatars sample the same light field as the full scene, with one
/// slice instead of a 3D ray per pixel. No per-row Metal view or texture set.
struct MoonpoolPearl: View {
    let id: String?
    var photo: UIImage?
    var working = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    private static let epoch = Date()
    private static let hasMetalDevice = MTLCreateSystemDefaultDevice() != nil

    var body: some View {
        let identity = id.map(MoonpoolIdentity.init)
        if let identity, Self.hasMetalDevice {
            let clock = MoonpoolClock.shared
            let animate = working && appeared && clock.motion && !reduceMotion && phase == .active && !clock.lowPower
            GeometryReader { proxy in
                if animate {
                    TimelineView(.animation(minimumInterval: 1 / 60, paused: false)) { context in
                        let elapsed = Float(context.date.timeIntervalSince(Self.epoch))
                        PearlSurface(identity: identity, photo: photo, diameter: proxy.size.width,
                                     elapsed: elapsed, activity: 1)
                    }
                } else {
                    PearlSurface(identity: identity, photo: photo, diameter: proxy.size.width,
                                 elapsed: 0, activity: working ? 1 : 0)
                }
            }
            .onAppear { appeared = true }
            .onDisappear { appeared = false }
        } else {
            GeometryReader { proxy in
                Circle().fill(RadialGradient(
                    colors: [.white, Color(moonpool: identity?.tint ?? [0.22, 0.92, 0.98]),
                             Color(moonpool: identity?.accent ?? [0.51, 0.43, 1]), .black],
                    center: UnitPoint(x: 0.38, y: 0.34), startRadius: 0,
                    endRadius: proxy.size.width * 0.82
                ))
                .overlay {
                    if let photo {
                        Image(uiImage: photo).resizable()
                            .mask(RadialGradient(colors: [.black, .clear], center: .center,
                                                 startRadius: proxy.size.width * 0.27,
                                                 endRadius: proxy.size.width * 0.49))
                            .opacity(working ? 0.5 : 1)
                    }
                }
            }
        }
    }
}

/// SwiftUI supplies the square avatar pixels directly to the colour shader.
/// Interpolate activity independently of the moving strands.
private struct PearlSurface: View, Animatable {
    let identity: MoonpoolIdentity
    let photo: UIImage?
    let diameter: CGFloat
    let elapsed: Float
    nonisolated var activity: Double

    nonisolated var animatableData: Double {
        get { activity }
        set { activity = newValue }
    }

    var body: some View {
        Group {
            if let photo {
                Image(uiImage: photo).resizable()
            } else {
                Color.white
            }
        }
        .colorEffect(identity.pearl(diameter: diameter, elapsed: elapsed, hasPortrait: photo != nil, activity: activity))
        .clipShape(Circle())
    }
}

private struct SceneConfiguration {
    let layout: MoonpoolScene.Layout
    let light: MoonpoolLight
    let identity: MoonpoolIdentity?
    let photo: UIImage?
    let working: Bool
    let speech: Float
    let motion: Bool
    let lowPower: Bool
    let running: Bool
}

private struct MoonpoolUniforms {
    var weights, floor, geometry, animation, touch, color, viewport, shape, accent: SIMD4<Float>
}

@MainActor
@Observable
private final class MoonpoolRendererLoader {
    static let shared = MoonpoolRendererLoader()
    private(set) var renderer: MoonpoolRenderer?
    @ObservationIgnored private var started = false

    private init() {
        startIfNeeded()
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        Task.detached(priority: .userInitiated) {
            let built = MoonpoolRenderer.make()
            await MainActor.run {
                self.renderer = built
            }
        }
    }
}

private final class MoonpoolRenderer: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let textures: [MTLTexture]
    private let portraitCacheLock = NSLock()
    private var portraitCache: [ObjectIdentifier: MTLTexture] = [:]

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, textures: [MTLTexture]) {
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.textures = textures
    }

    static func make() -> MoonpoolRenderer? {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let library = gpu.makeDefaultLibrary() else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "moonpoolVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "moonpoolFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let state = try? gpu.makeRenderPipelineState(descriptor: descriptor) else { return nil }

        let loader = MTKTextureLoader(device: gpu)
        var maps: [MTLTexture] = []
        maps.reserveCapacity(4)
        for name in ["sky", "dawn", "day", "sunset"] {
            guard let url = Bundle.main.url(forResource: "moonpool-\(name)", withExtension: "webp"),
                  let image = UIImage(contentsOfFile: url.path)?.cgImage,
                  let texture = try? loader.newTexture(cgImage: image, options: [.SRGB: false]) else { return nil }
            maps.append(texture)
        }
        let noise = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 256,
                                                            height: 256, mipmapped: false)
        guard let field = gpu.makeTexture(descriptor: noise) else { return nil }
        var seed: UInt32 = 29338
        var bytes = [UInt8](repeating: 0, count: 256 * 256 * 4)
        for idx in bytes.indices {
            seed = seed &* 1664525 &+ 1013904223
            bytes[idx] = UInt8(seed >> 24)
        }
        field.replace(region: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0, withBytes: bytes, bytesPerRow: 1024)
        return MoonpoolRenderer(device: gpu, queue: queue, pipeline: state, textures: maps + [field])
    }

    func portraitTexture(for photo: UIImage) -> MTLTexture? {
        let key = ObjectIdentifier(photo)
        portraitCacheLock.lock()
        if let cached = portraitCache[key] {
            portraitCacheLock.unlock()
            return cached
        }
        portraitCacheLock.unlock()
        guard let cg = photo.cgImage,
              let texture = try? MTKTextureLoader(device: device).newTexture(cgImage: cg, options: [.SRGB: false]) else {
            return nil
        }
        portraitCacheLock.lock()
        if portraitCache.count > 32 { portraitCache.removeAll(keepingCapacity: true) }
        portraitCache[key] = texture
        portraitCacheLock.unlock()
        return texture
    }

    @MainActor
    func render(_ uniforms: inout MoonpoolUniforms, portrait: MTLTexture?, in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MoonpoolUniforms>.stride, index: 0)
        for (i, texture) in textures.enumerated() { encoder.setFragmentTexture(texture, index: i) }
        // Metal requires a bound resource even when the portrait branch is off.
        encoder.setFragmentTexture(portrait ?? textures[0], index: textures.count)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }
}

private struct MetalScene: UIViewRepresentable {
    let renderer: MoonpoolRenderer
    let configuration: SceneConfiguration

    func makeUIView(context: Context) -> PoolView { PoolView(renderer: renderer, configuration: configuration) }
    func updateUIView(_ view: PoolView, context: Context) {
        view.configuration = configuration
        view.refresh()
    }
    static func dismantleUIView(_ view: PoolView, coordinator: ()) { view.isPaused = true }
}

private final class PoolView: MTKView {
    private let renderer: MoonpoolRenderer
    private var portrait: MTLTexture?
    var configuration: SceneConfiguration {
        didSet {
            if oldValue.photo !== configuration.photo { updatePortrait() }
        }
    }
    private var last: CFTimeInterval = 0
    private var elapsed: Float = 0
    private var flow: Float = 0
    private var thinking: Float = 0
    private var amplitude: Float = 0
    private var drag = SIMD2<Float>.zero
    private var finger: SIMD2<Float>?
    private var hit = SIMD4<Float>(0, 0, 10, 0)

    init(renderer: MoonpoolRenderer, configuration: SceneConfiguration) {
        self.renderer = renderer
        self.configuration = configuration
        super.init(frame: .zero, device: renderer.device)
        autoResizeDrawable = false
        isPaused = true
        isAccessibilityElement = false
        colorPixelFormat = .bgra8Unorm
        updatePortrait()
    }

    // Keep the texture cached per photo across scenes to avoid repeated GPU uploads.
    private func updatePortrait() {
        portrait = configuration.photo.flatMap { renderer.portraitTexture(for: $0) }
    }

    required init(coder: NSCoder) { fatalError("PoolView is created in SwiftUI") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let maxWidth: CGFloat = configuration.layout == .conversation ? 600 : 860
        let scale = min(2, maxWidth / bounds.width)
        let target = CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        if target != drawableSize { drawableSize = target }
        refresh()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
    }

    func refresh() {
        let active = window != nil && configuration.running
        preferredFramesPerSecond = (configuration.lowPower || ProcessInfo.processInfo.isLowPowerModeEnabled) ? 30 : 60
        isPaused = !active || !configuration.motion
        if active && isPaused && bounds.width > 0 { draw() }
    }

    override func draw(_ rect: CGRect) {
        guard configuration.running, window != nil, drawableSize.width > 0, drawableSize.height > 0 else { return }
        let now = CACurrentMediaTime()
        let dt = configuration.motion ? Float(min(0.1, now - last)) : 0
        last = now
        elapsed += dt
        let easing: Float = configuration.motion ? 1 - exp(-dt * 7) : 1
        thinking += ((configuration.working ? 1 : 0) - thinking) * easing
        amplitude += (configuration.speech - amplitude) * easing
        flow += dt * (0.64 + thinking * 1.25 + amplitude * 0.87)
        hit.z = configuration.motion ? min(10, hit.z + dt) : 10
        let identity = configuration.identity
        let t = elapsed
        let breath = t * (identity?.breathingRate ?? 1.58) + (identity?.phase ?? 0)
        let currentFlow = flow * (identity?.speed ?? 1) + (identity?.phase ?? 0)
        let light = configuration.light
        let weights = light.weights
        let shift = light.solarHeight
        let key = SIMD3<Float>(0.6, 0.94, 0.94) * weights.x + SIMD3<Float>(1, 0.78, 0.51) * weights.y
            + SIMD3<Float>(0.5, 0.84, 1) * weights.z + SIMD3<Float>(1, 0.5, 0.27) * weights.w
        let pigment: SIMD3<Float> = identity?.tint ?? [0.6, 0.94, 0.94]
        let tint = pigment + (key - pigment) * (identity == nil ? 0.91 : 0.12) * (1 - weights.x)
        var g = configuration.layout.geometry
        let h = Float(configuration.layout.height)
        // Match physical radii even on compact phones, rotation and split layouts.
        let width = h * Float(drawableSize.width / drawableSize.height)
        g.z *= width / 390
        g.y *= min(1, width / 390)
        g.y *= 1 + 0.024 * sin(breath) + 0.056 * amplitude - 0.095 * thinking
        g.y *= 1 + 0.026 * sin(t * 6) * thinking + 0.09 * exp(-4 * hit.z) * sin(13 * hit.z)
        g.w += sin(breath * 0.7) * g.y * 0.045 - 3.5 * shift * (1 - weights.x)
        let viewport = SIMD4<Float>(width / Float(drawableSize.width), h / Float(drawableSize.height), drag.x, drag.y)
        var uniforms = MoonpoolUniforms(
            weights: weights, floor: SIMD4(light.ground, width), geometry: g,
            animation: [t, currentFlow, thinking, amplitude], touch: hit,
            color: SIMD4(tint, shift), viewport: viewport,
            shape: identity?.shape ?? [-1, 0, 0, 0], accent: SIMD4(identity?.accent ?? tint, portrait == nil ? 0 : 1)
        )
        renderer.render(&uniforms, portrait: portrait, in: self)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // UIKit must leave the overlaid SwiftUI buttons and tab bar touchable.
        guard configuration.motion, super.point(inside: point, with: event) else { return false }
        let y = point.y / max(bounds.height, 1)
        switch configuration.layout {
        case .inbox: return (0.36...0.82).contains(y)
        case .call: return (0.27...0.79).contains(y)
        case .conversation: return false
        case .preview: return true
        }
    }

    private func position(_ touch: UITouch) -> SIMD2<Float> {
        let point = touch.location(in: self)
        return SIMD2(Float(point.x), Float(point.y)) * Float(configuration.layout.height / max(1, bounds.height))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard configuration.motion, let touch = touches.first else { return }
        let point = position(touch)
        finger = point
        hit = SIMD4(point.x, point.y, 0, 0)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard configuration.motion, let touch = touches.first, let start = finger else { return }
        let point = position(touch)
        drag += (point - start) * SIMD2(0.021, -0.018)
        finger = point
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finger = nil }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finger = nil }
}

struct MoonpoolBars: View {
    var count = 5
    var height: CGFloat = 15
    var energy: Float = 0.8
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let clock = MoonpoolClock.shared
        let lowPower = clock.lowPower
        let animated = appeared && clock.motion && !reduceMotion && scenePhase == .active && !lowPower
        TimelineView(.animation(minimumInterval: lowPower ? 1 / 20 : 1 / 60, paused: !animated)) { timeline in
            let t = animated ? timeline.date.timeIntervalSinceReferenceDate : 0
            Canvas { context, size in
                let dx = size.width / CGFloat(count)
                for i in 0..<count {
                    let wave = (1 + sin(t * 4.8 + Double(i) * 0.74) * cos(t * 3.1 - Double(i))) / 2
                    let envelope = sin(.pi * (Double(i) + 0.5) / Double(count))
                    let h = max(2, size.height * (0.10 + wave * envelope * Double(energy)))
                    let rect = CGRect(x: dx * CGFloat(i) + 1, y: (size.height - h) / 2, width: dx - 2, height: h)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .foreground)
                }
            }
        }
        .frame(width: CGFloat(count) * 4, height: height)
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .accessibilityHidden(true)
    }
}

private struct TopEdgeClipShape: Shape {
    func path(in rect: CGRect) -> Path {
        // Clip only at the top safe-area boundary so scrolling text stays out of the
        // transparent navigation bar while extending all the way through the bottom safe area.
        Path(CGRect(x: -1000, y: rect.minY, width: rect.width + 2000, height: rect.height + 2000))
    }
}

extension View {
    func moonpoolChat(agentID: String, working: Bool, visible: Bool) -> some View {
        // Keep scrolling text and embedded web content out of the transparent navigation bar
        // without clipping the bottom safe area under the floating composer.
        clipShape(TopEdgeClipShape()).background(alignment: .top) {
            ZStack(alignment: .top) {
                ChatTheme.background
                MoonpoolScene(layout: .conversation, agentID: agentID, working: working, visible: visible)
                    .frame(height: 186)
                    .overlay {
                        LinearGradient(stops: [.init(color: .clear, location: 0.4),
                                               .init(color: ChatTheme.background.opacity(0.86), location: 0.74),
                                               .init(color: ChatTheme.background, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    .allowsHitTesting(false)
            }
            .ignoresSafeArea()
        }
        .toolbarBackground(.hidden, for: .navigationBar)
    }
}
