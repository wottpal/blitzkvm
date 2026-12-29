import Foundation

/// One HTTP request on a connection of its own. Input must never reach a
/// computer twice, so what matters about a failure is whether the request
/// can have arrived.
public protocol AgentHTTP: Sendable {
    func post(_ url: URL, body: Data, token: String?, pin: String?, timeout: TimeInterval) async throws -> (status: Int, body: Data)
}

public enum AgentHTTPError: Error, Equatable {
    /// Nobody got the request.
    case notSent(String)
    /// It may have arrived; the answer didn't.
    case lost(String)
}

/// AgentHTTP with URLSession. Each request has a session of its own: on a
/// connection that is used again, URLSession may repeat a request by itself.
public struct AgentURLSession: AgentHTTP {
    public init() {}

    private final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let pinning: PinningDelegate
        private let lock = NSLock()
        private var sent = false

        init(pin: String?) { pinning = PinningDelegate(pin: pin) }

        var bodySent: Bool { lock.withLock { sent } }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            pinning.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                        totalBytesExpectedToSend: Int64) {
            lock.withLock { sent = true }
        }

        /// A redirect would take the token along.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public func post(_ url: URL, body: Data, token: String?, pin: String?, timeout: TimeInterval) async throws -> (status: Int, body: Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:] // a proxy would see the token
        configuration.waitsForConnectivity = false
        let delegate = Delegate(pin: pin)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("BlitzKVM", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        do {
            // An upload, not httpBody: URLSession has nothing to repeat it from.
            let (data, response) = try await session.upload(for: request, from: body)
            guard let http = response as? HTTPURLResponse else { throw AgentHTTPError.lost("no HTTP response") }
            return (http.statusCode, data)
        } catch let error as URLError {
            if error.code == .cancelled, Task.isCancelled { throw CancellationError() }
            // Both must say so: when in doubt, it may have arrived.
            throw Self.unreached.contains(error.code) && !delegate.bodySent
                ? AgentHTTPError.notSent(error.localizedDescription) : .lost(error.localizedDescription)
        }
    }

    /// Errors from before a connection stood.
    private static let unreached: Set<URLError.Code> = [
        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed,
        .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        .userCancelledAuthentication, .unsupportedURL, .badURL, .appTransportSecurityRequiresSecureConnection,
    ]
}
