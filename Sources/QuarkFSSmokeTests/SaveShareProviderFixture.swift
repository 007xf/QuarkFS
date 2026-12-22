import Foundation
import ObjectiveC
import QuarkFSCore

/// Waits until something happens in another task, at most two seconds.
func eventually(_ condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now.advanced(by: .seconds(2))
    while !condition() {
        if ContinuousClock.now >= end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// What a recorded request asks for. It is recognised only if every part of it
/// is exactly what ADR 0006 allows, so each save-share test also checks method,
/// address, query, headers and policies of all the requests it causes.
enum SaveShareEndpoint: Sendable, Equatable {
    case member
    case accountInfo
    case list(parent: String, page: Int, size: Int)
    case shareToken(id: String, passcode: String)
    case shareDetail(id: String, token: String, parent: String, page: Int)
    case task(id: String, poll: Int)
    /// The two writes. `name` is what is sent, not what the user typed.
    case createFolder(parent: String, name: String)
    case save(share: String, token: String, ids: [String], tokens: [String], destination: String)

    /// Strings are equal in any Unicode form of the same text; a request is not.
    static func == (a: Self, b: Self) -> Bool { a.bytes == b.bytes }
    private var bytes: [[UInt8]] {
        let parts: [String] = switch self {
        case .member: ["member"]
        case .accountInfo: ["accountInfo"]
        case let .list(parent, page, size): ["list", parent, String(page), String(size)]
        case let .shareToken(id, passcode): ["shareToken", id, passcode]
        case let .shareDetail(id, token, parent, page): ["shareDetail", id, token, parent, String(page)]
        case let .task(id, poll): ["task", id, String(poll)]
        case let .createFolder(parent, name): ["createFolder", parent, name]
        case let .save(share, token, ids, tokens, destination): ["save", share, token, destination, String(ids.count)] + ids + tokens
        }
        return parts.map { Array($0.utf8) }
    }

    private static let headers = [
        "User-Agent": RuntimeConfiguration.quarkClientUserAgent,
        "Accept": "application/json, text/plain, */*",
        "Origin": "https://pan.quark.cn",
        "Referer": "https://pan.quark.cn/",
    ]
    private static let drive: Set = ["pr=ucpro", "fr=pc", "uc_param_str="]
    private static let listing = drive.union(["_fetch_total=1", "_fetch_sub_dirs=0", "_sort=file_type%3Aasc%2Cupdated_at%3Adesc",
                                              "fetch_all_file=1", "fetch_risk_file_name=1"])
    private static let sharing = drive.union(["_fetch_banner=0", "_fetch_share=0", "_fetch_total=1", "_size=50", "_sort=file_type%3Aasc%2Cfile_name%3Aasc",
                                              "fetch_relate_conversation=0", "force=0", "ver=2"])

    /// The values of exactly these names next to exactly these fixed fields.
    private static func values(_ names: Set<String>, _ fields: Set<String>, besides fixed: Set<String>) -> [String: String]? {
        guard fields.isSuperset(of: fixed), fields.count == fixed.count + names.count else { return nil }
        var values = [String: String]()
        for item in fields.subtracting(fixed) {
            guard let equals = item.firstIndex(of: "=") else { return nil }
            let raw = item[item.index(after: equals)...]
            // A server may read an unescaped "+" as a space.
            guard raw.utf8.allSatisfy({ UInt8(ascii: "%") == $0 || Character(UnicodeScalar($0)).isLetter && $0 < 128
                || (48...57).contains($0) || "-._~".utf8.contains($0) }) else { return nil }
            values[String(item[..<equals])] = raw.removingPercentEncoding
        }
        return Set(values.keys) == names ? values : nil
    }
    /// A number as the client writes it, not in another form that means the same.
    private static func number(_ text: String?) -> Int? { text.flatMap(Int.init).flatMap { String($0) == text ? $0 : nil } }
    /// Foundation hands the body of a request to a `URLProtocol` as a stream, which can be read once.
    private static func body(_ request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return request.httpBody }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }

    /// The body without any other field. One that is unknown, or occurs twice, is lost in the value but not in the length.
    private static func exactly<T: Codable>(_ type: T.Type, _ body: Data) -> T? {
        guard let value = try? JSONDecoder().decode(type, from: body), (try? JSONEncoder().encode(value))?.count == body.count else { return nil }
        return value
    }

    /// `original` is the request as the client made it. In the other one the system has turned any body into a stream.
    init?(_ request: URLRequest, original: URLRequest?) {
        guard request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData, !request.httpShouldHandleCookies, let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "https",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let query = parts.percentEncodedQuery, let original, original.timeoutInterval == 120,
              original.allowsExpensiveNetworkAccess, original.allowsConstrainedNetworkAccess else { return nil }
        var sent = request.allHTTPHeaderFields ?? [:]
        guard let cookie = sent.removeValue(forKey: "Cookie"), !cookie.isEmpty else { return nil }
        let items = query.split(separator: "&", omittingEmptySubsequences: false).map(String.init), fields = Set(items)
        guard fields.count == items.count else { return nil }
        if request.httpMethod == "POST" {
            let isStreamed = request.httpBodyStream != nil
            guard parts.host == "drive-pc.quark.cn", fields == Self.drive, sent.removeValue(forKey: "Content-Type") == "application/json",
                  let body = Self.body(request) else { return nil }
            let length = sent.removeValue(forKey: "Content-Length")
            guard sent == Self.headers else { return nil }
            // A body given as data could be sent again by the system. The length of
            // a stream is not known to it, so a write has to say that itself.
            let isWrite = isStreamed && original.httpBodyStream != nil && original.httpBody == nil && length == String(body.count)
            switch parts.percentEncodedPath {
            case "/1/clouddrive/share/sharepage/token":
                // Not every system shows the length to a `URLProtocol`.
                guard [nil, String(body.count)].contains(length), let sent = Self.exactly([String: String].self, body), sent.count == 2,
                      let id = sent["pwd_id"], let passcode = sent["passcode"] else { return nil }
                self = .shareToken(id: id, passcode: passcode)
            case "/1/clouddrive/file":
                struct Folder: Codable { let pdir_fid: String, file_name: String, dir_path: String, dir_init_lock: Bool }
                guard isWrite, let sent = Self.exactly(Folder.self, body), sent.dir_path.isEmpty, !sent.dir_init_lock else { return nil }
                self = .createFolder(parent: sent.pdir_fid, name: sent.file_name)
            case "/1/clouddrive/share/sharepage/save":
                struct Save: Codable {
                    let fid_list: [String], fid_token_list: [String], to_pdir_fid: String, pwd_id: String, stoken: String, pdir_fid: String, scene: String
                }
                guard isWrite, let sent = Self.exactly(Save.self, body), sent.pdir_fid == "0", sent.scene == "link",
                      sent.fid_list.count == sent.fid_token_list.count else { return nil }
                self = .save(share: sent.pwd_id, token: sent.stoken, ids: sent.fid_list, tokens: sent.fid_token_list, destination: sent.to_pdir_fid)
            default: return nil
            }
            return
        }
        guard request.httpMethod == "GET", sent == Self.headers, Self.body(request) == nil else { return nil }
        switch (parts.host, parts.percentEncodedPath) {
        case ("drive-pc.quark.cn", "/1/clouddrive/member"):
            guard fields == Self.drive.union(["fetch_subscribe=true", "fetch_identity=true"]) else { return nil }
            self = .member
        case ("pan.quark.cn", "/account/info"):
            guard fields == ["fr=pc", "platform=pc"] else { return nil }
            self = .accountInfo
        case ("drive-pc.quark.cn", "/1/clouddrive/file/sort"):
            guard let values = Self.values(["pdir_fid", "_page", "_size"], fields, besides: Self.listing), let parent = values["pdir_fid"],
                  let page = Self.number(values["_page"]), let size = Self.number(values["_size"]) else { return nil }
            self = .list(parent: parent, page: page, size: size)
        case ("drive-pc.quark.cn", "/1/clouddrive/share/sharepage/detail"):
            guard let values = Self.values(["pwd_id", "stoken", "pdir_fid", "_page"], fields, besides: Self.sharing), let id = values["pwd_id"],
                  let token = values["stoken"], let parent = values["pdir_fid"], let page = Self.number(values["_page"]) else { return nil }
            self = .shareDetail(id: id, token: token, parent: parent, page: page)
        case ("drive-pc.quark.cn", "/1/clouddrive/task"):
            guard let values = Self.values(["task_id", "retry_index"], fields, besides: Self.drive), let id = values["task_id"],
                  let poll = Self.number(values["retry_index"]) else { return nil }
            self = .task(id: id, poll: poll)
        default: return nil
        }
    }
}

struct SaveShareFixtureResponse: Sendable {
    struct Challenge: Sendable { let method: String; var proxy = false }
    var status: Int
    var chunks: [Data]
    var setCookie: [String]
    var headers: [String: String] = [:]
    var redirect: URL?
    /// Runs between the redirect and the 302 itself, which the system delivers
    /// only after the body has ended.
    var beforeRefusedRedirect: (@Sendable () async -> Void)?
    var challenge: Challenge?
    /// The system asks for the body again before the answer, as it does when a
    /// server refuses an HTTP/2 stream.
    var asksForBodyAgain = false
    /// An interim answer with this status comes before the answer.
    var interim: Int?
    /// The connection breaks after the last chunk.
    var breaks = false
    /// Runs before the chunk with this index is delivered.
    var beforeChunk: (@Sendable (Int) async -> Void)?

    init(status: Int, body: Data, setCookie: [String] = []) {
        self.init(status: status, chunks: [body], setCookie: setCookie)
    }
    init(status: Int, chunks: [Data], setCookie: [String] = []) {
        self.status = status; self.chunks = chunks; self.setCookie = setCookie
    }
}

/// One fake provider. Several exist at the same time, so each has its own
/// subclass of the `URLProtocol`, which tells whose request it is.
final class SaveShareStub: @unchecked Sendable {
    typealias Answer = @Sendable (SaveShareEndpoint) async throws -> SaveShareFixtureResponse
    /// The Cookie header of the request that is being answered.
    @TaskLocal static var cookie: String?
    private static let registry = NSLock()
    nonisolated(unsafe) private static var stubs = [ObjectIdentifier: SaveShareStub]()
    nonisolated(unsafe) private static var stray = 0

    private let lock = NSLock()
    private let answer: Answer
    private var requests = [(endpoint: SaveShareEndpoint, cookie: String)](), interrupted = 0, bodies = 0
    /// Everything in it that could add to a request must be overruled.
    let configuration = URLSessionConfiguration.ephemeral

    init(_ answer: @escaping Answer) {
        self.answer = answer
        let own: AnyClass = objc_allocateClassPair(SaveShareStubProtocol.self, "SaveShareStub-" + UUID().uuidString, 0)!
        objc_registerClassPair(own)
        configuration.protocolClasses = [own]
        configuration.httpAdditionalHeaders = ["X-Added": "1", "Cookie": "added=1"]
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.waitsForConnectivity = true
        for domain in ["drive-pc.quark.cn", "pan.quark.cn"] {
            configuration.httpCookieStorage?.setCookie(HTTPCookie(properties: [.name: "stored", .value: "1", .domain: domain, .path: "/"])!)
        }
        Self.registry.withLock { Self.stubs[ObjectIdentifier(own)] = self }
    }
    fileprivate static func owner(of load: SaveShareStubProtocol) -> SaveShareStub? {
        registry.withLock { object_getClass(load).flatMap { stubs[ObjectIdentifier($0)] } }
    }
    /// Requests of any save-share test that were not exactly one of the allowed ones.
    static var strayRequests: Int { registry.withLock { stray } }
    static func strayed() { registry.withLock { stray += 1 } }

    fileprivate func reply(to endpoint: SaveShareEndpoint, _ request: URLRequest) async throws -> SaveShareFixtureResponse {
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        lock.withLock { requests.append((endpoint, cookie)) }
        return try await Self.$cookie.withValue(cookie) { try await answer(endpoint) }
    }
    fileprivate func wasInterrupted() { lock.withLock { interrupted += 1 } }
    fileprivate func gotBodyAgain() { lock.withLock { bodies += 1 } }
    /// How often the client gave out the body of a request once more.
    var repeatedBodies: Int { lock.withLock { bodies } }
    /// The Cookie header of every request, in order of arrival.
    var cookies: [String] { lock.withLock { requests.map(\.cookie) } }
    var endpoints: [SaveShareEndpoint] { lock.withLock { requests.map(\.endpoint) } }
    /// Loads that the client ended before the fixture had delivered everything.
    var interruptions: Int { lock.withLock { interrupted } }
}

extension SaveShareProviderClient {
    typealias Offline = SaveShareStub.Answer
    convenience init(offline: @escaping Offline) { self.init(configuration: SaveShareStub(offline).configuration) }
}

/// Notes each session that makes a request, or is ended, while it exists. Only
/// that end closes the connections; a session that is just released leaves them open.
final class SaveShareSessionEnds: @unchecked Sendable {
    private typealias Note = (session: URLSession, configuration: URLSessionConfiguration)
    private let lock = NSLock(), end: Method, ask: Method, originalEnd: IMP, originalAsk: IMP
    private var ends = [Note](), requests = [Note]()

    init() {
        let own: AnyClass? = object_getClass(URLSession(configuration: .ephemeral))
        let endSelector = #selector(URLSession.invalidateAndCancel)
        let askSelector = #selector(URLSession.dataTask(with:) as (URLSession) -> (URLRequest) -> URLSessionDataTask)
        end = class_getInstanceMethod(own, endSelector)!; ask = class_getInstanceMethod(own, askSelector)!
        originalEnd = method_getImplementation(end); originalAsk = method_getImplementation(ask)
        let proceed = unsafeBitCast(originalEnd, to: (@convention(c) (URLSession, Selector) -> Void).self)
        let task = unsafeBitCast(originalAsk, to: (@convention(c) (URLSession, Selector, NSURLRequest) -> Unmanaged<URLSessionDataTask>).self)
        let noteEnd: @convention(block) (URLSession) -> Void = { [weak self] session in
            if let self { self.lock.withLock { self.ends.append((session, session.configuration)) } }
            proceed(session, endSelector)
        }
        let noteAsk: @convention(block) (URLSession, NSURLRequest) -> Unmanaged<URLSessionDataTask> = { [weak self] session, request in
            if let self { self.lock.withLock { self.requests.append((session, session.configuration)) } }
            return task(session, askSelector, request)
        }
        method_setImplementation(end, imp_implementationWithBlock(noteEnd)); method_setImplementation(ask, imp_implementationWithBlock(noteAsk))
    }
    deinit { method_setImplementation(end, originalEnd); method_setImplementation(ask, originalAsk) }
    func ended(where matches: (URLSessionConfiguration) -> Bool) -> URLSessionConfiguration? { lock.withLock { ends.map(\.configuration).first(where: matches) } }
    func count(where matches: (URLSessionConfiguration) -> Bool) -> Int { lock.withLock { ends.filter { matches($0.configuration) }.count } }
    /// The number of requests, if each had a session to itself and all of these are ended.
    func alone(where matches: (URLSessionConfiguration) -> Bool) -> Int? {
        lock.withLock {
            let own = requests.filter { matches($0.configuration) }.map { ObjectIdentifier($0.session) }
            return Set(own).count == own.count && Set(own).isSubset(of: ends.map { ObjectIdentifier($0.session) }) ? own.count : nil
        }
    }
}

/// Hears what the client decided about a challenge.
private final class SaveShareChallengeSender: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
    private let proceed: () -> Void
    init(_ proceed: @escaping () -> Void) { self.proceed = proceed }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { proceed() }
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

class SaveShareStubProtocol: URLProtocol {
    private var work: Task<Void, Never>?
    private var loop: CFRunLoop?
    private var finished = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        loop = CFRunLoopGetCurrent()
        guard let endpoint = SaveShareEndpoint(request, original: task?.originalRequest), let stub = SaveShareStub.owner(of: self) else {
            SaveShareStub.strayed(); finished = true
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        work = Task { [self, request] in
            do {
                let response = try await stub.reply(to: endpoint, request)
                if response.challenge != nil { await onLoop { self.challenge(response) } } else { await deliver(response) }
            } catch {
                await onLoop { self.finished = true; self.client?.urlProtocol(self, didFailWithError: error) }
            }
        }
    }
    override func stopLoading() {
        work?.cancel()
        if !finished { finished = true; SaveShareStub.owner(of: self)?.wasInterrupted() }
    }

    /// `URLProtocolClient` must be called on the thread that started the load.
    private func onLoop(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
                if !self.finished { body() }
                done.resume()
            }
            CFRunLoopWakeUp(loop)
        }
    }
    private func head(_ response: SaveShareFixtureResponse) -> HTTPURLResponse {
        // Without a type Foundation holds the answer back until it has seen enough of the body to guess one.
        var fields = response.headers.merging(["Content-Type": "application/json"]) { own, _ in own }
        // Foundation hands several Set-Cookie headers over as one, joined like this.
        if !response.setCookie.isEmpty { fields["Set-Cookie"] = response.setCookie.joined(separator: ", ") }
        return HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: fields)!
    }
    private func deliver(_ response: SaveShareFixtureResponse) async {
        if response.asksForBodyAgain, let task, let delegate = task.delegate {
            let body: InputStream? = await withCheckedContinuation { answer in
                // Without an own answer of the delegate the system would take the body from the request.
                if delegate.urlSession?(.shared, task: task, needNewBodyStream: { answer.resume(returning: $0) }) == nil {
                    answer.resume(returning: InputStream(data: Data()))
                }
            }
            if body != nil { SaveShareStub.owner(of: self)?.gotBodyAgain() }
        }
        if let status = response.interim, let task {
            // The system does not ask a `URLProtocol` for these.
            task.delegate?.urlSession?(.shared, task: task, didReceiveInformationalResponse:
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if let target = response.redirect {
            // Without this call the redirect delegate is never asked.
            await onLoop { self.client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: self.head(response)) }
            await response.beforeRefusedRedirect?()
        }
        await onLoop { self.client?.urlProtocol(self, didReceive: self.head(response), cacheStoragePolicy: .notAllowed) }
        for (index, chunk) in response.chunks.enumerated() {
            await response.beforeChunk?(index)
            await onLoop { self.client?.urlProtocol(self, didLoad: chunk) }
        }
        await onLoop {
            self.finished = true
            if response.breaks { self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
            else { self.client?.urlProtocolDidFinishLoading(self) }
        }
    }

    private func challenge(_ response: SaveShareFixtureResponse) {
        guard let asked = response.challenge else { return }
        let space = asked.proxy
            ? URLProtectionSpace(proxyHost: "proxy.invalid", port: 3128, type: NSURLProtectionSpaceHTTPSProxy, realm: nil, authenticationMethod: asked.method)
            : URLProtectionSpace(host: request.url!.host!, port: 443, protocol: "https", realm: nil, authenticationMethod: asked.method)
        // A certificate is judged before there is any answer.
        let failure = asked.method == NSURLAuthenticationMethodServerTrust ? nil : head(response)
        let sender = SaveShareChallengeSender { [self] in work = Task { await deliver(response) } }
        client?.urlProtocol(self, didReceive: URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                                        failureResponse: failure, error: nil, sender: sender))
    }
}
