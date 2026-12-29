import Darwin
import Foundation
import QuarkFSCore

/// Local protocol fixture: never opens a socket, enumerates a user directory or reads a real credential.
private final class DAVFixture: URLProtocol {
    static let endpoint = URL(string: "http://127.0.0.1:38471/")!
    static let lock = NSLock()
    static var observation: (String?, Bool, Int, Int) = (nil, false, 0, 0)
    static let openXML = "<D:multistatus xmlns:D=\"DAV:\">"
    static let closeXML = "</D:multistatus>"

    static func response(_ href: String, status: Int = 200, directory: Bool = true, extra: Bool = false) -> String {
        let props = "<D:resourcetype>\(directory ? "<D:collection/>" : "")</D:resourcetype>"
            + (extra ? "<D:getcontentlength>4096</D:getcontentlength><D:getlastmodified>Fri, 01 Jan 2021 00:00:00 GMT</D:getlastmodified><D:displayname>sample</D:displayname>" : "")
        return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(props)</D:prop><D:status>HTTP/1.1 \(status) Result</D:status></D:propstat></D:response>"
    }

    static func doc(_ items: String...) -> Data { Data((openXML + items.joined() + closeXML).utf8) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.url == Self.endpoint, request.httpMethod == "PROPFIND" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while data.count < 4096 {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer.prefix(n))
            }
        }
        let body = String(decoding: data, as: UTF8.self)
        let selective = body.contains("resourcetype") && !body.contains("allprop")
        let depth = request.value(forHTTPHeaderField: "Depth")
        var items = Self.response("/", extra: !selective)
        if depth == "1" {
            for i in 0..<1000 { items += Self.response("/sample-\(i)", directory: false, extra: !selective) }
        }
        let reply = Self.doc(items)
        Self.lock.withLock { Self.observation = (depth, selective, reply.count, Self.observation.3 + 1) }
        let http = HTTPURLResponse(url: Self.endpoint, statusCode: 207, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Set<String>()
    private var errors = 0
    func add(_ body: () throws -> String) {
        do {
            let result = try body()
            _ = lock.withLock { values.insert(result) }
        } catch { lock.withLock { errors += 1 } }
    }
    func same(as saved: String) -> Bool { lock.withLock { values == [saved] && errors == 0 } }
}

func runWebDAVInteropChecks() async throws {
    var failures = 0
    var checks = 0
    func verify(_ value: Bool, _ label: String) {
        checks += 1; if !value { failures += 1 }
        print("\(value ? "PASS" : "FAIL"): \(label)")
    }
    await runReadinessChecks(verify)
    let root = DAVFixture.response("/")
    let child = DAVFixture.response("/member")
    let denied = DAVFixture.response("/", status: 403)
    func evaluate(_ data: Data) -> Bool { WebDAVHealth.evaluate(status: 207, data: data, requested: DAVFixture.endpoint) == .ready }
    verify(evaluate(DAVFixture.doc(root)), "root collection alone is ready")
    verify(evaluate(DAVFixture.doc(child, root)), "root collection may follow an entry")
    verify(!evaluate(DAVFixture.doc(denied, child)), "child 200 cannot hide root 403")
    verify(!evaluate(DAVFixture.doc(child)), "a child cannot stand in for a missing root")
    verify(!evaluate(DAVFixture.doc(DAVFixture.response("/", directory: false))), "root must be a collection")
    verify(!evaluate(DAVFixture.doc(root, denied)), "conflicting duplicate roots fail closed")
    verify(!evaluate(DAVFixture.doc(DAVFixture.response("http://example.invalid/"))), "other authority's root is not our root")
    let splitProps = "<D:response><D:href>/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 403 Denied</D:status></D:propstat><D:propstat><D:prop><D:displayname>Root</D:displayname></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    verify(!evaluate(DAVFixture.doc(splitProps)), "collection and success must occur in the same propstat")
    verify(!evaluate(DAVFixture.doc(root).dropLast(4)), "truncated XML is not ready")
    let okProp = "<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
    func entry(_ text: String) -> String { "<D:response>" + text + "</D:response>" }
    verify(evaluate(DAVFixture.doc(entry(okProp + "<D:href>/</D:href>"))), "root href is also valid after properties")
    verify(evaluate(DAVFixture.doc(child, entry("<D:href>http://127.0.0.1:38471/</D:href>" + okProp))),
           "absolute root href uses the requested authority")
    verify(!evaluate(DAVFixture.doc(entry("<D:href>/other</D:href>" + okProp + "<D:href>/</D:href>"))),
           "multiple hrefs must not rescue a child")
    verify(!evaluate(DAVFixture.doc(entry("<D:href>/</D:href>" + okProp + "<D:href>/other</D:href>"))),
           "multiple hrefs must not rescue a root")
    verify(!evaluate(DAVFixture.doc(entry("<D:href>/</D:href><extension>" + okProp + "</extension>"))),
           "DAV properties below a non-DAV wrapper are not direct properties")
    verify(!evaluate(DAVFixture.doc(entry("<D:href>/</D:href>" + okProp.replacingOccurrences(of: "<D:collection/>", with: "<collection xmlns='other'/>")))),
           "foreign collection marker cannot mark a DAV directory ready")
    verify(!evaluate(DAVFixture.doc(entry("<D:href>/</D:href>" + okProp.replacingOccurrences(of: "</D:propstat>", with: "<D:status>HTTP/1.1 200 OK</D:status></D:propstat>")))),
           "duplicate status entries do not confirm a property")
    verify(!evaluate(DAVFixture.doc("<extension>" + root + "</extension>")),
           "a DAV response nested in a non-DAV wrapper does not count")
    verify(evaluate(DAVFixture.doc(root, DAVFixture.response("/child", status: 403))),
           "a child refusal does not overwrite a valid root")
    for status in [429, 502, 503, 504] {
        let result = WebDAVHealth.evaluate(status: status, data: Data(), requested: DAVFixture.endpoint)
        if case .failed(let reason) = result {
            verify(reason.contains("HTTP \(status)") && reason.contains("稍后重试") && !reason.contains("登录"),
                   "transient HTTP \(status) is reported without blaming login or port")
        } else { verify(false, "transient HTTP \(status) is not proof of readiness") }
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DAVFixture.self]; config.urlCache = nil; config.httpCookieStorage = nil
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let result = await WebDAVHealth.check(url: DAVFixture.endpoint, session: session)
    let measured = DAVFixture.lock.withLock { DAVFixture.observation }
    verify(result == .ready && measured.0 == "1" && measured.3 == 1, "one authenticated-directory-compatible depth-one query")
    verify(measured.1, "health asks for the single property it consumes")
    print("METRIC: dav_health entries=1000 response_bytes=\(measured.2) propfinds=\(measured.3)")

    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appendingPathComponent("QuarkFS-Interop-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Credentials.json")
    let items = Samples()
    DispatchQueue.concurrentPerform(iterations: 24) { _ in
        items.add { try WebDAVCredentials.loadOrCreate(at: file).password }
    }
    let saved = try WebDAVCredentials.loadOrCreate(at: file)
    verify(items.same(as: saved.password), "concurrent first readers converge on the saved credential")
    func mode(_ url: URL) throws -> Int {
        (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }
    verify(try mode(file) == 0o600, "published credential is 0600")
    let damaged = Data("{}".utf8); try damaged.write(to: file)
    let repairs = Samples()
    DispatchQueue.concurrentPerform(iterations: 24) { _ in
        repairs.add { try WebDAVCredentials.loadOrCreate(at: file).password }
    }
    let repaired = try WebDAVCredentials.loadOrCreate(at: file)
    verify(repairs.same(as: repaired.password) && repaired.password != saved.password, "concurrent repair converges on a single replacement")
    try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    var deniedRead = false
    do { _ = try WebDAVCredentials.loadOrCreate(at: file) } catch { deniedRead = true }
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    let sameAfterFailure = try WebDAVCredentials.loadOrCreate(at: file)
    verify(deniedRead && sameAfterFailure == repaired, "unreadable state does not silently rotate credentials")

    let record = directory.appendingPathComponent("engine.json")
    let own = EngineProcessRecord(runningProcess: getpid())!
    try own.save(to: record)
    verify(try mode(record) == 0o600 && EngineProcessRecord.load(from: record) == own, "record round-trips privately")
    let legacyBytes = try JSONSerialization.data(withJSONObject: ["pid": own.pid, "startSeconds": own.startSeconds, "startMicroseconds": own.startMicroseconds])
    try legacyBytes.write(to: record)
    verify(EngineProcessRecord.load(from: record) == own, "legacy process records remain readable")
    let extended = try JSONSerialization.data(withJSONObject: ["pid": own.pid, "startSeconds": own.startSeconds, "startMicroseconds": own.startMicroseconds, "listenerPort": 38471, "version": "1.2.2"])
    try extended.write(to: record)
    try EngineProcessRecord.load(from: record)?.save(to: record)
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any]
    verify(json?["listenerPort"] as? Int == 38471 && json?["version"] as? String == "1.2.2", "optional port and version survive a round trip")
    struct LegacyPlayerRecord: Decodable {
        let pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64
    }
    let advice = EngineProcessRecord(runningProcess: getpid(), listenerPort: 38471, version: "fixture")!
    try advice.save(to: record)
    let encoded = try Data(contentsOf: record)
    let legacy = try JSONDecoder().decode(LegacyPlayerRecord.self, from: encoded)
    verify(legacy.pid == own.pid && legacy.startSeconds == own.startSeconds && legacy.startMicroseconds == own.startMicroseconds,
           "an older reader ignores the optional scheduling hint")
    let published = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    verify(published?["maxConcurrentStreams"] as? Int == 1 && published?["supportsRangeKeepAlive"] == nil
           && EngineProcessRecord.load(from: record) == advice, "publish only conservative, known WebDAV advice")
    verify(own.maxConcurrentStreams == nil && json?["maxConcurrentStreams"] == nil,
           "legacy WebDAV receipts and non-WebDAV process records do not invent capabilities")
    for hint: Any in [4, -1, "unexpected"] as [Any] {
        var changed = published!; changed["maxConcurrentStreams"] = hint
        let decoded = try JSONDecoder().decode(EngineProcessRecord.self, from: JSONSerialization.data(withJSONObject: changed))
        verify(decoded.pid == own.pid && decoded.maxConcurrentStreams == nil, "a future hint cannot change cleanup identity or authorize higher concurrency")
    }
    var future = published!; future["listenerPort"] = "unrecognized"; future["version"] = ["new": true]
    let futureData = try JSONSerialization.data(withJSONObject: future)
    let futureRecord = try JSONDecoder().decode(EngineProcessRecord.self, from: futureData)
    verify(futureRecord.pid == own.pid && futureRecord.listenerPort == nil && futureRecord.maxConcurrentStreams == nil,
           "malformed discovery hints do not discard the verified process identity")
    future["pid"] = "not a process"
    let badIdentity = try JSONSerialization.data(withJSONObject: future)
    verify((try? JSONDecoder().decode(EngineProcessRecord.self, from: badIdentity)) == nil,
           "unrecognized process identity still fails closed")
    let log = directory.appendingPathComponent("fixture.log")
    try Data("old data\n".utf8).write(to: log)
    let logTail = EngineLogTail(url: log)
    let logHandle = try FileHandle(forWritingTo: log)
    try logHandle.seekToEnd(); try logHandle.write(contentsOf: Data("partial".utf8)); try logHandle.close()
    verify(logTail.readNewLines().isEmpty, "incomplete diagnostic is held until newline")
    try Data("fresh first line\nsecond log line\n".utf8).write(to: log, options: .atomic)
    verify(logTail.readNewLines() == ["fresh first line", "second log line"], "same-or-larger rotated log starts clean without an old fragment")
    verify(EngineIssue.classify("ERROR : Movies/require login.mkv: slow connection") == nil
           && EngineIssue.classify("ERROR : Movies/code=23018.mp4: slow connection") == nil,
           "file names cannot impersonate structured engine diagnostics")
    verify(EngineIssue.classify("ERROR : Movies/demo.mkv: QuarkFS incomplete read: entity changed") == .incompleteRead(file: "demo.mkv"),
           "a stopped read is reported independently of provider account denial")
    verify(EngineIssue.classify("backend: code=230180") == nil && EngineIssue.classify("backend: http_status=4010") == nil,
           "longer numeric errors are not classified as file restriction or sign-out")
    verify(EngineIssue.classify("backend: code=23018, blocked") == .downloadSizeLimit(file: nil)
           && EngineIssue.classify("backend: code=31001") == .loginExpired, "exact provider refusals keep their existing distinct diagnoses")


    verify(EngineIssue.classify("ERROR : Movies/test.mkv: quark content http_status=403") == .accessDenied(file: "test.mkv")
           && EngineIssue.classify("quark API error: status=403 code=123") == .accessDenied(file: nil),
           "content and Drive API refusals keep a separate diagnosis")
    verify(EngineIssue.classify("ERROR : Movies/test.mkv: quark content http_status=401") == nil
           && EngineIssue.classify("ERROR : Movies/quark content http_status=401.mkv: quark HTTP error: http_status=401 status=401") == .loginExpired,
           "a link that the content host refuses is no sign-out")
    verify(EngineIssue.classify("quark HTTP error: http_status=429: EOF") == .rateLimited(file: nil)
           && EngineIssue.classify("quark API error: status=429 code=123") == .rateLimited(file: nil),
           "rate limiting is distinct from access denial")
    verify(EngineIssue.classify("quark HTTP error: http_status=401 status=400 code=23018") == .loginExpired
           && EngineIssue.classify("quark HTTP error: http_status=429 status=400 code=23018") == .rateLimited(file: nil)
           && EngineIssue.classify("quark API error: status=429 code=23018") == .rateLimited(file: nil),
           "terminal authentication and pacing signals take precedence over a repeated size code")
    verify(EngineIssue.classify("quark HTTP error: http_status=403 status=403 code=23018") == .downloadSizeLimit(file: nil)
           && EngineIssue.classify("quark HTTP error: http_status=403 status=403 code=31001") == .loginExpired,
           "specific service errors take precedence over the HTTP status")
    verify(EngineIssue.classify("ERROR : Movies/quark content http_status=403.mkv: timeout") == nil
           && EngineIssue.classify("quark content http_status=4290") == nil
           && EngineIssue.classify("quark HTTP error: http_status=500 message=other http_status=403") == nil
           && EngineIssue.classify("local request: http_status=403") == nil,
           "filenames, longer codes and unrelated local errors cannot trigger a refusal")

    reportInteropChecks(checks, failures: failures)
}

private func reportInteropChecks(_ checks: Int, failures: Int) {
    print("RESULT: \(checks - failures)/\(checks) passed; \(failures) failed")
    if failures != 0 { exit(1) }
}

@MainActor private func runReadinessChecks(_ verify: (Bool, String) -> Void) async {
    // Virtual time keeps the complete 10 s / 22 s timeout paths deterministic.
    let start = ContinuousClock().now
    var now = start
    var probes = 0, checks = 0
    var waits: [Duration] = []
    var current = true
    func run(
        owns: (Int) -> Bool,
        check: (Int) -> WebDAVHealth = { _ in .ready },
        onSleep: () throws -> Void = {}
    ) async -> WebDAVReadiness {
        now = start; probes = 0; checks = 0; waits = []; current = true
        return await WebDAVReadiness.wait(
            isCurrent: { current },
            ownsListener: { probes += 1; return owns(probes) },
            check: { _ in checks += 1; return check(checks) },
            now: { now },
            sleep: { delay in
                waits.append(delay)
                try onSleep()
                now = now.advanced(by: delay)
            }
        )
    }

    var result = await run(owns: { _ in true })
    verify(result == .ready && probes == 2 && checks == 1 && waits.isEmpty,
           "ready immediately: one authenticated probe bracketed by two owner checks")
    result = await run(owns: { $0 >= 2 })
    verify(result == .ready && probes == 3 && checks == 1 && waits == [.milliseconds(20)],
           "only a local ownership check moves forward to 20 ms")
    result = await run(owns: { $0 >= 7 })
    verify(result == .ready && checks == 1 && waits == [20, 30, 60, 120, 150, 150].map { .milliseconds($0) },
           "a slow listener returns to the normal polling cadence without early HTTP")
    result = await run(owns: { _ in false })
    verify(result == .bindTimeout && checks == 0 && now == start.advanced(by: .seconds(10)) && probes <= 70,
           "a missing listener exhausts only the monotonic bind budget and gets no credential")
    result = await run(owns: { _ in now = now.advanced(by: .seconds(10)); return true })
    verify(result == .bindTimeout && checks == 0, "a late owner result cannot authorize an overdue request")
    result = await run(owns: { _ in true }, check: { $0 == 1 ? .waiting : .ready })
    verify(result == .ready && checks == 2 && probes == 4 && waits == [.milliseconds(150)],
           "a transport retry is reauthenticated only after the original full interval and fresh ownership")
    result = await run(owns: { _ in true }, check: { _ in .waiting })
    verify(result == .healthTimeout && checks == 147 && now == start.advanced(by: .seconds(22)),
           "immediate transport failures neither spin nor renew the health budget")
    result = await run(owns: { _ in now >= start.advanced(by: .seconds(9)) },
                       check: { _ in now = now.advanced(by: .seconds(21)); return .ready })
    verify(result == .ready && checks == 1, "a late bind still gets a separate health budget")
    result = await run(owns: { _ in true }, check: { _ in now = now.advanced(by: .seconds(22)); return .ready })
    verify(result == .healthTimeout && checks == 1, "a late directory response never marks the bridge ready")
    result = await run(owns: { n in if n == 2 { now = now.advanced(by: .seconds(22)) }; return true })
    verify(result == .healthTimeout && checks == 1, "the final owner check is inside the health budget")

    for status in [401, 403, 429, 502, 503, 504] {
        let failure = WebDAVHealth.evaluate(status: status, data: Data())
        result = await run(owns: { _ in true }, check: { _ in failure })
        if case .failed(let reason) = failure {
            verify(result == .failed(reason) && probes == 2 && checks == 1 && waits.isEmpty,
                   "HTTP \(status) is terminal, with its original diagnosis and no replay")
        } else { verify(false, "HTTP \(status) must fail") }
    }
    for outcome in [WebDAVHealth.ready, .failed("denied")] {
        result = await run(owns: { $0 != 2 }, check: { _ in outcome })
        if case .failed = result {
            verify(checks == 1 && waits.isEmpty, "listener replacement invalidates \(outcome) without replay")
        } else { verify(false, "lost post-check ownership must fail closed") }
    }
    result = await run(owns: { _ in current = false; return true })
    verify(result == .cancelled && checks == 0, "replacement during process inspection receives no authorization")
    result = await run(owns: { _ in true }, check: { _ in current = false; return .ready })
    verify(result == .cancelled && checks == 1, "stale process cannot publish a completed request")
    result = await run(owns: { n in current = n != 2; return true })
    verify(result == .cancelled && checks == 1, "replacement during post-check cannot publish readiness")
    result = await run(owns: { _ in false }, onSleep: { throw CancellationError() })
    verify(result == .cancelled && checks == 0 && probes == 1, "cancelled bind sleep stops polling")
    let cancelled = await Task { @MainActor in
        await run(owns: { _ in true }, check: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .ready
        })
    }.value
    verify(cancelled == .cancelled && checks == 1, "a cancelled request cannot publish success or retry")

    let root = DAVFixture.response("/")
    let pages = String(repeating: DAVFixture.response("/entry", directory: false), count: 10_000)
    let large = DAVFixture.doc(root, pages)
    for (data, valid) in [(Data(), false), (large, true), (Data(large.dropLast(5)), false),
                         (DAVFixture.doc(root, pages, root), false)] {
        result = await run(owns: { _ in true }, check: { _ in WebDAVHealth.evaluate(status: 207, data: data) })
        let expected: Bool
        switch result {
        case .ready: expected = valid
        case .failed: expected = !valid
        default: expected = false
        }
        verify(checks == 1 && expected && waits.isEmpty,
               "complete DAV document required, even with 10,000 entries; bytes=\(data.count), valid=\(valid)")
    }
}
