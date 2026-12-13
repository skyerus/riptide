import Foundation
@preconcurrency import WebRTC

@MainActor
final class BrowserWebRTCMedia: NSObject {
    enum State: Sendable, Equatable {
        case connecting
        case connected
        case disconnected
        case failed
    }

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let videoDecoderFactory = RTCDefaultVideoDecoderFactory()
        let videoEncoderFactory = RTCDefaultVideoEncoderFactory()
        return RTCPeerConnectionFactory(
            encoderFactory: videoEncoderFactory,
            decoderFactory: videoDecoderFactory
        )
    }()

    private var peer: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    private(set) var videoTrack: RTCVideoTrack?
    private var iceGatheringWaiter: CheckedContinuation<Void, Never>?
    private let onState: @MainActor (State) -> Void
    private let onVideoTrack: @MainActor (RTCVideoTrack?) -> Void

    init(
        onState: @escaping @MainActor (State) -> Void,
        onVideoTrack: @escaping @MainActor (RTCVideoTrack?) -> Void
    ) {
        self.onState = onState
        self.onVideoTrack = onVideoTrack
    }

    func createOffer() async throws -> String {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw BrowserMediaError.setup
        }
        self.peer = peer

        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .recvOnly
        guard peer.addTransceiver(of: .video, init: videoInit) != nil else {
            throw BrowserMediaError.setup
        }

        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        let channel = peer.dataChannel(forLabel: "browser-input", configuration: dcConfig)
        channel?.delegate = self
        self.dataChannel = channel

        let offer = try await peer.offer(for: constraints)
        try await peer.setLocalDescription(offer)

        // Direct VPS host candidates gather in ~20-50ms when no STUN servers are configured.
        // Wait for the delegate callback directly (0ms polling overhead), capped at 600ms.
        if peer.iceGatheringState != .complete {
            await waitForICEGathering(timeout: .milliseconds(600))
        }
        try Task.checkCancellation()
        if let sdp = peer.localDescription?.sdp {
            return sdp
        }
        throw BrowserMediaError.timeout
    }

    private func waitForICEGathering(timeout: Duration) async {
        guard peer?.iceGatheringState != .complete else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if peer?.iceGatheringState == .complete {
                    continuation.resume()
                    return
                }
                iceGatheringWaiter?.resume()
                iceGatheringWaiter = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.finishICEGatheringWait()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishICEGatheringWait()
            }
        }
    }

    private func finishICEGatheringWait() {
        let waiter = iceGatheringWaiter
        iceGatheringWaiter = nil
        waiter?.resume()
    }

    func acceptAnswer(_ sdp: String) async throws {
        guard let peer, peer.remoteDescription == nil else {
            throw BrowserMediaError.setup
        }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    @discardableResult
    func sendInput(_ data: Data) -> Bool {
        guard let dataChannel, dataChannel.readyState == .open else { return false }
        return dataChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func close() {
        finishICEGatheringWait()
        videoTrack = nil
        onVideoTrack(nil)
        dataChannel?.delegate = nil
        dataChannel?.close()
        dataChannel = nil
        peer?.delegate = nil
        peer?.close()
        peer = nil
    }
}

enum BrowserMediaError: LocalizedError {
    case setup
    case timeout

    var errorDescription: String? {
        switch self {
        case .setup: "Could not initialize WebRTC video."
        case .timeout: "Timed out preparing the WebRTC stream."
        }
    }
}

extension BrowserWebRTCMedia: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            Task { @MainActor [weak self] in
                self?.finishICEGatheringWait()
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let mapped: State
        switch newState {
        case .connected, .completed: mapped = .connected
        case .disconnected: mapped = .disconnected
        case .failed, .closed: mapped = .failed
        default: mapped = .connecting
        }
        Task { @MainActor [weak self] in
            self?.onState(mapped)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
        Task { @MainActor [weak self] in
            self?.videoTrack = track
            self?.onVideoTrack(track)
        }
    }
}

extension BrowserWebRTCMedia: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {}
}
