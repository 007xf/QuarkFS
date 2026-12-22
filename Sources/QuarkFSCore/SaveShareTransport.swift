import Foundation

/// The provider reads of this entry (ADR 0006, section 2). The list is closed:
/// neither a request nor a provider answer can supply an address or a query name.
/// Paths and names of `list`, the two `share` reads and `task` are those that the
/// provider's web page was measured to use. It sends the `share` reads to another
/// host; that this one answers them is known from the code of other clients only.
enum SaveShareEndpoint: Sendable, Equatable {
    case member
    case accountInfo
    case list(parent: String, page: Int, size: Int)
    case shareToken(id: String, passcode: String)
    case shareDetail(id: String, token: String, parent: String, page: Int)
    /// `poll` is the number of times that this task was asked for before.
    case task(id: String, poll: Int)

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
            // The web page asks for a folder of a share with exactly these.
            query = [("_fetch_banner", "0"), ("_fetch_share", "0"), ("_fetch_total", "1"), ("_page", String(page)),
                     ("_size", String(Self.sharePageSize)), ("_sort", "file_type:asc,file_name:asc"), ("fetch_relate_conversation", "0"),
                     ("force", "0"), ("fr", "pc"), ("pdir_fid", parent), ("pr", "ucpro"), ("pwd_id", id), ("stoken", token),
                     ("uc_param_str", ""), ("ver", "2")]
        case let .task(id, poll):
            (parts.host, parts.path) = ("drive-pc.quark.cn", "/1/clouddrive/task")
            query = [("fr", "pc"), ("pr", "ucpro"), ("retry_index", String(poll)), ("task_id", id), ("uc_param_str", "")]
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

/// The two requests that change something in the drive; there is no third.
/// `save` has the fields with which the web page saves single entries of a share.
package enum SaveShareWrite: Sendable {
    package struct Item: Sendable {
        let id: String, token: String
        package init(id: String, token: String) { self.id = id; self.token = token }
    }
    case createFolder(parent: String, name: String)
    case save(share: String, token: String, items: [Item], destination: String)

    fileprivate var url: URL? {
        let path = if case .createFolder = self { "file" } else { "share/sharepage/save" }
        return URL(string: "https://drive-pc.quark.cn/1/clouddrive/" + path + "?fr=pc&pr=ucpro&uc_param_str=")
    }
    fileprivate func body() throws -> Data {
        struct Folder: Encodable { let pdir_fid: String, file_name: String, dir_path = "", dir_init_lock = false }
        struct Save: Encodable {
            let fid_list: [String], fid_token_list: [String], to_pdir_fid: String, pwd_id: String, stoken: String
            // Everything that is saved lies at the top of the share.
            let pdir_fid = "0", scene = "link"
        }
        switch self {
        case let .createFolder(parent, name):
            return try JSONEncoder().encode(Folder(pdir_fid: parent, file_name: SaveShareName.encodeFileName(name)))
        case let .save(share, token, items, destination):
            return try JSONEncoder().encode(Save(fid_list: items.map(\.id), fid_token_list: items.map(\.token), to_pdir_fid: destination,
                                                 pwd_id: share, stoken: token))
        }
    }
}
/// A write with everything done that can fail before it is sent.
package struct SaveShareSealedWrite: Sendable { fileprivate let request: URLRequest, body: Data }

struct SaveShareHTTPAnswer: Sendable {
    let status: Int
    let setCookie: [String]
    /// Nil if the body was larger than allowed.
    let body: Data?
}

/// Sends one allow-listed request and returns its answer. Nothing that Foundation
/// or the provider says about a failure leaves this type.
///
/// The system repeats some requests by itself, up to three times: a GET whose
/// connection closes without an answer, and any request whose HTTP/2 stream the
/// server refuses unprocessed. It also goes on with a body on a new connection if
/// the server has offered that. That does no harm to a read, but a write goes out
/// once only, so `sendOnce` gives the system nothing that it could repeat.
final class SaveShareTransport: Sendable {
    private let session: URLSession

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: SaveShareProviderClient.hardenedConfiguration(from: configuration))
    }
    deinit { session.invalidateAndCancel() }

    func send(_ endpoint: SaveShareEndpoint, cookie: String, limit: Int) async throws -> SaveShareHTTPAnswer {
        var request = try Self.request(endpoint.url, cookie: cookie)
        if let body = try endpoint.body() {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await Self.answer(to: request, in: session, limit: limit)
    }

    static func seal(_ write: SaveShareWrite, cookie: String) throws -> SaveShareSealedWrite {
        let body = try write.body()
        var request = try request(write.url, cookie: cookie)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        return SaveShareSealedWrite(request: request, body: body)
    }
    /// A body given as a stream can be read once; `SaveShareExchange` gives out no
    /// second one. The connection is new, because one that was kept may already
    /// be closed at the other end, and the write would be lost with it.
    func sendOnce(_ write: SaveShareSealedWrite, limit: Int) async throws -> SaveShareHTTPAnswer {
        let own = URLSession(configuration: session.configuration)
        defer { own.invalidateAndCancel() }
        var request = write.request
        request.httpBodyStream = InputStream(data: write.body)
        return try await Self.answer(to: request, in: own, limit: limit)
    }

    private static func request(_ url: URL?, cookie: String) throws -> URLRequest {
        // Foundation cuts a header value at the first character outside ASCII
        // and drops one with a line break: the request would go out with a
        // damaged sign-in, or with none.
        guard let url, !cookie.isEmpty, cookie.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else {
            throw SaveShareFailure(.unknownCause)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpShouldHandleCookies = false
        // Longer than any part of an operation, so that only those limits decide.
        // By itself the system gives up after 60 s without data.
        request.timeoutInterval = 120
        // One fixed profile, never changed after a refusal (ADR 0006, section 6).
        request.setValue(RuntimeConfiguration.quarkClientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://pan.quark.cn", forHTTPHeaderField: "Origin")
        request.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        return request
    }
    private static func answer(to request: URLRequest, in session: URLSession, limit: Int) async throws -> SaveShareHTTPAnswer {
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

    /// Asked only for a body that was given as a stream, and only to send it again.
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        finish(.failure(SaveShareFailure(.unknownCause)))
        completionHandler(nil)
    }

    /// After "104 Upload Resumption Supported" the system would answer each break
    /// of the connection with another request, without asking and without end.
    /// If the break follows at once, one may still get out; it has no body, so it
    /// cannot be the write once more.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceiveInformationalResponse response: HTTPURLResponse) {
        if response.statusCode == 104 { finish(.failure(SaveShareFailure(.unknownCause))) }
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
