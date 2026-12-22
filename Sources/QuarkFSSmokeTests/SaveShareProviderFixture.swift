import Foundation
import ObjectiveC
import QuarkFSCore

/// What a recorded request asks for. It is recognised only if every part of it
/// is exactly what ADR 0006 allows, so each save-share test also checks method,
/// address, query, headers and policies of all the requests it causes.
enum SaveShareEndpoint: Sendable, Equatable {
    case member
    case accountInfo
    case list(parent: String, page: Int, size: Int)

    private static let headers = [
        "User-Agent": RuntimeConfiguration.quarkClientUserAgent,
        "Accept": "application/json, text/plain, */*",
        "Origin": "https://pan.quark.cn",
        "Referer": "https://pan.quark.cn/",
    ]
    private static let drive: Set = ["pr=ucpro", "fr=pc", "uc_param_str="]
    private static let listing = drive.union(["_fetch_total=1", "_fetch_sub_dirs=0", "_sort=file_type%3Aasc%2Cupdated_at%3Adesc",
                                              "fetch_all_file=1", "fetch_risk_file_name=1"])

    init?(_ request: URLRequest) {
        guard request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData, !request.httpShouldHandleCookies, let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "https",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let query = parts.percentEncodedQuery else { return nil }
        var sent = request.allHTTPHeaderFields ?? [:]
        guard let cookie = sent.removeValue(forKey: "Cookie"), !cookie.isEmpty, sent == Self.headers else { return nil }
        let items = query.split(separator: "&", omittingEmptySubsequences: false).map(String.init), fields = Set(items)
        guard fields.count == items.count else { return nil }
        switch (parts.host, parts.percentEncodedPath) {
        case ("drive-pc.quark.cn", "/1/clouddrive/member"):
            guard fields == Self.drive.union(["fetch_subscribe=true", "fetch_identity=true"]) else { return nil }
            self = .member
        case ("pan.quark.cn", "/account/info"):
            guard fields == ["fr=pc", "platform=pc"] else { return nil }
            self = .accountInfo
        case ("drive-pc.quark.cn", "/1/clouddrive/file/sort"):
            var values = [String: String]()
            for item in fields.subtracting(Self.listing) {
                guard let equals = item.firstIndex(of: "=") else { return nil }
                values[String(item[..<equals])] = String(item[item.index(after: equals)...])
            }
            guard fields.isSuperset(of: Self.listing), fields.count == Self.listing.count + 3, values.count == 3,
                  let parent = values["pdir_fid"], let page = values["_page"].flatMap(Int.init),
                  let size = values["_size"].flatMap(Int.init) else { return nil }
            self = .list(parent: parent, page: page, size: size)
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
    private var requests = [URLRequest](), interrupted = 0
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
    /// Requests of any save-share test that were not exactly one of the three allowed reads.
    static var strayRequests: Int { registry.withLock { stray } }
    static func strayed() { registry.withLock { stray += 1 } }

    fileprivate func reply(to endpoint: SaveShareEndpoint, _ request: URLRequest) async throws -> SaveShareFixtureResponse {
        lock.withLock { requests.append(request) }
        return try await Self.$cookie.withValue(request.value(forHTTPHeaderField: "Cookie")) { try await answer(endpoint) }
    }
    fileprivate func wasInterrupted() { lock.withLock { interrupted += 1 } }
    /// The Cookie header of every request, in order of arrival.
    var cookies: [String] { lock.withLock { requests.map { $0.value(forHTTPHeaderField: "Cookie") ?? "" } } }
    var endpoints: [SaveShareEndpoint] { lock.withLock { requests.compactMap(SaveShareEndpoint.init) } }
    /// Loads that the client ended before the fixture had delivered everything.
    var interruptions: Int { lock.withLock { interrupted } }
}

extension SaveShareProviderClient {
    typealias Offline = SaveShareStub.Answer
    convenience init(offline: @escaping Offline) { self.init(configuration: SaveShareStub(offline).configuration) }
}

/// Notes the configuration of each session that is ended while it exists. Only
/// that closes the connections; a session that is just released leaves them open.
final class SaveShareSessionEnds: @unchecked Sendable {
    private let lock = NSLock(), method: Method, original: IMP
    private var configurations = [URLSessionConfiguration]()

    init() {
        let selector = #selector(URLSession.invalidateAndCancel)
        method = class_getInstanceMethod(object_getClass(URLSession(configuration: .ephemeral)), selector)!
        original = method_getImplementation(method)
        let proceed = unsafeBitCast(original, to: (@convention(c) (URLSession, Selector) -> Void).self)
        let note: @convention(block) (URLSession) -> Void = { [weak self] session in
            if let self { self.lock.withLock { self.configurations.append(session.configuration) } }
            proceed(session, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(note))
    }
    deinit { method_setImplementation(method, original) }
    func ended(where matches: (URLSessionConfiguration) -> Bool) -> URLSessionConfiguration? { lock.withLock { configurations.first(where: matches) } }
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
        guard let endpoint = SaveShareEndpoint(request), let stub = SaveShareStub.owner(of: self) else {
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
