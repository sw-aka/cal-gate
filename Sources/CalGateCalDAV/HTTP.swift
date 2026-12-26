import Foundation

public struct HTTPRequest: Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse {
    public var status: Int
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data
    /// The final URL after redirects.
    public var url: URL

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(), url: URL) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        self.body = body
        self.url = url
    }

    public var ok: Bool { (200..<300).contains(status) }
}

/// Synchronous HTTP. The engine already runs store calls on its own queue, so blocking is fine there.
public protocol HTTPTransport: AnyObject {
    func send(_ request: HTTPRequest) throws -> HTTPResponse
}

public enum HTTPError: Error, Equatable {
    case transport(String)
    /// The request certainly never left this Mac, so a write was not made.
    case notSent(String)
}

/// URLSession transport. Redirects keep the method, body and headers (WebDAV methods must survive a redirect),
/// but only to the same scheme, host and port, so credentials never go to another server or over plain http.
public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionDataDelegate {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Largest answer taken, after unpacking. A few MB of gzip can unpack to more than the Mac's memory.
    var maxAnswerBytes = 64 * 1024 * 1024
    private struct TooLarge: LocalizedError { var errorDescription: String? { "the answer is too large" } }
    private struct Answer {
        var body = Data()
        var tooLarge = false
        let completion: (Data?, URLResponse?, Error?) -> Void
    }
    /// What has arrived for each task.
    private var answers: [Int: Answer] = [:]

    /// Tasks that began to send a request.
    private var started: Set<Int> = []
    private let lock = NSLock()

    /// Failures from before there is a connection to send on. Any other code, a timeout or a lost connection among them,
    /// can also come after the server got the request.
    static let beforeSending: Set<URLError.Code> = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
        .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection,
    ]

    public override init() {}

    public func send(_ request: HTTPRequest) throws -> HTTPResponse {
        var r = URLRequest(url: request.url)
        r.httpMethod = request.method
        r.httpBody = request.body
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        let done = DispatchSemaphore(value: 0)
        var result: Result<HTTPResponse, Error> = .failure(HTTPError.transport("no response"))
        let task = limitedTask(with: r) { data, response, error in
            if let error {
                result = .failure((error as? URLError) ?? HTTPError.transport(error.localizedDescription))
            } else if let http = response as? HTTPURLResponse {
                let headers = Dictionary(http.allHeaderFields.compactMap { k, v -> (String, String)? in
                    guard let k = k as? String else { return nil }
                    return (k, "\(v)")
                }, uniquingKeysWith: { $1 })
                result = .success(HTTPResponse(status: http.statusCode, headers: headers, body: data ?? Data(), url: http.url ?? request.url))
            }
            done.signal()
        }
        task.resume()
        if done.wait(timeout: .now() + 40) == .timedOut {
            task.cancel()
            throw HTTPError.transport("timed out")
        }
        let sending = lock.withLock { started.remove(task.taskIdentifier) != nil }
        do { return try result.get() } catch let error as URLError {
            throw !sending && Self.beforeSending.contains(error.code) ? HTTPError.notSent(error.localizedDescription) : .transport(error.localizedDescription)
        }
    }

    /// Like `session.dataTask(with:completionHandler:)`, which has no limit on the answer.
    private func limitedTask(with request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionTask {
        let task = session.dataTask(with: request)
        lock.withLock { answers[task.taskIdentifier] = Answer(completion: completion) }
        return task
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let fits = lock.withLock { () -> Bool in
            guard let answer = answers[id], !answer.tooLarge else { return false }
            guard answer.body.count + data.count <= maxAnswerBytes else {
                answers[id]?.tooLarge = true
                answers[id]?.body = Data()
                return false
            }
            return true
        }
        guard fits else { return dataTask.cancel() }
        lock.withLock { answers[id]?.body.append(data) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let answer = lock.withLock({ answers.removeValue(forKey: task.taskIdentifier) }) else { return }
        answer.completion(answer.body, task.response, answer.tooLarge ? TooLarge() : error)
    }

    /// Comes before the task's completion. The network can also go down, with one of the codes above, after a request was sent.
    public func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.transactionMetrics.contains(where: { $0.requestStartDate != nil }) else { return }
        lock.withLock { _ = started.insert(task.taskIdentifier) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest, let from = original.url, let target = request.url,
              DAVClient.sameOrigin(target, from) else {
            completionHandler(nil)
            return
        }
        var next = original
        next.url = target
        completionHandler(next)
    }
}
