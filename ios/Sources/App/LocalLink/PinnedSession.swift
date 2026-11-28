import Foundation
import Network
import Security
import GalleryCore

/// The app's only connection to anything: the paired PC, over the home Wi-Fi, trusted only when
/// it shows the certificate whose fingerprint was in the pairing code.
final class PinnedSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Sees the response head and returns where its body goes, or nil to collect it (error replies).
    /// Runs on the session's queue.
    typealias Sink = (HTTPURLResponse) throws -> ((Data) throws -> Void)?

    private static let collectLimit = 1 << 20

    private let fingerprint: String
    private let lock = NSLock()
    private var exchanges: [Int: Exchange] = [:]
    private var trustRejections = 0
    private var session: URLSession!

    init(fingerprint: String) {
        self.fingerprint = fingerprint.lowercased()
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsConstrainedNetworkAccess = false
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // A dead link must fail at once so the caller can say so, not wait for Wi-Fi.
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        // Long enough for one 4 MB chunk on slow Wi-Fi; downloads resume past it.
        configuration.timeoutIntervalForResource = 120
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// The session holds its delegate until it is invalidated.
    func invalidate() {
        session.invalidateAndCancel()
    }

    /// Transport failures come back as `HelperError.unreachable` or `.untrusted`, cancellation as
    /// `CancellationError`. The status code is left to the caller. Each outcome also updates
    /// `LinkBlock.current`, which the unreachable message reads.
    func send(_ request: URLRequest, sink: Sink? = nil) async throws -> (HTTPURLResponse, Data) {
        try Task.checkCancellation()
        guard Self.isPrivateHTTPS(request.url) else {
            throw HelperError.server("This iPhone only connects to a private address on your own network.")
        }
        let task = session.dataTask(with: request)
        do {
            let reply: (HTTPURLResponse, Data) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    exchanges[task.taskIdentifier] = Exchange(continuation: continuation, sink: sink,
                                                              rejectionsBefore: trustRejections)
                    lock.unlock()
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            LinkBlock.current = nil
            return reply
        } catch let failure as Unreachable {
            if Task.isCancelled { throw CancellationError() }
            if failure.constrained {
                LinkBlock.current = .lowDataMode
            } else if await Self.localNetworkDenied(request.url) {
                LinkBlock.current = .localNetworkDenied
            } else {
                LinkBlock.current = nil
            }
            throw HelperError.unreachable
        } catch {
            if Task.isCancelled { throw CancellationError() }
            LinkBlock.current = nil
            throw error
        }
    }

    // Server trust normally arrives here, at session level, without the task it is for.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, task: nil, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, task: task, completionHandler: completionHandler)
    }

    // A redirect could point off the LAN; the 3xx itself is returned and treated as an error.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let exchange = exchanges.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let exchange else { return }
        if let failure = exchange.failure {
            exchange.continuation.resume(throwing: failure)
        } else if let error {
            lock.lock()
            let rejected = exchange.rejectedTrust || trustRejections > exchange.rejectionsBefore
            lock.unlock()
            exchange.continuation.resume(throwing: rejected ? HelperError.untrusted : Self.transportError(error))
        } else if let response = exchange.response {
            exchange.continuation.resume(returning: (response, exchange.body))
        } else {
            exchange.continuation.resume(throwing: Unreachable(constrained: false))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let exchange = exchange(for: dataTask) else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            exchange.failure = HelperError.server("The helper did not answer over HTTP.")
            completionHandler(.cancel)
            return
        }
        exchange.response = http
        do {
            exchange.write = try exchange.sink?(http)
            completionHandler(.allow)
        } catch {
            exchange.failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let exchange = exchange(for: dataTask), exchange.failure == nil else { return }
        if let write = exchange.write {
            do {
                try write(data)
            } catch {
                exchange.failure = error
                dataTask.cancel()
            }
        } else if exchange.body.count + data.count <= Self.collectLimit {
            exchange.body.append(data)
        } else {
            exchange.failure = HelperError.server("The helper's answer was too long.")
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        completionHandler(nil)
    }

    private func exchange(for task: URLSessionTask) -> Exchange? {
        lock.lock()
        defer { lock.unlock() }
        return exchanges[task.taskIdentifier]
    }

    /// The certificate is self-signed and the PC's address may change, so default evaluation would
    /// fail; the fingerprint is the whole decision, with no fallback. Every other kind of challenge
    /// is refused.
    private func answer(_ challenge: URLAuthenticationChallenge, task: URLSessionTask?,
                        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if let trust = space.serverTrust, matchesPin(trust) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        lock.lock()
        trustRejections += 1
        lock.unlock()
        if let task {
            exchange(for: task)?.rejectedTrust = true
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    private func matchesPin(_ trust: SecTrust) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return false }
        var hasher = SHA256Stream()
        hasher.update(SecCertificateCopyData(leaf) as Data)
        return Self.constantTimeEqual(hasher.finalizeHex(), fingerprint)
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8)
        let right = Array(b.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }

    /// A second check after LocalEndpoint, here where every request passes.
    private static func isPrivateHTTPS(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let port = url.port, let port16 = UInt16(exactly: port),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, components.user == nil, components.password == nil else { return false }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return LocalEndpoint(host: bare, port: port16) != nil
    }

    private static func transportError(_ error: Error) -> Error {
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
            return HelperError.untrusted
        case .cancelled:
            return HelperError.unreachable
        default:
            // The session refuses Low Data Mode itself, and says so here.
            return Unreachable(constrained: urlError.networkUnavailableReason == .constrained)
        }
    }

    /// URLSession does not say when Local Network access is what stopped a request, but a
    /// connection to the same address does: it waits, naming that reason, before sending anything.
    /// A satisfied path is given up on at once, so no connection to the PC is completed.
    private static func localNetworkDenied(_ url: URL?) async -> Bool {
        guard let url, let rawPort = url.port, let port16 = UInt16(exactly: rawPort),
              let port = NWEndpoint.Port(rawValue: port16),
              let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host else { return false }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.prohibitExpensivePaths = true
        parameters.prohibitConstrainedPaths = true
        let connection = NWConnection(host: NWEndpoint.Host(bare), port: port, using: parameters)
        let queue = DispatchQueue(label: "com.kaichuan.losslessgallery.local-network-check")
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let verdict = ProbeVerdict(continuation)
            func finish(_ denied: Bool) {
                verdict.give(denied)
                connection.cancel()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .setup:
                    return
                case .preparing:
                    guard let path = connection.currentPath else { return }
                    if path.status == .satisfied {
                        finish(false)
                    } else if path.unsatisfiedReason == .localNetworkDenied {
                        finish(true)
                    }
                case .waiting:
                    finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
                case .cancelled:
                    verdict.give(false)
                    connection.stateUpdateHandler = nil
                default:
                    finish(false)
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) {
                finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
            }
        }
    }
}

/// A transport failure on its way to becoming `HelperError.unreachable`, once `send` has looked for a reason.
private struct Unreachable: Error {
    let constrained: Bool
}

/// Resumes its continuation with the first answer only; the probe's handlers may give several.
private final class ProbeVerdict: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func give(_ denied: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: denied)
    }
}

/// One request in flight. Created before the task starts, then touched only on the session's queue.
private final class Exchange {
    let continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>
    let sink: PinnedSession.Sink?
    var write: ((Data) throws -> Void)?
    var response: HTTPURLResponse?
    var body = Data()
    var failure: Error?
    var rejectedTrust = false
    /// The session's count of refused certificates when this request started; any rise means this
    /// request may have met one.
    let rejectionsBefore: Int

    init(continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>, sink: PinnedSession.Sink?,
         rejectionsBefore: Int) {
        self.continuation = continuation
        self.sink = sink
        self.rejectionsBefore = rejectionsBefore
    }
}
