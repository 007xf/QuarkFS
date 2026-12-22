import Foundation
import QuarkFSCore

private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }
private func json(_ text: String, _ status: Int = 200, setCookie: [String] = []) -> SaveShareFixtureResponse {
    .init(status: status, body: Data(text.utf8), setCookie: setCookie)
}
private let limit = 4_194_304, cookie = "session=first; other=kept"
/// Characters that a wrong encoder of a query or of JSON would change.
private let shareToken = "To+k/e=n&x=1%2B;密e\u{301}\"\\", taskID = "Task+1/=&密"
private let folder = SaveShareWrite.createFolder(parent: "f_1", name: "Tom & Jerry's: 时轨之门e\u{301}")
private let save = SaveShareWrite.save(share: "Share_0-1", token: shareToken, items: [.init(id: "s_1", token: "t/1+"), .init(id: "s_2", token: "t=2&\"")], destination: "f_2")
private let folderCall = SaveShareEndpoint.createFolder(parent: "f_1", name: "Tom &amp; Jerry&#39;s： 时轨之门e\u{301}")
private let saveCall = SaveShareEndpoint.save(share: "Share_0-1", token: shareToken, ids: ["s_1", "s_2"], tokens: ["t/1+", "t=2&\""], destination: "f_2")
private let folderBody = #"{"code":0,"status":200,"data":{"fid":"f_new"}}"#
private let saveBody = #"{"code":0,"status":200,"data":{"task_id":"Task+1/=&密"}}"#

/// The client alone, without a processor: what it sends and what it makes of the answer.
private final class Writer: @unchecked Sendable {
    let stub: SaveShareStub, client: SaveShareProviderClient
    private let lock = NSLock()
    private var headers = [String]()
    var received: [String] { lock.withLock { headers } }
    init(_ answer: @escaping SaveShareStub.Answer) {
        stub = SaveShareStub(answer)
        client = SaveShareProviderClient(configuration: stub.configuration)
    }
    private func receive(_ values: [String]) { lock.withLock { headers += values } }
    func send(_ write: SaveShareWrite) async throws -> String {
        let sealed = try client.seal(write, cookie: cookie)
        if case .createFolder = write { return try await client.createFolder(sealed, limit: limit) { self.receive($0) } }
        return try await client.save(sealed, limit: limit) { self.receive($0) }
    }
    func progress() async throws -> SaveShareProgress { try await client.progress(of: taskID, poll: 0, cookie: cookie, limit: limit) { self.receive($0) } }
}
private let writes = [("folder", folder, folderCall, folderBody), ("save", save, saveCall, saveBody)]
private func failure(_ body: () async throws -> Void) async -> SaveShareFailure? {
    do { try await body(); return nil } catch { return error as? SaveShareFailure ?? .init(.accountMismatch) }
}
extension SaveShareFailure {
    fileprivate func says(_ kind: SaveShareErrorKind, _ reason: SaveShareReason? = nil, status: Int? = nil, code: Int? = nil) -> Bool {
        self.kind == kind && self.reason == reason && httpStatus == status && providerCode == code && retryAfterSeconds == nil
    }
}

private func checkRequests() async throws {
    let writer = Writer { endpoint in
        switch endpoint {
        case .createFolder: json(folderBody)
        case .save: json(saveBody)
        default: json(#"{"code":0,"status":200,"data":{"status":2,"save_as":{"save_as_top_fids":["n_1","n_2"]}}}"#)
        }
    }
    try expect(try await writer.send(folder) == "f_new", "a new folder is known by the ID in the answer")
    try expect(try await writer.send(save) == taskID, "a save is known by the task in the answer")
    guard case let .done(ids) = try await writer.progress() else { throw ProviderCheck("a finished task is finished") }
    try expect(ids == ["n_1", "n_2"], "a finished task says what is new")
    try expect(writer.stub.endpoints == [folderCall, saveCall, .task(id: taskID, poll: 0)], "each request is exactly the allowed one")
    try expect(writer.stub.cookies == [String](repeating: cookie, count: 3), "each request carries the given cookie")
}

/// A second copy of a write would be a second folder or a second saved share.
private func checkOnce() async throws {
    for (name, write, call, body) in writes {
        for code in [301, 302, 303, 307, 308] {
            for target in ["https://drive-pc.quark.cn/1/clouddrive/file?pr=ucpro&fr=pc&uc_param_str=", "https://elsewhere.invalid/"] {
                let writer = Writer { _ in var moved = json("moved", code); moved.redirect = URL(string: target); return moved }
                let stray = SaveShareStub.strayRequests
                let refused = await failure { _ = try await writer.send(write) }
                try expect(refused?.says(.outcomeUnknown, .providerErrorAfterDispatch, status: code) == true, "\(name): a redirect is no answer: \(code)")
                try expect(writer.stub.endpoints == [call] && SaveShareStub.strayRequests == stray, "\(name): a redirect is not followed: \(code)")
            }
        }
        let again = Writer { _ in var answer = json(body); answer.asksForBodyAgain = true; return answer }
        let refused = await failure { _ = try await again.send(write) }
        try expect(again.stub.repeatedBodies == 0, "\(name): the body is not given out a second time")
        try expect(refused?.says(.outcomeUnknown, .transportLost) == true, "\(name): a write that the system wants to repeat is lost")
        try expect(again.stub.endpoints == [call], "\(name): and is not sent again")

        // After 104 the system would send the rest of the body by itself when the
        // connection breaks: an empty copy of the write, as often as that happens.
        let resumed = Writer { _ in var answer = json(body); answer.interim = 104; return answer }
        let ended = await failure { _ = try await resumed.send(write) }
        try expect(ended?.says(.outcomeUnknown, .transportLost) == true, "\(name): a write that the system may resume is lost")
        for status in [100, 102, 103] {
            let writer = Writer { _ in var answer = json(body); answer.interim = status; return answer }
            try expect(await failure { _ = try await writer.send(write) } == nil, "\(name): \(status) announces the answer only")
        }

        for method in [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodNegotiate] {
            let writer = Writer { _ in var asked = json("{}", 401); asked.challenge = .init(method: method); return asked }
            let refused = await failure { _ = try await writer.send(write) }
            try expect(refused?.says(.outcomeUnknown, .providerErrorAfterDispatch, status: 401) == true, "\(name): a challenge after sending never means signed out")
            try expect(writer.stub.endpoints == [call], "\(name): a challenged write is sent once")
        }
    }
}

private func checkOutcomes() async throws {
    let answers: [(String, Int, SaveShareReason, Int?, Int?)] = [
        (#"{"code":31001,"status":401,"data":{}}"#, 200, .providerErrorAfterDispatch, 200, 31001),
        (#"{"code":31001}"#, 401, .providerErrorAfterDispatch, 401, nil),
        (#"{"code":31001}"#, 400, .providerErrorAfterDispatch, 400, 31001),
        (#"{"code":32003,"status":400,"message":"时轨之门"}"#, 400, .providerErrorAfterDispatch, 400, 32003),
        (#"{"code":41017,"status":200,"data":{}}"#, 200, .providerErrorAfterDispatch, 200, 41017),
        ("{}", 429, .providerErrorAfterDispatch, 429, nil),
        ("busy", 503, .providerErrorAfterDispatch, 503, nil),
        // Answers that say neither yes nor no.
        ("not json", 200, .unrecognizedProviderResponse, nil, nil),
        ("", 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"status":200,"data":{"fid":"f_new","task_id":"t"}}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"code":0,"status":500,"data":{"fid":"f_new","task_id":"t"}}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"code":0,"status":200}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"code":0,"status":200,"data":{}}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"code":0,"status":200,"data":{"fid":"","task_id":""}}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (#"{"code":0,"status":200,"data":{"fid":7,"task_id":7}}"#, 200, .unrecognizedProviderResponse, nil, nil),
        (String(repeating: " ", count: limit + 1), 200, .unrecognizedProviderResponse, nil, nil),
    ]
    for (name, write, call, body) in writes {
        for (index, (text, status, reason, http, code)) in answers.enumerated() {
            let writer = Writer { _ in json(text, status, setCookie: ["session=second"]) }
            let result = await failure { _ = try await writer.send(write) }
            try expect(result?.says(.outcomeUnknown, reason, status: http, code: code) == true, "\(name): answer \(index) after sending: \(String(describing: result))")
            try expect(writer.stub.endpoints == [call], "\(name): answer \(index) is not a reason to send again")
            try expect(writer.received == ["session=second"], "\(name): answer \(index) hands over its cookie")
        }
        let lost = Writer { _ in throw URLError(.networkConnectionLost, userInfo: [NSLocalizedDescriptionKey: shareToken]) }
        let result = await failure { _ = try await lost.send(write) }
        try expect(result?.says(.outcomeUnknown, .transportLost) == true, "\(name): a lost connection leaves the outcome open")
        try expect(lost.stub.endpoints == [call], "\(name): a lost write is not sent again")
        let half = Writer { _ in var answer = json(body); answer.breaks = true; return answer }
        try expect(await failure { _ = try await half.send(write) }?.says(.outcomeUnknown, .transportLost) == true, "\(name): half an answer is none")
    }
    let odd = Writer { _ in json(#"{"code":0,"status":200,"data":{"fid":"f new/1"}}"#) }
    try expect(await failure { _ = try await odd.send(folder) }?.says(.outcomeUnknown, .unrecognizedProviderResponse) == true, "an ID that cannot be used is none")
}

private func checkProgress() async throws {
    func progress(_ text: String, _ status: Int = 200) async throws -> SaveShareProgress { try await Writer { _ in json(text, status) }.progress() }
    func data(_ text: String) -> String { #"{"code":0,"status":200,"data":\#(text)}"# }
    for text in ["{}", #"{"status":0}"#, #"{"status":1}"#, #"{"status":4}"#, #"{"status":"2"}"#, #"{"status":null,"save_as":{"save_as_top_fids":["n_1"]}}"#] {
        guard case .running = try await progress(data(text)) else { throw ProviderCheck("not finished: " + text) }
    }
    guard case .failed = try await progress(data(#"{"status":3}"#)) else { throw ProviderCheck("a failed task") }
    let lists: [(String, [String])] = [
        ("", []), (#","save_as":{}"#, []), (#","save_as":{"save_as_top_fids":"n_1"}"#, []), (#","save_as":{"save_as_top_fids":[]}"#, []),
        (#","save_as":{"save_as_top_fids":["n_1",7,"","n 2","n_3","n_1"]}"#, ["n_1", "n_3"]),
    ]
    for (text, expected) in lists {
        guard case let .done(ids) = try await progress(data(#"{"status":2\#(text)}"#)) else { throw ProviderCheck("finished: " + text) }
        try expect(ids == expected, "only usable IDs, each once: " + text)
    }
    // The caller decides whether to ask again, so these keep their own kind.
    let refusals: [(String, Int, SaveShareErrorKind, Int?, Int?)] = [
        ("{}", 401, .notSignedIn, 401, nil), (#"{"code":31001}"#, 200, .notSignedIn, 200, 31001), ("{}", 429, .unknownCause, 429, nil),
        ("busy", 502, .unknownCause, 502, nil), (#"{"code":32003,"data":{"status":2}}"#, 200, .unknownCause, 200, 32003),
    ]
    for (text, status, kind, http, code) in refusals {
        try expect(await failure { _ = try await progress(text, status) }?.says(kind, status: http, code: code) == true, "a refused question: \(status) \(text)")
    }
}

/// What can fail without the network fails before anything is written down or sent.
private func checkSealing() async throws {
    let writer = Writer { _ in json(folderBody) }
    for bad in ["", "session=密", "a=1\r\nX: 1", "a=1\u{0}"] {
        try expect(await failure { _ = try writer.client.seal(folder, cookie: bad) }?.says(.unknownCause) == true, "a cookie that cannot be sent whole")
    }
    try expect(writer.stub.endpoints.isEmpty, "sealing sends nothing")
}

private func checkConnections() async throws {
    let ends = SaveShareSessionEnds(), mark = "save-share-" + UUID().uuidString
    let stub = SaveShareStub { $0 == folderCall ? json(folderBody) : json(saveBody) }
    let configuration = stub.configuration.copy() as! URLSessionConfiguration
    configuration.connectionProxyDictionary = [mark: 1]
    let client = SaveShareProviderClient(configuration: configuration)
    func ended() -> Int { ends.count { $0.connectionProxyDictionary?[mark] != nil } }
    for count in 1...3 {
        _ = try await client.createFolder(try client.seal(folder, cookie: cookie), limit: limit, receive: { _ in })
        // A connection that was kept may be closed at the other end already: the write would be lost for nothing.
        try expect(await eventually { ended() == count && ends.alone { $0.connectionProxyDictionary?[mark] != nil } == count },
                   "each write has a connection of its own, which ends with it")
    }
    try expect(ends.ended { $0.connectionProxyDictionary?[mark] != nil }.map(isHardened) == true, "it stores and adds nothing")
    _ = client
}

private func checkCancellation() async throws {
    for (name, write, call, _) in writes {
        let writer = Writer { _ in try await Task.sleep(for: .seconds(60)); return json("{}") }
        let work = Task { await failure { _ = try await writer.send(write) } }
        try expect(await eventually { writer.stub.endpoints == [call] }, "\(name): the write is on its way")
        work.cancel()
        try expect(await work.value?.says(.outcomeUnknown, .transportLost) == true, "\(name): giving up leaves the outcome open")
        try expect(await eventually { writer.stub.interruptions == 1 }, "\(name): giving up ends the transfer")
    }
}

func runSaveShareWriteChecks() async throws {
    let groups: [(String, () async throws -> Void)] = [
        ("requests", checkRequests), ("once", checkOnce), ("outcomes", checkOutcomes), ("progress", checkProgress), ("sealing", checkSealing),
        ("connections", checkConnections), ("cancellation", checkCancellation),
    ]
    var failures = [String]()
    for (name, check) in groups { do { try await check() } catch { failures.append("\(name): \(error)") } }
    guard failures.isEmpty else { throw ProviderCheck("save-share write: " + failures.joined(separator: "\n      ")) }
    print("PASS: \(groups.count) save-share write transport groups (requests, sent once, outcomes, progress, sealing, connections, cancellation)")
}
