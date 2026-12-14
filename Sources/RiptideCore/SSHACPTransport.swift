import CryptoKit
import Darwin
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

public struct SSHDeviceIdentity: Sendable {
    let key: NIOSSHPrivateKey
    private let signingKey: Curve25519.Signing.PrivateKey
    public let privateCredential: String

    public init() {
        let privateKey = Curve25519.Signing.PrivateKey()
        signingKey = privateKey
        key = NIOSSHPrivateKey(ed25519Key: privateKey)
        privateCredential = privateKey.rawRepresentation.base64EncodedString()
    }

    public init?(privateCredential: String) {
        guard let bytes = Data(base64Encoded: privateCredential),
              let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: bytes) else { return nil }
        signingKey = privateKey
        key = NIOSSHPrivateKey(ed25519Key: privateKey)
        self.privateCredential = privateCredential
    }

    public var publicKey: String { String(openSSHPublicKey: key.publicKey) }

    public func sign(_ payload: Data) throws -> Data {
        try signingKey.signature(for: payload)
    }
}

enum SSHACPError: LocalizedError {
    case hostKeyMismatch, credentialsRejected, channelRejected, invalidFrame

    var errorDescription: String? {
        switch self {
        case .hostKeyMismatch: "The SSH host key doesn’t match the pinned fingerprint."
        case .credentialsRejected: "The SSH server didn’t accept this device key."
        case .channelRejected: "The SSH server didn’t start the requested command."
        case .invalidFrame: "The SSH server returned an invalid or oversized message."
        }
    }
}

struct SSHHostPin: Equatable, Sendable {
    let fingerprint: String

    init?(_ input: String) {
        guard let fingerprint = RemotePairingFields.sshFingerprint(input) else { return nil }
        self.fingerprint = fingerprint
    }

    func matches(_ key: NIOSSHPublicKey) -> Bool {
        guard let payload = String(openSSHPublicKey: key).split(separator: " ").dropFirst().first,
              let bytes = Data(base64Encoded: String(payload)) else { return false }
        return Self.format(Data(SHA256.hash(data: bytes))) == fingerprint
    }

    private static func format(_ bytes: Data) -> String {
        "SHA256:" + bytes.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

final class SSHACPTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let startup: Task<(parent: any Channel, session: any Channel, frames: SSHFrameReader), any Error>
    private let maximumFrameBytes: Int

    init(host: String, port: Int, username: String, identity: SSHDeviceIdentity, pin: SSHHostPin,
         command: String = "riptide-acp", initialFrame: Data? = nil, maximumFrameBytes: Int = 2 * 1024 * 1024) {
        self.maximumFrameBytes = maximumFrameBytes
        let startup = Task<(parent: any Channel, session: any Channel, frames: SSHFrameReader), any Error> {
            let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(6))
                .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let handler = NIOSSHHandler(
                            role: .client(.init(
                                userAuthDelegate: DeviceAuthentication(username: username, identity: identity),
                                serverAuthDelegate: PinnedServerAuthentication(pin: pin)
                            )),
                            allocator: channel.allocator, inboundChildChannelInitializer: nil
                        )
                        try channel.pipeline.syncOperations.addHandler(handler)
                        try channel.pipeline.syncOperations.addHandler(SSHConnectionErrors())
                    }
                }
            if command == "riptide-acp" || command == "riptide-acp-mux" || command == "riptide-codex" || command == "riptide-terminal" || command == "riptide-hermes-screen" {
                // Kernel keepalives can preserve the SSH socket while app code is suspended.
                _ = bootstrap
                    .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                    .channelOption(ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPALIVE)), value: 15)
            }
            let parent = try await bootstrap.connect(host: host, port: port).get()
            let deadline = parent.eventLoop.scheduleTask(in: .seconds(8)) { parent.close(promise: nil) }
            defer { deadline.cancel() }
            do {
                try Task.checkCancellation()
                let accepted = parent.eventLoop.makePromise(of: Void.self)
                let framedChannel = parent.eventLoop.makePromise(of: NIOAsyncChannel<Data, Never>.self)
                let session = try await parent.eventLoop.flatSubmit { () -> EventLoopFuture<any Channel> in
                    let handler: NIOSSHHandler
                    do { handler = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self) }
                    catch { return parent.eventLoop.makeFailedFuture(error) }
                    let opened = parent.eventLoop.makePromise(of: (any Channel).self)
                    opened.futureResult.whenFailure { error in
                        accepted.fail(error)
                        framedChannel.fail(error)
                    }
                    handler.createChannel(opened) { channel, type in
                        guard type == .session else {
                            return channel.eventLoop.makeFailedFuture(SSHACPError.channelRejected)
                        }
                        return channel.eventLoop.makeCompletedFuture {
                            try channel.pipeline.syncOperations.addHandler(ACPExecChannel(
                                accepted: accepted, command: command, maximumFrameBytes: maximumFrameBytes
                            ))
                            let framed = try NIOAsyncChannel<Data, Never>(wrappingChannelSynchronously: channel)
                            framedChannel.succeed(framed)
                        }
                    }
                    return opened.futureResult
                }.get()
                session.closeFuture.whenComplete { _ in parent.close(promise: nil) }
                try await accepted.futureResult.get()
                let framed = try await framedChannel.futureResult.get()
                let frames = await withCheckedContinuation { continuation in
                    Task {
                        try? await framed.executeThenClose { inbound, _ in
                            continuation.resume(returning: SSHFrameReader(inbound))
                            try await session.closeFuture.get()
                        }
                    }
                }
                if let initialFrame {
                    try await Self.writeFrame(initialFrame, to: session, maximumFrameBytes: maximumFrameBytes)
                }
                return (parent, session, frames)
            } catch {
                parent.close(promise: nil)
                throw error
            }
        }
        self.startup = startup
        // Pull frames on demand so the SSH channel can pause reads while the ACP consumer catches up.
        incoming = AsyncThrowingStream(unfolding: {
            try await startup.value.frames.next()
        })
    }

    deinit {
        let startup = startup
        startup.cancel()
        Task {
            if let channels = try? await startup.value {
                channels.parent.close(promise: nil)
            }
        }
    }

    func close() async {
        startup.cancel()
        if let channels = try? await startup.value { channels.parent.close(promise: nil) }
    }

    func send(_ message: Data) async throws {
        let session = try await startup.value.session
        try await Self.writeFrame(message, to: session, maximumFrameBytes: maximumFrameBytes)
    }

    private static func writeFrame(_ message: Data, to session: any Channel, maximumFrameBytes: Int) async throws {
        guard !message.contains(10), message.count <= maximumFrameBytes else {
            throw SSHACPError.invalidFrame
        }
        var buffer = session.allocator.buffer(capacity: message.count + 1)
        buffer.writeBytes(message)
        buffer.writeInteger(UInt8(10))
        try await session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer))).get()
    }
}

private actor SSHFrameReader {
    private var iterator: NIOAsyncChannelInboundStream<Data>.AsyncIterator

    init(_ stream: NIOAsyncChannelInboundStream<Data>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async throws -> Data? {
        var iterator = self.iterator
        let frame = try await iterator.next(isolation: self)
        self.iterator = iterator
        return frame
    }
}

final class DeviceAuthentication: NIOSSHClientUserAuthenticationDelegate {
    let username: String
    let identity: SSHDeviceIdentity
    var attempted = false

    init(username: String, identity: SSHDeviceIdentity) {
        self.username = username
        self.identity = identity
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !attempted, availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHACPError.credentialsRejected)
            return
        }
        attempted = true
        nextChallengePromise.succeed(.init(username: username, serviceName: "ssh-connection",
                                           offer: .privateKey(.init(privateKey: identity.key))))
    }
}

struct PinnedServerAuthentication: NIOSSHClientServerAuthenticationDelegate {
    let pin: SSHHostPin

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        if pin.matches(hostKey) { validationCompletePromise.succeed(()) }
        else { validationCompletePromise.fail(SSHACPError.hostKeyMismatch) }
    }
}

final class SSHConnectionErrors: ChannelInboundHandler {
    typealias InboundIn = Never

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}

private final class ACPExecChannel: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = Data
    private var accepted: EventLoopPromise<Void>?
    private let command: String
    private let maximumFrameBytes: Int
    private var partialFrame = ByteBuffer()

    init(accepted: EventLoopPromise<Void>, command: String, maximumFrameBytes: Int) {
        self.accepted = accepted
        self.command = command
        self.maximumFrameBytes = maximumFrameBytes
    }

    func channelActive(context: ChannelHandlerContext) {
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true),
                                         promise: nil)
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
        guard packet.type == .channel, case .byteBuffer(let bytes) = packet.data else { return }
        bytes.withUnsafeReadableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            let total = raw.count
            while offset < total {
                let remaining = total - offset
                let start = base.advanced(by: offset)
                let newlinePtr = memchr(start, 10, remaining)
                let chunkLen = newlinePtr.map { start.distance(to: $0) } ?? remaining
                guard partialFrame.readableBytes + chunkLen <= maximumFrameBytes else {
                    errorCaught(context: context, error: SSHACPError.invalidFrame)
                    return
                }
                if newlinePtr == nil {
                    partialFrame.writeBytes(UnsafeRawBufferPointer(start: start, count: chunkLen))
                    return
                }
                if partialFrame.readableBytes == 0 {
                    if chunkLen > 0 {
                        let frame = Data(bytes: start, count: chunkLen)
                        context.fireChannelRead(wrapInboundOut(frame))
                    }
                } else {
                    if chunkLen > 0 {
                        partialFrame.writeBytes(UnsafeRawBufferPointer(start: start, count: chunkLen))
                    }
                    let frame = Data(partialFrame.readableBytesView)
                    partialFrame.clear()
                    context.fireChannelRead(wrapInboundOut(frame))
                }
                offset += chunkLen + 1
            }
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        accepted?.fail(SSHACPError.channelRejected)
        accepted = nil
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        accepted?.fail(error)
        accepted = nil
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }
}
