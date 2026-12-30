import Foundation

final class RemoteWebSocketTransport: JSONMessageTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let reader: Task<Void, Never>

    init(url: URL, bearer: String? = nil, maximumMessageSize: Int = 1024 * 1024,
         requestTimeout: TimeInterval = 12, waitsForConnectivity: Bool = false) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.waitsForConnectivity = waitsForConnectivity
        let session = URLSession(configuration: config, delegate: NoRemoteRedirects(), delegateQueue: nil)
        var request = URLRequest(url: url)
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = maximumMessageSize
        self.session = session
        self.socket = socket
        let (incoming, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = incoming
        socket.resume()
        reader = Task {
            do {
                while !Task.isCancelled {
                    switch try await socket.receive() {
                    case .string(let message): continuation.yield(Data(message.utf8))
                    case .data(let data): continuation.yield(data)
                    @unknown default: break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    deinit {
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func close() async {
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func send(_ message: Data) async throws {
        try await socket.send(.string(String(decoding: message, as: UTF8.self)))
    }
}

final class NoRemoteRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
