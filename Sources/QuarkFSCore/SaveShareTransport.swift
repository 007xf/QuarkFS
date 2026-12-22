import Foundation

/// The provider reads of this entry (ADR 0006, section 2). The list is closed:
/// neither a request nor a provider answer can supply an address or a query name.
/// The two `share` reads are known from the code of other clients only. Their
/// addresses, names and page size are not verified against the provider.
enum SaveShareEndpoint: Sendable, Equatable {
    case member
    case accountInfo
    case list(parent: String, page: Int, size: Int)
    case shareToken(id: String, passcode: String)
    case shareDetail(id: String, token: String, parent: String, page: Int)

    static let sharePageSize = 50

    var url: URL? {
        var parts = URLComponents()
        let query: [(String, String)]
        parts.scheme = "https"
        // Names in the order in which the engine's url.Values.Encode sends them.
        switch self {
        case .member:
            (parts.host, parts.path) = ("drive-pc.quark.cn", "/1/clouddrive/member")
            query = [("fetch_identity", "true"), ("fetch_subscribe", "true"), ("fr", "pc"), ("pr", "ucpro"), ("uc_param_str", "")]
        case .accountInfo:
            (parts.host, parts.path) = ("pan.quark.cn", "/account/info")
            query = [("fr", "pc"), ("platform", "pc")]
        case let .list(parent, page, size):
            (parts.host, parts.path) = ("drive-pc.quark.cn", "/1/clouddrive/file/sort")
            query = [("_fetch_sub_dirs", "0"), ("_fetch_total", "1"), ("_page", String(page)), ("_size", String(size)),
                     ("_sort", "file_type:asc,updated_at:desc"), ("fetch_all_file", "1"), ("fetch_risk_file_name", "1"),
                     ("fr", "pc"), ("pdir_fid", parent), ("pr", "ucpro"), ("uc_param_str", "")]
        case .shareToken:
            (parts.host, parts.path) = ("drive-pc.quark.cn", "/1/clouddrive/share/sharepage/token")
            query = [("fr", "pc"), ("pr", "ucpro"), ("uc_param_str", "")]
        case let .shareDetail(id, token, parent, page):
            (parts.host, parts.path) = ("drive-pc.quark.cn", "/1/clouddrive/share/sharepage/detail")
            query = [("_fetch_banner", "0"), ("_fetch_share", "0"), ("_fetch_total", "1"), ("_page", String(page)),
                     ("_size", String(Self.sharePageSize)), ("_sort", "file_type:asc,updated_at:desc"), ("fr", "pc"),
                     ("pdir_fid", parent), ("pr", "ucpro"), ("pwd_id", id), ("stoken", token), ("uc_param_str", "")]
        }
        // `queryItems` would leave "+", ":" and "," as they are; the engine
        // escapes them, and a server may read "+" as a space.
        parts.percentEncodedQueryItems = query.map {
            URLQueryItem(name: $0.0, value: $0.1.addingPercentEncoding(withAllowedCharacters: Self.unreserved))
        }
        return parts.url
    }
    /// Asking for a share token is a POST that changes nothing in the drive.
    func body() throws -> Data? {
        guard case let .shareToken(id, passcode) = self else { return nil }
        return try JSONEncoder().encode(["pwd_id": id, "passcode": passcode])
    }
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

struct SaveShareHTTPAnswer: Sendable {
    let status: Int
    let setCookie: [String]
    /// Nil if the body was larger than allowed.
    let body: Data?
}

/// Sends one allow-listed read and returns its answer. Nothing that Foundation
/// or the provider says about a failure leaves this type.
///
/// Two repetitions happen inside the system and cannot be seen here: a GET whose
/// connection closes without an answer, and any request, also the POST, whose
/// HTTP/2 stream the server refuses unprocessed. They do no harm to a read. A
/// request that writes must not go through this type without an answer to them.
final class SaveShareTransport: Sendable {
    private let session: URLSession

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: SaveShareProviderClient.hardenedConfiguration(from: configuration))
    }
    deinit { session.invalidateAndCancel() }

    func send(_ endpoint: SaveShareEndpoint, cookie: String, limit: Int) async throws -> SaveShareHTTPAnswer {
        // Foundation cuts a header value at the first character outside ASCII
        // and drops one with a line break: the request would go out with a
        // damaged sign-in, or with none.
        guard let url = endpoint.url, cookie.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else {
            throw SaveShareFailure(.unknownCause)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpShouldHandleCookies = false
        // One fixed profile, never changed after a refusal (ADR 0006, section 6).
        request.setValue(RuntimeConfiguration.quarkClientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://pan.quark.cn", forHTTPHeaderField: "Origin")
        request.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        if let body = try endpoint.body() {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let task = session.dataTask(with: request), exchange = SaveShareExchange(task, limit: limit)
        task.delegate = exchange
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { exchange.start($0) }
        } onCancel: {
            exchange.finish(.failure(CancellationError()))
        }
    }
}

/// One request and its answer. The caller is resumed exactly once: by the
/// answer, by an error, or by cancellation, whichever comes first.
private final class SaveShareExchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Outcome = Result<SaveShareHTTPAnswer, Error>
    private let limit: Int
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var caller: CheckedContinuation<SaveShareHTTPAnswer, Error>?
    private var outcome: Outcome?
    private var response: HTTPURLResponse?
    private var body = Data()

    init(_ task: URLSessionTask, limit: Int) { self.task = task; self.limit = limit }

    func start(_ caller: CheckedContinuation<SaveShareHTTPAnswer, Error>) {
        let early: Outcome? = lock.withLock {
            if outcome == nil { self.caller = caller; task?.resume() }
            return outcome
        }
        if let early { caller.resume(with: early) }
    }
    /// Later calls do nothing. Ends the transfer if it is still running.
    func finish(_ result: Outcome) {
        let (running, waiting) = lock.withLock { () -> (URLSessionTask?, CheckedContinuation<SaveShareHTTPAnswer, Error>?) in
            guard outcome == nil else { return (nil, nil) }
            outcome = result
            defer { task = nil; caller = nil; body = Data() }
            return (task, caller)
        }
        running?.cancel()
        waiting?.resume(with: result)
    }
    private func finish(_ head: HTTPURLResponse, body: Data?) {
        let cookies = head.value(forHTTPHeaderField: "Set-Cookie").map { [$0] } ?? []
        finish(.success(SaveShareHTTPAnswer(status: head.statusCode, setCookie: cookies, body: body)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // A refused redirect is delivered as an answer only after its body has ended.
        finish(response, body: Data())
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodDefault, NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
             NSURLAuthenticationMethodHTMLForm, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate:
            // Default handling would repeat the request, for Negotiate even
            // with the user's own Kerberos ticket.
            if !challenge.protectionSpace.isProxy(), let head = challenge.failureResponse as? HTTPURLResponse {
                finish(head, body: Data())
            } else {
                finish(.failure(SaveShareFailure(.unknownCause)))
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let head = response as? HTTPURLResponse else {
            finish(.failure(SaveShareFailure(.unknownCause)))
            return completionHandler(.cancel)
        }
        // The headers say all that is used of these, and their body may never end.
        // Foundation still holds every answer back until a byte of its body has
        // come, and longer if the type is missing or ambiguous: one that stalls
        // before that can only time out.
        if head.statusCode == 401 || (300...399).contains(head.statusCode) {
            finish(head, body: Data())
            return completionHandler(.cancel)
        }
        guard head.expectedContentLength <= Int64(limit) else {
            finish(head, body: nil)
            return completionHandler(.cancel)
        }
        lock.withLock { self.response = head }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let oversized: HTTPURLResponse? = lock.withLock {
            guard outcome == nil else { return nil }
            guard data.count <= limit - body.count else { return response }
            body.append(data)
            return nil
        }
        if let oversized { finish(oversized, body: nil) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (head, received) = lock.withLock { (response, body) }
        if error == nil, let head { finish(head, body: received) } else { finish(.failure(SaveShareFailure(.unknownCause))) }
    }
}
