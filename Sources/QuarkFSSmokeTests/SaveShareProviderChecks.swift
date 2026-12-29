import Foundation
import QuarkFSCore

struct ProviderCheck: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }

private let memberBody = #"{"code":0,"status":200,"data":{"total_capacity":90,"use_capacity":20}}"#
private let accountBody = #"{"success":true,"code":"OK","data":{"mobilekps":"sample-user"}}"#
private func listBody(_ folder: String = "f_1") -> String {
    #"{"code":0,"status":200,"data":{"list":[{"fid":"\#(folder)","dir":true,"file_name":"电影"}]}}"#
}
/// Not only characters that a query leaves as they are, and none that may come
/// back in another case or Unicode form.
private let shareID = "Share_0-1", passcode = #"A+1"\/&=密e\#u{301}"#, shareToken = "To+k/e=n&x=1%2B;密e\u{301}"
private let shareRequest = ["shareUrl": "https://pan.quark.cn/s/" + shareID, "passcode": passcode]
private let tokenBody = #"{"code":0,"status":200,"data":{"stoken":"\#(shareToken)","title":"星环战记"}}"#
private let shareBody = #"{"code":0,"status":200,"data":{"list":[{"fid":"s_1","dir":false,"file_name":"星环战记.mkv","size":10}]},"metadata":{"_total":1}}"#
private let tokenCall = SaveShareEndpoint.shareToken(id: shareID, passcode: passcode)
private let detailCall = SaveShareEndpoint.shareDetail(id: shareID, token: shareToken, parent: "0", page: 1)

private func json(_ text: String, _ status: Int = 200, setCookie: [String] = []) -> SaveShareFixtureResponse {
    .init(status: status, body: Data(text.utf8), setCookie: setCookie)
}
@Sendable private func healthy(_ endpoint: SaveShareEndpoint) -> SaveShareFixtureResponse {
    switch endpoint {
    case .member: json(memberBody)
    case .accountInfo: json(accountBody)
    case let .list(parent, _, _): json(listBody("in_" + parent))
    case .shareToken: json(tokenBody)
    case .shareDetail: json(shareBody)
    case .task, .createFolder, .save: json("{}", 500)
    }
}

/// The files of one support directory, as an app start opens them.
struct SaveShareTestFiles {
    let salt: URL, journal: SaveShareJournal, records: SaveShareRecords
    init(_ folder: URL, _ limits: SaveShareLimits = .init(), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, wall: @escaping @Sendable () -> Date = { Date() },
         report: @escaping @Sendable (SaveShareEntry.Event) -> Void = { _ in }) {
        salt = folder.appendingPathComponent("SaveShare-Salt.json")
        records = SaveShareRecords(file: folder.appendingPathComponent("SaveShare-Records.jsonl"), limits: limits, report: report)
        journal = SaveShareJournal(file: folder.appendingPathComponent("SaveShare-Journal.json"), records: records, limits: limits, now: now, wall: wall)
    }
}

/// The real chain from a request payload down to `URLSession`; only the
/// `URLProtocol` below it is a fixture.
final class ProviderRig {
    struct Reply { let ok: Bool, result: [String: Any], error: [String: Any] }
    static let token = String(repeating: "T", count: 43), cookie = "session=first; other=kept"
    let holder: SaveShareCookieHolder, session = SaveShareSession(token: token)
    let stub: SaveShareStub, processor: SaveShareProcessor, directory: URL
    /// Whether the Keychain has a sign-in, which is not asked of the holder.
    final class Credential: @unchecked Sendable { var isPresent: () throws -> Bool = { true } }
    let credential = Credential()

    /// With the directory of an earlier rig this one is the next launch.
    init(_ base: URL, at earlier: URL? = nil, limits adjust: (inout SaveShareLimits) -> Void = { _ in }, running: @escaping @Sendable () -> Bool = { false },
         refresh: @escaping @Sendable () -> Bool = { false }, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         wall: @escaping @Sendable () -> Date = { Date() }, report: @escaping @Sendable (SaveShareEntry.Event) -> Void = { _ in },
         renewed: @escaping SaveShareCookieHolder.Renewed = { _, _, _ in }, _ answer: @escaping SaveShareStub.Answer) throws {
        holder = SaveShareCookieHolder(renewed: renewed)
        directory = earlier ?? base.appendingPathComponent(UUID().uuidString)
        if earlier == nil { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        var limits = SaveShareLimits()
        limits.statusCache = 0
        adjust(&limits)
        stub = SaveShareStub(answer)
        let files = SaveShareTestFiles(directory, limits, now: now, wall: wall, report: report)
        processor = SaveShareProcessor(holder: holder, provider: SaveShareProviderClient(configuration: stub.configuration),
                                       saltFile: files.salt, journal: files.journal, records: files.records,
                                       credentialPresent: { [credential] in try credential.isPresent() }, webDAVRunning: running, refreshWebDAV: refresh, appVersion: { "fixture" }, limits: limits, now: now)
        holder.install(Self.cookie)
    }
    func call(_ op: String, _ params: [String: Any] = [:]) async throws -> Reply {
        let request: [String: Any] = ["protocolVersion": 1, "requestId": "r", "token": Self.token, "op": op, "params": params]
        let data = await processor.respond(try JSONSerialization.data(withJSONObject: request), session: session)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any], let ok = reply["ok"] as? Bool else {
            throw ProviderCheck("malformed reply")
        }
        return Reply(ok: ok, result: reply["result"] as? [String: Any] ?? [:], error: reply["error"] as? [String: Any] ?? [:])
    }
}
extension ProviderRig.Reply {
    /// The whole error object, so that nothing else can slip into it.
    func fails(_ kind: String, _ rest: [String: Any] = [:]) -> Bool {
        !ok && NSDictionary(dictionary: error) == NSDictionary(dictionary: rest.merging(["kind": kind]) { $1 })
    }
}

private func checkRequests(_ base: URL) async throws {
    let rig = try ProviderRig(base, healthy)
    let status = try await rig.call("status")
    try expect(status.ok && status.result["totalBytes"] as? Int == 90 && status.result["accountId"] is String, "status is answered from the provider")
    let list = try await rig.call("list_folders", ["parentFolderId": "f_2", "page": 3, "pageSize": 7])
    try expect((list.result["folders"] as? [[String: Any]])?.first?["folderId"] as? String == "in_f_2", "list_folders is answered from the provider")
    try expect(rig.stub.endpoints == [.member, .accountInfo, .list(parent: "f_2", page: 3, size: 7)], "exactly the three allowed reads were sent")
    try expect(rig.stub.cookies == [String](repeating: ProviderRig.cookie, count: 3), "each request carries the installed cookie unchanged")
}

private func checkShareRequests(_ base: URL) async throws {
    let rig = try ProviderRig(base, healthy)
    let share = try await rig.call("inspect_share", shareRequest)
    try expect(share.ok && share.result["shareId"] as? String == shareID, "inspect_share is answered from the provider")
    try expect(rig.stub.endpoints == [.accountInfo, tokenCall, detailCall, .member], "exactly the allowed reads were sent, passcode and token unchanged")
    try expect(rig.stub.cookies == [String](repeating: ProviderRig.cookie, count: 4), "each share request carries the installed cookie unchanged")
    let open = try ProviderRig(base, healthy)
    _ = try await open.call("inspect_share", ["shareUrl": "https://pan.quark.cn/s/" + shareID])
    try expect(open.stub.endpoints.dropFirst().first == .shareToken(id: shareID, passcode: ""), "a share without a passcode sends an empty one")

    let rotating = try ProviderRig(base) { endpoint in
        var response = healthy(endpoint)
        if endpoint == tokenCall { response.setCookie = ["session=second"] }
        if endpoint == detailCall { response.setCookie = ["listed=1"] }
        if endpoint == .member { response.setCookie = ["closed=1"] }
        return response
    }
    _ = try await rotating.call("inspect_share", shareRequest); _ = try await rotating.call("list_folders")
    try expect(rotating.stub.cookies == [String](repeating: ProviderRig.cookie, count: 4) + ["session=second; other=kept; listed=1; closed=1"],
               "each answer of an inspection rotates the cookie, for the next request")
}

/// The only request with a body: it goes out once, whatever the answer is.
private func checkShareTokenOnce(_ base: URL) async throws {
    let once: [SaveShareEndpoint] = [.accountInfo, tokenCall]
    // 307 and 308 ask the client to repeat the request with its body.
    for code in [301, 302, 303, 307, 308] {
        for target in ["https://drive-pc.quark.cn/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc&uc_param_str=", "https://elsewhere.invalid/"] {
            let rig = try ProviderRig(base) { endpoint in
                guard endpoint == tokenCall else { return healthy(endpoint) }
                var response = json("moved", code)
                response.redirect = URL(string: target)
                return response
            }
            let stray = SaveShareStub.strayRequests
            try expect(try await rig.call("inspect_share", shareRequest).fails("unknown_cause", ["httpStatus": code]), "a redirected token request is refused: \(code)")
            try expect(rig.stub.endpoints == once && SaveShareStub.strayRequests == stray, "a token request is not redirected: \(code)")
        }
    }
    let challenged = try ProviderRig(base) { endpoint in
        var response = healthy(endpoint)
        if endpoint == tokenCall { response = json("{}", 401); response.challenge = .init(method: NSURLAuthenticationMethodHTTPBasic) }
        return response
    }
    try expect(try await challenged.call("inspect_share", shareRequest).fails("not_signed_in"), "a challenged token request means signed out")
    try expect(challenged.stub.endpoints == once, "a challenged token request is sent once")

    let broken = try ProviderRig(base) { endpoint in
        if endpoint == tokenCall { throw URLError(.networkConnectionLost, userInfo: [NSLocalizedDescriptionKey: passcode]) }
        return healthy(endpoint)
    }
    try expect(try await broken.call("inspect_share", shareRequest).fails("unknown_cause"), "a broken token request is reported without details")
    try expect(broken.stub.endpoints == once, "a broken token request is not repeated")

    let off = try ProviderRig(base) { endpoint in
        if endpoint == tokenCall { try await Task.sleep(for: .seconds(60)) }
        return healthy(endpoint)
    }
    async let reply = off.call("inspect_share", shareRequest)
    try expect(await eventually { off.stub.endpoints == once }, "the token request is on its way")
    off.session.disable()
    try expect(try await reply.fails("entry_disabled"), "switch-off answers a running token request")
    try expect(await eventually { off.stub.interruptions == 1 }, "switch-off ends the token request")
}

func isHardened(_ own: URLSessionConfiguration) -> Bool {
    own.httpCookieStorage == nil && !own.httpShouldSetCookies && own.httpCookieAcceptPolicy == .never && own.urlCache == nil
        && own.urlCredentialStorage == nil && own.httpAdditionalHeaders == nil && !own.waitsForConnectivity
        && own.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData && hasUsualLimits(own)
}
/// A slow write that is given up is one whose outcome nobody knows.
private func hasUsualLimits(_ own: URLSessionConfiguration) -> Bool {
    let usual = URLSessionConfiguration.ephemeral
    return own.timeoutIntervalForRequest == usual.timeoutIntervalForRequest && own.timeoutIntervalForResource == usual.timeoutIntervalForResource
        && own.allowsExpensiveNetworkAccess && own.allowsConstrainedNetworkAccess && own.allowsCellularAccess
}
private func checkConfiguration(_: URL) async throws {
    let given = SaveShareStub({ healthy($0) }).configuration
    try expect(isHardened(SaveShareProviderClient.hardenedConfiguration(from: given)), "the session keeps and adds nothing")
    try expect(given.httpCookieStorage != nil && given.httpAdditionalHeaders != nil, "the given configuration is not changed")
}

private func checkRedirect(_ base: URL) async throws {
    for target in ["https://drive-pc.quark.cn/1/clouddrive/member", "https://elsewhere.invalid/"] {
        let rig = try ProviderRig(base) { endpoint in
            var response = json("moved", 302, setCookie: ["session=redirected"])
            response.redirect = URL(string: target)
            return endpoint == .member ? response : healthy(endpoint)
        }
        let stray = SaveShareStub.strayRequests
        try expect(try await rig.call("status").fails("unknown_cause", ["httpStatus": 302]), "a redirect is a refusal")
        try expect(rig.stub.endpoints == [.member] && SaveShareStub.strayRequests == stray, "a redirect is not followed")
        _ = try await rig.call("list_folders")
        try expect(rig.stub.cookies.allSatisfy { $0 == ProviderRig.cookie }, "a redirect sets no cookie")
    }
    let stalled = try ProviderRig(base, limits: { $0.statusTimeout = 3 }) { endpoint in
        var response = json("moved", 302)
        response.redirect = URL(string: "https://elsewhere.invalid/")
        response.beforeRefusedRedirect = { try? await Task.sleep(for: .seconds(60)) }
        return response
    }
    try expect(try await stalled.call("status").fails("unknown_cause", ["httpStatus": 302]), "a redirect whose body never ends is a refusal")
}

private func checkChallenge(_ base: URL) async throws {
    func rig(_ asked: SaveShareEndpoint, _ challenge: SaveShareFixtureResponse.Challenge, status: Int = 401) throws -> ProviderRig {
        try ProviderRig(base) { endpoint in
            guard endpoint == asked else { return healthy(endpoint) }
            var response = json(memberBody, status, setCookie: ["session=challenge"])
            response.challenge = challenge
            return response
        }
    }
    let list = SaveShareEndpoint.list(parent: "0", page: 1, size: 100)
    for method in [NSURLAuthenticationMethodDefault, NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                   NSURLAuthenticationMethodHTMLForm, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate] {
        let member = try rig(.member, .init(method: method))
        let signedOut = try await member.call("status")
        try expect(signedOut.ok && signedOut.result["signedIn"] as? Bool == false, "a challenged member request means signed out: " + method)
        try expect(member.stub.endpoints == [.member], "a challenged request is sent once: " + method)
    }
    let folders = try rig(list, .init(method: NSURLAuthenticationMethodHTTPBasic))
    try expect(try await folders.call("list_folders").fails("not_signed_in"), "a challenged listing means signed out")
    let account = try rig(.accountInfo, .init(method: NSURLAuthenticationMethodHTTPBasic))
    try expect(try await account.call("status").fails("unknown_cause", ["reason": "identity_unavailable"]), "a challenged account/info never means signed out")
    // The answer of a proxy is not the provider's.
    let proxy = try rig(.member, .init(method: NSURLAuthenticationMethodHTTPBasic, proxy: true), status: 407)
    try expect(try await proxy.call("status").fails("unknown_cause"), "a proxy challenge says nothing about the provider")
    _ = try await proxy.call("list_folders")
    try expect(proxy.stub.cookies.allSatisfy { $0 == ProviderRig.cookie }, "a proxy challenge sets no cookie")
    // Certificate checks stay with the system.
    let trust = try rig(.member, .init(method: NSURLAuthenticationMethodServerTrust), status: 200)
    try expect(try await trust.call("status").ok, "server trust keeps its default handling")
}

private func checkLimit(_ base: URL) async throws {
    let limit = 4_194_304, member = Data(memberBody.utf8)
    let full = member + Data(repeating: 32, count: limit - member.count)
    let exact = try ProviderRig(base) { $0 == .member ? .init(status: 200, body: full) : healthy($0) }
    try expect(try await exact.call("status").ok, "a body of exactly 4 MiB is accepted")

    final class Box: @unchecked Sendable { var stub: SaveShareStub?; var stoppedInTime = false }
    let box = Box()
    let over = try ProviderRig(base) { endpoint in
        guard endpoint == .member else { return healthy(endpoint) }
        var response = SaveShareFixtureResponse(status: 200, chunks: [full, Data([32]), Data(repeating: 32, count: 1 << 20)], setCookie: ["session=rotated"])
        response.beforeChunk = { if $0 == 2 { box.stoppedInTime = await eventually { box.stub?.interruptions == 1 } } }
        return response
    }
    box.stub = over.stub
    try expect(try await over.call("status").fails("unknown_cause", ["httpStatus": 200]), "a body above 4 MiB is refused")
    try expect(over.stub.endpoints == [.member], "no further call after an oversized body")
    try expect(await eventually { box.stoppedInTime }, "the transfer ends at the limit, not at the end of the body")
    _ = try await over.call("list_folders")
    try expect(over.stub.cookies.last == "session=rotated; other=kept", "an oversized answer still rotates the cookie")

    // A header says all that is used of these answers; their bodies never come.
    for (code, kind, rest) in [(401, "not_signed_in", [:]), (302, "unknown_cause", ["httpStatus": 302])] as [(Int, String, [String: Any])] {
        let stalled = try ProviderRig(base) { endpoint in
            guard endpoint == .list(parent: "0", page: 1, size: 100), SaveShareStub.cookie == ProviderRig.cookie else { return healthy(endpoint) }
            var response = json("{}", code, setCookie: ["session=stalled"])
            response.beforeChunk = { _ in try? await Task.sleep(for: .seconds(60)) }
            return response
        }
        let start = ContinuousClock.now
        try expect(try await stalled.call("list_folders").fails(kind, rest), "a stalled \(code) is still a \(code)")
        try expect(ContinuousClock.now - start < .seconds(2), "a stalled \(code) is answered at once")
        if code == 401 {
            _ = try await stalled.call("list_folders")
            try expect(stalled.stub.cookies.last == "session=stalled; other=kept", "a stalled 401 still rotates the cookie")
        }
    }

    let announced = try ProviderRig(base) { endpoint in
        guard endpoint == .member else { return healthy(endpoint) }
        var response = json(memberBody)
        response.headers = ["Content-Length": String(limit + 1)]
        response.beforeChunk = { _ in try? await Task.sleep(for: .seconds(60)) }
        return response
    }
    let start = ContinuousClock.now
    try expect(try await announced.call("status").fails("unknown_cause", ["httpStatus": 200]), "an announced size above 4 MiB is refused")
    try expect(ContinuousClock.now - start < .seconds(2), "an announced size above 4 MiB is refused at once")
}

private func checkCancellation(_ base: URL) async throws {
    let never: SaveShareStub.Answer = { _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() }
    let slow = try ProviderRig(base, limits: { $0.statusTimeout = 0.5 }, never)
    try expect(try await slow.call("status").fails("unknown_cause", ["reason": "timeout"]), "an unanswered request times out")
    try expect(await eventually { slow.stub.interruptions == 1 }, "a timeout ends the transfer")

    // The answer has begun; only the rest of its body is missing.
    let stalled = try ProviderRig(base, limits: { $0.listTimeout = 0.5 }) { endpoint in
        guard endpoint != .accountInfo else { return healthy(endpoint) }
        var response = json(listBody())
        response.beforeChunk = { _ in try? await Task.sleep(for: .seconds(60)) }
        return response
    }
    try expect(try await stalled.call("list_folders").fails("unknown_cause", ["reason": "timeout"]), "a stalled body times out")
    try expect(await eventually { stalled.stub.interruptions == 1 }, "a timeout ends a stalled body")

    let off = try ProviderRig(base, never)
    async let reply = off.call("list_folders")
    try expect(await eventually { off.stub.endpoints.count == 1 }, "the request is on its way")
    off.session.disable()
    try expect(try await reply.fails("entry_disabled"), "switch-off answers a running request")
    try expect(await eventually { off.stub.interruptions == 1 }, "switch-off ends the transfer")
}

/// Cancelled after the last check of the processor and before the request
/// exists. A caller that is never resumed would keep the client alive.
private func checkEarlyCancellation(_ base: URL) async throws {
    let stub = SaveShareStub { healthy($0) }
    weak var client: SaveShareProviderClient?
    do {
        var limits = SaveShareLimits(); limits.statusTimeout = 1
        let holder = SaveShareCookieHolder(), session = SaveShareSession(token: ProviderRig.token)
        let own = SaveShareProviderClient(configuration: stub.configuration)
        let files = SaveShareTestFiles(base)
        let processor = SaveShareProcessor(holder: holder, provider: own, saltFile: files.salt, journal: files.journal, records: files.records, credentialPresent: { true },
                                           webDAVRunning: { false }, refreshWebDAV: { false }, appVersion: { "fixture" }, limits: limits,
                                           // The rate limit asks for the time right before the request.
                                           now: { withUnsafeCurrentTask { $0?.cancel() }; return .now })
        client = own
        holder.install(ProviderRig.cookie)
        let request = try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "requestId": "r", "token": ProviderRig.token, "op": "status"])
        _ = await processor.respond(request, session: session)
    }
    try expect(await eventually { client == nil }, "a request cancelled before its start ends")
    try expect(stub.endpoints.isEmpty, "a request cancelled before its start is not sent")
}

private func checkCookies(_ base: URL) async throws {
    let rotating = try ProviderRig(base) { endpoint in
        endpoint == .member ? json(memberBody, setCookie: ["session=second; Path=/; Max-Age=60", "extra=1; Expires=Wed, 09 Jun 2100 10:18:14 GMT"]) : healthy(endpoint)
    }
    _ = try await rotating.call("status"); _ = try await rotating.call("list_folders")
    try expect(rotating.stub.cookies == [ProviderRig.cookie, ProviderRig.cookie, "session=second; other=kept; extra=1"],
               "one request keeps the cookie it started with; the next one sends the rotated cookie")

    for op in ["status", "list_folders"] {
        for replacement in [nil, "session=another"] {
            final class Box: @unchecked Sendable { var holder: SaveShareCookieHolder?; var armed = true }
            let box = Box()
            let rig = try ProviderRig(base) { endpoint in
                guard box.armed, let holder = box.holder else { return healthy(endpoint) }
                box.armed = false
                if let replacement { holder.install(replacement) } else { holder.clear() }
                var response = healthy(endpoint)
                response.setCookie = ["late=1"]
                return response
            }
            box.holder = rig.holder
            let label = op + (replacement == nil ? " after clear" : " after install")
            try expect(try await rig.call(op).fails(op == "status" ? "unknown_cause" : "not_signed_in"), "the old cookie's answer is dropped: " + label)
            try expect(rig.stub.cookies == [ProviderRig.cookie], "no further call for the old cookie: " + label)
            if replacement == nil { rig.holder.install("session=another") }
            try expect(try await rig.call(op).ok, "the new cookie works: " + label)
            try expect(rig.stub.cookies.dropFirst().allSatisfy { $0 == "session=another" }, "a late Set-Cookie does not reach the new cookie: " + label)
        }
    }

    // Foundation sends a request without the header, or with a value that stops
    // at the first such character.
    for unsendable in ["session=a\r\nX-Other: 1", "session=a\nb", "session=a\u{0}b", "session=a\u{7f}", "session=电影"] {
        let rig = try ProviderRig(base, healthy)
        let stray = SaveShareStub.strayRequests
        rig.holder.install(unsendable)
        try expect(try await rig.call("status").fails("unknown_cause"), "a cookie that cannot be sent whole is an error")
        try expect(rig.stub.endpoints.isEmpty && SaveShareStub.strayRequests == stray, "a cookie that cannot be sent whole causes no request")
    }
}

private func checkRefusals(_ base: URL) async throws {
    let list = SaveShareEndpoint.list(parent: "0", page: 1, size: 100)
    let table: [(Int, String, String, [String: Any])] = [
        (401, "", "not_signed_in", [:]), (200, #"{"code":31001}"#, "not_signed_in", [:]), (400, #"{"code":31001}"#, "not_signed_in", [:]),
        (429, "{}", "unknown_cause", ["httpStatus": 429]), (503, "", "unknown_cause", ["httpStatus": 503]),
        (403, #"{"code":23018}"#, "unknown_cause", ["httpStatus": 403, "providerCode": 23018]),
        (200, "<html>", "unknown_cause", ["httpStatus": 200]),
    ] + [408, 425, 500, 502, 504].map { ($0, "", "unknown_cause", ["httpStatus": $0]) }
    for (code, body, kind, rest) in table {
        let label = "\(code) \(body)"
        for refused in [SaveShareEndpoint.member, list] {
            let rig = try ProviderRig(base) { $0 == refused ? json(body, code) : healthy($0) }
            let reply = try await rig.call(refused == .member ? "status" : "list_folders")
            if refused == .member, kind == "not_signed_in" {
                try expect(reply.ok && reply.result["signedIn"] as? Bool == false, "status is signed out: " + label)
            } else {
                try expect(reply.fails(kind, rest), "\(refused) is refused: " + label)
            }
            try expect(rig.stub.endpoints == (refused == .member ? [.member] : [.accountInfo, list]), "a refusal is final: " + label)
        }
        for (refused, sent) in [(tokenCall, [.accountInfo, tokenCall]), (detailCall, [.accountInfo, tokenCall, detailCall])] as [(SaveShareEndpoint, [SaveShareEndpoint])] {
            let rig = try ProviderRig(base) { $0 == refused ? json(body, code) : healthy($0) }
            try expect(try await rig.call("inspect_share", shareRequest).fails(kind, rest), "\(refused) is refused: " + label)
            try expect(rig.stub.endpoints == sent, "a refused share request is final: " + label)
        }
    }
    // The provider can also take the whole sign-in away.
    let ended = ["session", "other"].map { $0 + "=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/" }
    let rig = try ProviderRig(base, limits: { $0.statusCache = 0 }) { _ in json("{}", 401, setCookie: ended) }
    for count in 1...2 {
        let reply = try await rig.call("status")
        try expect(reply.ok && reply.result["signedIn"] as? Bool == false, "signed out, however often one asks: \(count), \(reply)")
    }
    try expect(try await rig.call("list_folders").fails("not_signed_in", [:]), "no sign-in, no folders")
    try expect(try await rig.call("inspect_share", shareRequest).fails("not_signed_in", [:]), "no sign-in, no share")
    try expect(rig.stub.endpoints == [.member], "nothing is asked without a cookie")
}

private func checkFailures(_ base: URL) async throws {
    let secret = "https://drive-pc.quark.cn/private-marker"
    let broken = try ProviderRig(base) { _ in
        throw NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                      userInfo: [NSURLErrorFailingURLStringErrorKey: secret, NSLocalizedDescriptionKey: secret])
    }
    for op in ["status", "list_folders"] {
        try expect(try await broken.call(op).fails("unknown_cause", op == "status" ? [:] : ["reason": "identity_unavailable"]), "a connection error is reported without details: " + op)
    }
    try expect(broken.stub.endpoints == [.member, .accountInfo], "a failed request is not repeated")

    // What arrived looks complete, but nothing says that it is.
    let cut = try ProviderRig(base) { endpoint in
        var response = healthy(endpoint)
        response.breaks = endpoint == .member
        return response
    }
    try expect(try await cut.call("status").fails("unknown_cause"), "an answer whose connection broke is not used")
    try expect(cut.stub.endpoints == [.member], "no further call after a broken answer")

    let both = try ProviderRig(base, healthy)
    _ = try await both.call("status")
    async let left = both.call("list_folders", ["parentFolderId": "left"])
    async let right = both.call("list_folders", ["parentFolderId": "right"])
    for (reply, name) in [(try await left, "left"), (try await right, "right")] {
        try expect((reply.result["folders"] as? [[String: Any]])?.first?["folderId"] as? String == "in_" + name, "concurrent requests keep their own answers")
    }
}

private func checkRelease(_ base: URL) async throws {
    let ends = SaveShareSessionEnds()
    weak var client: SaveShareProviderClient?
    for unanswered in [false, true] {
        let mark = "save-share-" + UUID().uuidString
        do {
            let rig = try ProviderRig(base, limits: { $0.statusTimeout = 0.5 }) { endpoint in
                if unanswered { try await Task.sleep(for: .seconds(60)) }
                return healthy(endpoint)
            }
            let configuration = rig.stub.configuration.copy() as! URLSessionConfiguration
            configuration.connectionProxyDictionary = [mark: 1]
            let own = SaveShareProviderClient(configuration: configuration)
            let files = SaveShareTestFiles(rig.directory)
            let processor = SaveShareProcessor(holder: rig.holder, provider: own, saltFile: files.salt, journal: files.journal, records: files.records,
                                               credentialPresent: { true }, webDAVRunning: { false }, refreshWebDAV: { false }, appVersion: { "fixture" }, limits: { var l = SaveShareLimits(); l.statusTimeout = 0.5; return l }())
            client = own
            let request: [String: Any] = ["protocolVersion": 1, "requestId": "r", "token": ProviderRig.token, "op": "status"]
            rig.holder.install(ProviderRig.cookie)
            _ = await processor.respond(try JSONSerialization.data(withJSONObject: request), session: rig.session)
            try expect(rig.stub.endpoints.first == .member, "the client was used")
        }
        try expect(await eventually { client == nil }, "a finished client is released" + (unanswered ? " after a cancelled request" : ""))
        // A weak reference is already nil while the client is still being released.
        func session() -> URLSessionConfiguration? { ends.ended { $0.connectionProxyDictionary?[mark] != nil } }
        try expect(await eventually { session() != nil }, "a finished client ends its session" + (unanswered ? " after a cancelled request" : ""))
        try expect(session().map(isHardened) == true, "the session has the hardened configuration")
    }
}

func runSaveShareProviderChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("ss-provider-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, (URL) async throws -> Void)] = [
        ("requests", checkRequests), ("share requests", checkShareRequests), ("share token once", checkShareTokenOnce), ("configuration", checkConfiguration), ("redirect", checkRedirect), ("authentication challenge", checkChallenge), ("body limit", checkLimit),
        ("cancellation", checkCancellation), ("early cancellation", checkEarlyCancellation), ("cookies", checkCookies), ("refusals", checkRefusals), ("failures", checkFailures), ("release", checkRelease),
    ]
    var failures = [String]()
    for (name, check) in groups {
        do { try await check(base) } catch { failures.append("\(name): \(error)") }
    }
    if SaveShareStub.strayRequests != 0 { failures.append("a request was not one of the allowed ones") }
    guard failures.isEmpty else { throw ProviderCheck("save-share provider: " + failures.joined(separator: "\n      ")) }
    print("PASS: \(groups.count) save-share provider transport groups (addresses, headers, redirects, challenges, limits, cancellation, cookies)")
}
