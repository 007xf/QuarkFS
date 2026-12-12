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


    print("RESULT: \(checks - failures)/\(checks) passed; \(failures) failed")
    if failures != 0 { exit(1) }
}
