import Darwin
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Local loopback-only SOCKS5 proxy that multiplexes TCP connections over an
/// authenticated SSH channel (`riptide-browser-proxy`) so a native iOS
/// `WKWebView` browses directly through the paired VPS network.
public final class VPSBrowserTunnel: Sendable {
    public enum TunnelError: LocalizedError, Sendable {
        case notStarted
        case closed
        case sshFailed(String)

        public var errorDescription: String? {
            switch self {
            case .notStarted: "The VPS browser tunnel has not started."
            case .closed: "The VPS browser tunnel closed."
            case .sshFailed(let detail): detail
            }
        }
    }

    enum Backend: Sendable {
        case ssh(host: String, port: Int, username: String, identity: SSHDeviceIdentity, pin: SSHHostPin, command: String)
        case localDirect
    }

    private let backend: Backend
    private let state: TunnelState

    init(
        host: String,
        port: Int,
        username: String,
        identity: SSHDeviceIdentity,
        pin: SSHHostPin,
        command: String = "riptide-browser-proxy"
    ) {
        self.backend = .ssh(
            host: host, port: port, username: username,
            identity: identity, pin: pin, command: command
        )
        self.state = TunnelState()
    }

    /// Creates a loopback SOCKS5 proxy that connects directly to local endpoints.
    /// Used by unit tests and offline simulator fixtures without a remote SSH host.
    public static func makeLocalDirect() -> VPSBrowserTunnel {
        VPSBrowserTunnel(backend: .localDirect)
    }

    private init(backend: Backend) {
        self.backend = backend
        self.state = TunnelState()
    }

    /// Starts the local SOCKS5 listener on `127.0.0.1` and establishes the VPS
    /// SSH proxy channel. Returns the assigned loopback port.
    public func start() async throws -> UInt16 {
        let group = MultiThreadedEventLoopGroup.singleton
        let coordinator = TunnelCoordinator(backend: backend, group: group)
        try await coordinator.connectIfNeeded()

        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        SOCKS5ClientHandler(coordinator: coordinator)
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        guard let port = server.localAddress?.port, port > 0, port <= Int(UInt16.max) else {
            try? await server.close().get()
            await coordinator.shutdown()
            throw TunnelError.notStarted
        }

        await state.setRunning(server: server, coordinator: coordinator)
        return UInt16(port)
    }

    public func stop() async {
        await state.stop()
    }
}

// MARK: - Wire Protocol Constants (Matches Host/vps_browser_proxy.py)

private enum ProxyMessageType: UInt8 {
    case open = 1
    case openOK = 2
    case openErr = 3
    case data = 4
    case eof = 5
    case reset = 6
    case ping = 7
    case pong = 8
}

private let proxyHeaderSize = 9
private let proxyMaxFrameSize = 128 * 1024
private let proxyDataChunkSize = 32 * 1024

// MARK: - Lifecycle State

private actor TunnelState {
    private var server: (any Channel)?
    private var coordinator: TunnelCoordinator?

    func setRunning(server: any Channel, coordinator: TunnelCoordinator) {
        self.server = server
        self.coordinator = coordinator
    }

    func stop() async {
        let srv = server
        let coord = coordinator
        server = nil
        coordinator = nil
        if let srv {
            try? await srv.close().get()
        }
        if let coord {
            await coord.shutdown()
        }
    }
}

// MARK: - SSH Multiplexer & Direct Coordinator

private final class TunnelCoordinator: @unchecked Sendable {
    private let backend: VPSBrowserTunnel.Backend
    private let group: EventLoopGroup
    private let lock = NSLock()

    private var sshParent: (any Channel)?
    private var sshSession: (any Channel)?
    private var connectingTask: Task<any Channel, any Error>?
    private var closed = false
    private var nextStreamID: UInt32 = 1
    private var streams: [UInt32: StreamHandle] = [:]

    struct StreamHandle {
        let clientChannel: any Channel
        let onOpenResult: @Sendable (Bool) -> Void
    }

    init(backend: VPSBrowserTunnel.Backend, group: EventLoopGroup) {
        self.backend = backend
        self.group = group
    }

    var isDirect: Bool {
        if case .localDirect = backend { return true }
        return false
    }

    func connectIfNeeded() async throws {
        if isDirect { return }
        _ = try await ensureSession()
    }

    func allocateStreamID() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextStreamID
        nextStreamID = nextStreamID == UInt32.max ? 1 : nextStreamID + 1
        return id
    }

    func openRemoteStream(
        host: String,
        port: UInt16,
        clientChannel: any Channel,
        onOpenResult: @escaping @Sendable (Bool) -> Void
    ) -> UInt32 {
        let streamID = allocateStreamID()
        lock.lock()
        if closed {
            lock.unlock()
            onOpenResult(false)
            return streamID
        }
        streams[streamID] = StreamHandle(clientChannel: clientChannel, onOpenResult: onOpenResult)
        lock.unlock()

        Task { [weak self] in
            guard let self else {
                onOpenResult(false)
                return
            }
            do {
                let session = try await self.ensureSession()
                struct OpenPayload: Encodable {
                    let host: String
                    let port: Int
                }
                let payload = try JSONEncoder().encode(OpenPayload(host: host, port: Int(port)))
                self.writeProxyFrame(type: .open, streamID: streamID, payload: payload, to: session)
            } catch {
                let handle = self.removeStream(streamID)
                handle?.onOpenResult(false)
            }
        }
        return streamID
    }

    func sendData(streamID: UInt32, buffer: ByteBuffer) {
        lock.lock()
        let session = sshSession
        let isClosed = closed
        lock.unlock()
        guard !isClosed, let session, session.isActive else { return }

        var remaining = buffer
        while remaining.readableBytes > 0 {
            let chunkLen = min(remaining.readableBytes, proxyDataChunkSize)
            guard let slice = remaining.readSlice(length: chunkLen) else { break }
            writeProxyFrame(type: .data, streamID: streamID, buffer: slice, to: session)
        }
    }

    func sendEOF(streamID: UInt32) {
        lock.lock()
        let session = sshSession
        let isClosed = closed
        lock.unlock()
        guard !isClosed, let session, session.isActive else { return }
        writeProxyFrame(type: .eof, streamID: streamID, payload: Data(), to: session)
    }

    func closeStream(streamID: UInt32) {
        let removed = removeStream(streamID)
        guard removed != nil else { return }
        lock.lock()
        let session = sshSession
        let isClosed = closed
        lock.unlock()
        guard !isClosed, let session, session.isActive else { return }
        writeProxyFrame(type: .reset, streamID: streamID, payload: Data(), to: session)
    }

    func handleInboundFrame(type: ProxyMessageType, streamID: UInt32, payload: ByteBuffer) {
        switch type {
        case .openOK:
            lock.lock()
            let handle = streams[streamID]
            lock.unlock()
            handle?.onOpenResult(true)
        case .openErr:
            let handle = removeStream(streamID)
            handle?.onOpenResult(false)
        case .data:
            lock.lock()
            let handle = streams[streamID]
            lock.unlock()
            if let client = handle?.clientChannel {
                client.eventLoop.execute {
                    guard client.isActive else { return }
                    client.writeAndFlush(payload, promise: nil)
                }
            }
        case .eof:
            lock.lock()
            let handle = streams[streamID]
            lock.unlock()
            if let client = handle?.clientChannel {
                client.eventLoop.execute {
                    guard client.isActive else { return }
                    client.close(mode: .output, promise: nil)
                }
            }
        case .reset:
            if let handle = removeStream(streamID) {
                handle.clientChannel.close(promise: nil)
            }
        case .ping:
            lock.lock()
            let session = sshSession
            lock.unlock()
            if let session, session.isActive {
                writeProxyFrame(type: .pong, streamID: streamID, buffer: payload, to: session)
            }
        case .pong, .open:
            break
        }
    }

    func handleSessionClosed(_ closedChannel: any Channel) {
        lock.lock()
        guard sshSession === closedChannel else {
            lock.unlock()
            return
        }
        sshSession = nil
        sshParent = nil
        let active = Array(streams.values)
        streams.removeAll()
        lock.unlock()

        for handle in active {
            handle.onOpenResult(false)
            handle.clientChannel.close(promise: nil)
        }
    }

    func shutdown() async {
        let (task, parent, active) = lock.withLock { () -> (Task<any Channel, any Error>?, (any Channel)?, [StreamHandle]) in
            closed = true
            let task = connectingTask
            connectingTask = nil
            let parent = sshParent
            sshParent = nil
            sshSession = nil
            let active = Array(streams.values)
            streams.removeAll()
            return (task, parent, active)
        }

        task?.cancel()
        for handle in active {
            handle.onOpenResult(false)
            handle.clientChannel.close(promise: nil)
        }
        if let parent {
            try? await parent.close().get()
        }
    }

    private func removeStream(_ streamID: UInt32) -> StreamHandle? {
        lock.lock()
        defer { lock.unlock() }
        return streams.removeValue(forKey: streamID)
    }

    private func writeProxyFrame(type: ProxyMessageType, streamID: UInt32, payload: Data, to session: any Channel) {
        var buf = session.allocator.buffer(capacity: proxyHeaderSize + payload.count)
        buf.writeInteger(type.rawValue)
        buf.writeInteger(streamID, endianness: .big)
        buf.writeInteger(UInt32(payload.count), endianness: .big)
        buf.writeBytes(payload)
        session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buf)), promise: nil)
    }

    private func writeProxyFrame(type: ProxyMessageType, streamID: UInt32, buffer: ByteBuffer, to session: any Channel) {
        var copy = buffer
        var out = session.allocator.buffer(capacity: proxyHeaderSize + copy.readableBytes)
        out.writeInteger(type.rawValue)
        out.writeInteger(streamID, endianness: .big)
        out.writeInteger(UInt32(copy.readableBytes), endianness: .big)
        out.writeBuffer(&copy)
        session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(out)), promise: nil)
    }

    private func ensureSession() async throws -> any Channel {
        enum Action {
            case closed
            case existing(any Channel)
            case join(Task<any Channel, any Error>)
            case start(Task<any Channel, any Error>)
        }
        let action: Action = lock.withLock {
            if closed { return .closed }
            if let existing = sshSession, existing.isActive { return .existing(existing) }
            if let task = connectingTask { return .join(task) }
            let task = Task<any Channel, any Error> { [weak self] in
                guard let self else { throw VPSBrowserTunnel.TunnelError.closed }
                return try await self.dialSSHSession()
            }
            connectingTask = task
            return .start(task)
        }

        switch action {
        case .closed:
            throw VPSBrowserTunnel.TunnelError.closed
        case .existing(let channel):
            return channel
        case .join(let task):
            return try await task.value
        case .start(let task):
            do {
                let session = try await task.value
                lock.withLock { if connectingTask == task { connectingTask = nil } }
                return session
            } catch {
                lock.withLock { if connectingTask == task { connectingTask = nil } }
                throw error
            }
        }
    }

    private func dialSSHSession() async throws -> any Channel {
        guard case .ssh(let host, let port, let username, let identity, let pin, let command) = backend else {
            throw VPSBrowserTunnel.TunnelError.notStarted
        }
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(6))
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelOption(ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPALIVE)), value: 15)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: DeviceAuthentication(username: username, identity: identity),
                            serverAuthDelegate: PinnedServerAuthentication(pin: pin)
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(SSHConnectionErrors())
                }
            }

        let parent = try await bootstrap.connect(host: host, port: port).get()
        let deadline = parent.eventLoop.scheduleTask(in: .seconds(8)) { parent.close(promise: nil) }
        defer { deadline.cancel() }

        do {
            try Task.checkCancellation()
            let accepted = parent.eventLoop.makePromise(of: Void.self)
            let session = try await parent.eventLoop.flatSubmit { () -> EventLoopFuture<any Channel> in
                let handler: NIOSSHHandler
                do { handler = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self) }
                catch { return parent.eventLoop.makeFailedFuture(error) }
                let opened = parent.eventLoop.makePromise(of: (any Channel).self)
                opened.futureResult.whenFailure { accepted.fail($0) }
                handler.createChannel(opened) { channel, type in
                    guard type == .session else {
                        return channel.eventLoop.makeFailedFuture(SSHACPError.channelRejected)
                    }
                    return channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(
                            BinaryProxyExecChannel(accepted: accepted, command: command, coordinator: self)
                        )
                    }
                }
                return opened.futureResult
            }.get()

            session.closeFuture.whenComplete { [weak self] _ in
                parent.close(promise: nil)
                self?.handleSessionClosed(session)
            }
            try await accepted.futureResult.get()

            let acceptedOpen = lock.withLock { () -> Bool in
                if closed { return false }
                sshParent = parent
                sshSession = session
                return true
            }
            guard acceptedOpen else {
                parent.close(promise: nil)
                throw VPSBrowserTunnel.TunnelError.closed
            }
            return session
        } catch {
            parent.close(promise: nil)
            throw error
        }
    }
}

// MARK: - Binary SSH Exec Framing Handler

private final class BinaryProxyExecChannel: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private var accepted: EventLoopPromise<Void>?
    private let command: String
    private weak var coordinator: TunnelCoordinator?
    private var buffer = ByteBuffer()

    init(accepted: EventLoopPromise<Void>, command: String, coordinator: TunnelCoordinator) {
        self.accepted = accepted
        self.command = command
        self.coordinator = coordinator
    }

    func channelActive(context: ChannelHandlerContext) {
        context.triggerUserOutboundEvent(
            SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true),
            promise: nil
        )
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            accepted?.succeed(())
            accepted = nil
        case is ChannelFailureEvent:
            errorCaught(context: context, error: SSHACPError.channelRejected)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        guard packet.type == .channel, case .byteBuffer(var bytes) = packet.data else { return }
        buffer.writeBuffer(&bytes)

        while buffer.readableBytes >= proxyHeaderSize {
            let readerIndex = buffer.readerIndex
            guard let rawType = buffer.getInteger(at: readerIndex, as: UInt8.self),
                  let streamID = buffer.getInteger(at: readerIndex + 1, endianness: .big, as: UInt32.self),
                  let length = buffer.getInteger(at: readerIndex + 5, endianness: .big, as: UInt32.self) else {
                break
            }
            guard Int(length) <= proxyMaxFrameSize else {
                errorCaught(context: context, error: SSHACPError.invalidFrame)
                return
            }
            guard buffer.readableBytes >= proxyHeaderSize + Int(length) else {
                break
            }
            buffer.moveReaderIndex(forwardBy: proxyHeaderSize)
            let payload = buffer.readSlice(length: Int(length)) ?? context.channel.allocator.buffer(capacity: 0)
            if let msgType = ProxyMessageType(rawValue: rawType) {
                coordinator?.handleInboundFrame(type: msgType, streamID: streamID, payload: payload)
            }
        }
        buffer.discardReadBytes()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        accepted?.fail(SSHACPError.channelRejected)
        accepted = nil
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        accepted?.fail(error)
        accepted = nil
        context.close(promise: nil)
    }
}

// MARK: - Loopback RFC 1928 SOCKS5 Server Handler

private final class SOCKS5ClientHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Phase {
        case greeting
        case request
        case connecting
        case relaying
        case failed
    }

    private let coordinator: TunnelCoordinator
    private var phase: Phase = .greeting
    private var inbound = ByteBuffer()
    private var streamID: UInt32?
    private var directPeer: (any Channel)?
    private var repliedOpen = false

    init(coordinator: TunnelCoordinator) {
        self.coordinator = coordinator
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        if phase == .relaying {
            forwardToRemote(bytes)
            return
        }
        inbound.writeBuffer(&bytes)
        processHandshake(context: context)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let evt = event as? ChannelEvent, evt == .inputClosed {
            if let streamID {
                coordinator.sendEOF(streamID: streamID)
            } else if let directPeer {
                directPeer.close(mode: .output, promise: nil)
            }
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let streamID {
            self.streamID = nil
            coordinator.closeStream(streamID: streamID)
        }
        if let directPeer {
            self.directPeer = nil
            directPeer.close(promise: nil)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    private func forwardToRemote(_ bytes: ByteBuffer) {
        guard bytes.readableBytes > 0 else { return }
        if let streamID {
            coordinator.sendData(streamID: streamID, buffer: bytes)
        } else if let directPeer, directPeer.isActive {
            directPeer.writeAndFlush(bytes, promise: nil)
        }
    }

    private func processHandshake(context: ChannelHandlerContext) {
        while true {
            switch phase {
            case .greeting:
                guard inbound.readableBytes >= 2 else { return }
                let idx = inbound.readerIndex
                guard let ver = inbound.getInteger(at: idx, as: UInt8.self),
                      let nMethods = inbound.getInteger(at: idx + 1, as: UInt8.self) else { return }
                guard ver == 0x05 else {
                    failAndClose(context: context)
                    return
                }
                guard inbound.readableBytes >= 2 + Int(nMethods) else { return }
                inbound.moveReaderIndex(forwardBy: 2)
                let methods = inbound.readBytes(length: Int(nMethods)) ?? []
                if !methods.contains(0x00) {
                    var reply = context.channel.allocator.buffer(capacity: 2)
                    reply.writeBytes([0x05, 0xFF])
                    context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
                    failAndClose(context: context)
                    return
                }
                var reply = context.channel.allocator.buffer(capacity: 2)
                reply.writeBytes([0x05, 0x00])
                context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
                phase = .request

            case .request:
                guard inbound.readableBytes >= 4 else { return }
                let idx = inbound.readerIndex
                guard let ver = inbound.getInteger(at: idx, as: UInt8.self),
                      let cmd = inbound.getInteger(at: idx + 1, as: UInt8.self),
                      let atyp = inbound.getInteger(at: idx + 3, as: UInt8.self) else { return }
                guard ver == 0x05, cmd == 0x01 else {
                    sendSOCKSReply(0x07, context: context)
                    failAndClose(context: context)
                    return
                }

                let host: String
                let headerLength: Int
                switch atyp {
                case 0x01: // IPv4
                    guard inbound.readableBytes >= 4 + 4 + 2 else { return }
                    guard let b0 = inbound.getInteger(at: idx + 4, as: UInt8.self),
                          let b1 = inbound.getInteger(at: idx + 5, as: UInt8.self),
                          let b2 = inbound.getInteger(at: idx + 6, as: UInt8.self),
                          let b3 = inbound.getInteger(at: idx + 7, as: UInt8.self) else { return }
                    host = "\(b0).\(b1).\(b2).\(b3)"
                    headerLength = 4 + 4 + 2
                case 0x03: // Domain name
                    guard inbound.readableBytes >= 5 else { return }
                    guard let domainLen = inbound.getInteger(at: idx + 4, as: UInt8.self) else { return }
                    guard inbound.readableBytes >= 5 + Int(domainLen) + 2 else { return }
                    guard let domain = inbound.getString(at: idx + 5, length: Int(domainLen)) else {
                        sendSOCKSReply(0x01, context: context)
                        failAndClose(context: context)
                        return
                    }
                    host = domain
                    headerLength = 5 + Int(domainLen) + 2
                case 0x04: // IPv6
                    guard inbound.readableBytes >= 4 + 16 + 2 else { return }
                    guard let raw = inbound.getBytes(at: idx + 4, length: 16) else { return }
                    var addr = in6_addr()
                    _ = withUnsafeMutableBytes(of: &addr) { dst in
                        raw.copyBytes(to: dst)
                    }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                        sendSOCKSReply(0x01, context: context)
                        failAndClose(context: context)
                        return
                    }
                    host = String(decoding: buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
                    headerLength = 4 + 16 + 2
                default:
                    sendSOCKSReply(0x08, context: context)
                    failAndClose(context: context)
                    return
                }

                guard let port = inbound.getInteger(at: idx + headerLength - 2, endianness: .big, as: UInt16.self),
                      port > 0 else {
                    sendSOCKSReply(0x01, context: context)
                    failAndClose(context: context)
                    return
                }
                inbound.moveReaderIndex(forwardBy: headerLength)
                inbound.discardReadBytes()
                phase = .connecting

                if coordinator.isDirect {
                    connectDirectly(host: host, port: port, context: context)
                } else {
                    let channel = context.channel
                    let loop = context.eventLoop
                    self.streamID = coordinator.openRemoteStream(host: host, port: port, clientChannel: channel) { [weak self] ok in
                        let handler = self
                        loop.execute {
                            guard let handler, !handler.repliedOpen else { return }
                            handler.repliedOpen = true
                            guard channel.isActive else { return }
                            if ok {
                                handler.sendSOCKSReply(0x00, channel: channel)
                                handler.phase = .relaying
                                if handler.inbound.readableBytes > 0 {
                                    let pending = handler.inbound
                                    handler.inbound = channel.allocator.buffer(capacity: 0)
                                    handler.forwardToRemote(pending)
                                }
                            } else {
                                handler.sendSOCKSReply(0x05, channel: channel)
                                handler.phase = .failed
                                channel.close(promise: nil)
                            }
                        }
                    }
                }
                return

            case .connecting, .relaying, .failed:
                return
            }
        }
    }

    private func connectDirectly(host: String, port: UInt16, context: ChannelHandlerContext) {
        let clientChannel = context.channel
        let loop = context.eventLoop
        ClientBootstrap(group: loop)
            .connectTimeout(.seconds(5))
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelInitializer { peer in
                peer.eventLoop.makeCompletedFuture {
                    try peer.pipeline.syncOperations.addHandler(DirectRelayHandler(peer: clientChannel))
                }
            }
            .connect(host: host, port: Int(port))
            .whenComplete { [weak self] result in
                guard let self, clientChannel.isActive else {
                    if case .success(let peer) = result { peer.close(promise: nil) }
                    return
                }
                switch result {
                case .success(let peer):
                    self.directPeer = peer
                    peer.closeFuture.whenComplete { _ in clientChannel.close(promise: nil) }
                    self.sendSOCKSReply(0x00, channel: clientChannel)
                    self.phase = .relaying
                    if self.inbound.readableBytes > 0 {
                        let pending = self.inbound
                        self.inbound = clientChannel.allocator.buffer(capacity: 0)
                        self.forwardToRemote(pending)
                    }
                case .failure:
                    self.sendSOCKSReply(0x05, channel: clientChannel)
                    self.phase = .failed
                    clientChannel.close(promise: nil)
                }
            }
    }

    private func sendSOCKSReply(_ status: UInt8, context: ChannelHandlerContext) {
        sendSOCKSReply(status, channel: context.channel)
    }

    private func sendSOCKSReply(_ status: UInt8, channel: any Channel) {
        var reply = channel.allocator.buffer(capacity: 10)
        reply.writeBytes([0x05, status, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        channel.writeAndFlush(reply, promise: nil)
    }

    private func failAndClose(context: ChannelHandlerContext) {
        phase = .failed
        context.close(promise: nil)
    }
}

private final class DirectRelayHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let peer: any Channel

    init(peer: any Channel) {
        self.peer = peer
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        peer.eventLoop.execute { [peer] in
            guard peer.isActive else { return }
            peer.writeAndFlush(bytes, promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}
