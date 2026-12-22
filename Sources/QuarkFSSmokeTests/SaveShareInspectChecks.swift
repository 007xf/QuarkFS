import Foundation
import QuarkFSCore

/// `inspect_share` from the request to the last provider call: which calls are
/// made, in which order, for which cookie, and what ends them. What the answers
/// add up to is checked without a provider in SaveShareInspectionChecks.
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }
private func json(_ text: String, _ status: Int = 200) -> SaveShareFixtureResponse { .init(status: status, body: Data(text.utf8)) }

private enum Mark {
    static let share = "share-mark_1", passcode = "passcode-mark", token = "token-mark+/=", title = "晴空物语", user = "user-mark"
    static let outer = "outer-mark", inner = "inner-mark", file = "file-mark", message = "message-mark"
}
private let link = "https://pan.quark.cn/s/" + Mark.share
private let request: [String: Any] = ["shareUrl": link, "passcode": Mark.passcode]
private let tokenCall = SaveShareEndpoint.shareToken(id: Mark.share, passcode: Mark.passcode)
private func page(_ parent: String, _ number: Int = 1) -> SaveShareEndpoint { .shareDetail(id: Mark.share, token: Mark.token, parent: parent, page: number) }
/// A share with a file at the top, in a folder, and in a folder inside that folder.
private let wholeWalk: [SaveShareEndpoint] = [.accountInfo, tokenCall, page("0"), page(Mark.outer), page(Mark.inner), .member]

private func listing(_ folder: (id: String, name: String)?, _ file: String, id: String, size: Int) -> SaveShareFixtureResponse {
    let folders = folder.map { #"{"fid":"\#($0.id)","dir":true,"file_name":"\#($0.name)"},"# } ?? ""
    return json(#"{"code":0,"status":200,"data":{"list":[\#(folders){"fid":"\#(id)","dir":false,"file_name":"\#(file)","size":\#(size)}]},"metadata":{"_total":\#(folder == nil ? 1 : 2)}}"#)
}
@Sendable private func healthy(_ endpoint: SaveShareEndpoint) -> SaveShareFixtureResponse {
    switch endpoint {
    case .member: json(#"{"code":0,"status":200,"data":{"total_capacity":90,"use_capacity":20}}"#)
    case .accountInfo: json(#"{"success":true,"code":"OK","msg":"","data":{"user_id":"\#(Mark.user)"}}"#)
    case .shareToken: json(#"{"code":0,"status":200,"data":{"stoken":"\#(Mark.token)","title":"\#(Mark.title)"}}"#)
    case .shareDetail(_, _, "0", _): listing((Mark.outer, "电影"), "星环战记.mkv", id: Mark.file + "_1", size: 10)
    case .shareDetail(_, _, Mark.outer, _): listing((Mark.inner, "剧集"), "时轨之门.mkv", id: Mark.file + "_2", size: 5)
    case .shareDetail: listing(nil, "雾港的回声.mkv", id: Mark.file + "_3", size: 7)
    case .list: json(#"{"code":0,"status":200,"data":{"list":[]}}"#)
    case .task, .createFolder, .save: json("{}", 500)
    }
}
/// A provider that does something else at the request with this index.
private final class Turn: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Int
    init(_ index: Int) { left = index }
    func isNow() -> Bool { lock.withLock { left -= 1; return left == -1 } }
}

private func checkOrder(_ base: URL) async throws {
    let rig = try ProviderRig(base, limits: { $0.statusCache = 60 }, healthy)
    let share = try await rig.call("inspect_share", request)
    try expect(share.ok && rig.stub.endpoints == wholeWalk, "account, token, folders from the top down, and space last")
    let numbers = ["topLevelItemCount": 2, "fileCount": 3, "folderCount": 2, "totalSizeBytes": 22, "freeBytes": 70]
    try expect(numbers.allSatisfy { share.result[$0.key] as? Int == $0.value }, "the counts of the whole share and the free space")
    try expect(share.result["shareId"] as? String == Mark.share && share.result["title"] as? String == Mark.title, "the share's ID and title")
    let status = try await rig.call("status")
    try expect(status.result["accountId"] as? String == share.result["accountId"] as? String && status.result["accountId"] is String, "the same account as in status")
    // Now both the account and the space of `status` are known.
    let before = rig.stub.endpoints.count
    try expect(try await rig.call("inspect_share", request).ok, "a second inspection")
    try expect(Array(rig.stub.endpoints.dropFirst(before)) == Array(wholeWalk.dropFirst()), "a known account is not asked for again, the space always is")

    let overfull = try ProviderRig(base) { $0 == .member ? json(#"{"code":0,"status":200,"data":{"total_capacity":20,"use_capacity":90}}"#) : healthy($0) }
    let full = try await overfull.call("inspect_share", request)
    try expect(full.ok && full.result["freeBytes"] as? Int == 0 && full.result["hasEnoughSpace"] as? Bool == false, "an overfull drive has no free space")
}

private func checkPages(_ base: URL) async throws {
    // One entry per page, although more were asked for.
    let rig = try ProviderRig(base) { endpoint in
        guard case .shareDetail(_, _, "0", let number) = endpoint else { return healthy(endpoint) }
        return json(#"{"code":0,"status":200,"data":{"list":[{"fid":"f_\#(number)","dir":false,"file_name":"电影\#(number).mkv","size":\#(number)}]},"metadata":{"_total":3}}"#)
    }
    let share = try await rig.call("inspect_share", request)
    try expect(rig.stub.endpoints == [.accountInfo, tokenCall, page("0"), page("0", 2), page("0", 3), .member], "each page is asked for once")
    try expect(share.result["fileCount"] as? Int == 3 && share.result["totalSizeBytes"] as? Int == 6, "each page is counted once")

    // Without a total only a page that is not full is the last.
    let silent = try ProviderRig(base) { endpoint in
        guard case .shareDetail(_, _, "0", let number) = endpoint else { return healthy(endpoint) }
        let entries = (0..<(number == 1 ? 50 : 1)).map { #"{"fid":"f_\#(number)_\#($0)","dir":false,"file_name":"电影\#(number)-\#($0).mkv","size":1}"# }
        return json(#"{"code":0,"status":200,"data":{"list":[\#(entries.joined(separator: ","))]}}"#)
    }
    let long = try await silent.call("inspect_share", request)
    try expect(long.result["fileCount"] as? Int == 51 && silent.stub.endpoints == [.accountInfo, tokenCall, page("0"), page("0", 2), .member], "a page is full with as many entries as were asked for")
}

private func checkAccount(_ base: URL) async throws {
    let rig = try ProviderRig(base, healthy)
    let other = request.merging(["expectedAccountId": "acct_" + String(repeating: "0", count: 32)]) { $1 }
    try expect(try await rig.call("inspect_share", other).fails("account_mismatch"), "another account is refused")
    try expect(rig.stub.endpoints == [.accountInfo], "another account causes no share request")
    let account = try await rig.call("status").result["accountId"] as? String ?? ""
    try expect(try await rig.call("inspect_share", request.merging(["expectedAccountId": account]) { $1 }).ok, "the expected account is accepted")
    // The account is known now, as it usually is after `status`.
    let before = rig.stub.endpoints
    try expect(try await rig.call("inspect_share", other).fails("account_mismatch") && rig.stub.endpoints == before, "another account is refused without any request")
}

private func checkInvalid(_ base: URL) async throws {
    let rig = try ProviderRig(base, healthy)
    let table: [(String, [String: Any])] = [
        ("shareUrl", [:]), ("shareUrl", ["shareUrl": link + "/"]), ("passcode", ["shareUrl": link, "passcode": ""]),
        ("expectedAccountId", ["shareUrl": link, "expectedAccountId": "acct_0"]),
    ]
    for (field, params) in table {
        try expect(try await rig.call("inspect_share", params).fails("invalid_request", ["field": field]), "a wrong field is named: " + field)
    }
    try expect(rig.stub.endpoints.isEmpty, "a wrong request reaches no provider")
    rig.holder.clear()
    try expect(try await rig.call("inspect_share", request).fails("unknown_cause", ["reason": "credential_unavailable"]), "no cookie, no inspection")
    try expect(rig.stub.endpoints.isEmpty, "without a cookie no provider is reached")
}

private func checkCounting(_ base: URL) async throws {
    let start = ContinuousClock.now
    let rig = try ProviderRig(base, limits: { $0.readRate = 1 }, now: { start }, healthy)
    try expect(try await rig.call("inspect_share", request).ok && rig.stub.endpoints == wholeWalk, "a whole inspection counts as one read")
    try expect(try await rig.call("inspect_share", request).fails("rate_limited", ["retryAfterSeconds": 60]), "an inspection does count")
    try expect(rig.stub.endpoints == wholeWalk, "a read above the rate reaches no provider")

    let slow = try ProviderRig(base, limits: { $0.maxReads = 1 }) { endpoint in
        if endpoint == tokenCall { try await Task.sleep(for: .seconds(60)) }
        return healthy(endpoint)
    }
    async let first = slow.call("inspect_share", request)
    try expect(await eventually { slow.stub.endpoints.last == tokenCall }, "the inspection is on its way")
    try expect(try await slow.call("list_folders").fails("busy"), "an inspection takes a read slot")
    slow.session.disable()
    _ = try await first
}

private func checkEachFailure(_ base: URL) async throws {
    for index in wholeWalk.indices {
        for (code, body, kind, rest) in [(503, #"{"code":42}"#, "unknown_cause", ["httpStatus": 503, "providerCode": 42]), (401, "", "not_signed_in", [:])] as [(Int, String, String, [String: Any])] {
            let turn = Turn(index)
            let rig = try ProviderRig(base) { turn.isNow() ? json(body, code) : healthy($0) }
            let reply = try await rig.call("inspect_share", request)
            // The account request has another envelope; its failures say nothing about the sign-in.
            let expected = index == 0 ? reply.fails("unknown_cause", ["reason": "identity_unavailable"]) : reply.fails(kind, rest)
            try expect(expected, "request \(index) answered with \(code) is the answer to all")
            try expect(rig.stub.endpoints == Array(wholeWalk.prefix(index + 1)), "no call after request \(index) failed with \(code)")
        }
    }
    for index in wholeWalk.indices {
        let turn = Turn(index)
        let rig = try ProviderRig(base, limits: { $0.maxProviderBytes = 1_000 }) { endpoint in
            var response = healthy(endpoint)
            if turn.isNow() { response.chunks.append(Data(repeating: 32, count: 1_000)) }
            return response
        }
        let reply = try await rig.call("inspect_share", request)
        try expect(index == 0 ? reply.fails("unknown_cause", ["reason": "identity_unavailable"]) : reply.fails("unknown_cause", ["httpStatus": 200]), "an oversized answer to request \(index) is refused")
        try expect(rig.stub.endpoints == Array(wholeWalk.prefix(index + 1)), "no call after an oversized answer to request \(index)")
    }
    let small = try ProviderRig(base, limits: { $0.maxResponseBytes = 300 }, healthy)
    try expect(try await small.call("inspect_share", request).fails("unknown_cause"), "an answer above the frame limit is not sent")
}

private func checkPasscode(_ base: URL) async throws {
    let refusal = #"{"code":41008,"status":404,"message":"\#(Mark.message)"}"#
    for given in [false, true] {
        let params = given ? request : ["shareUrl": link]
        for code in [200, 400, 404, 500] {
            let rig = try ProviderRig(base) { endpoint in
                if case .shareToken = endpoint { return json(refusal, code) }
                return healthy(endpoint)
            }
            let reply = try await rig.call("inspect_share", params)
            let known = !given && code != 500
            try expect(known ? reply.fails("passcode_required") : reply.fails("unknown_cause", ["httpStatus": code, "providerCode": 41008]),
                       "41008 with HTTP \(code)" + (given ? " after a passcode" : " without a passcode"))
            try expect(rig.stub.endpoints.count == 2, "a refused passcode is final")
        }
    }
    let late = try ProviderRig(base) { endpoint in
        if case .shareDetail = endpoint { return json(refusal, 404) }
        return healthy(endpoint)
    }
    try expect(try await late.call("inspect_share", ["shareUrl": link]).fails("unknown_cause", ["httpStatus": 404, "providerCode": 41008]),
               "only the answer to the token request can ask for a passcode")
    let later = try ProviderRig(base) { endpoint in
        if case .shareDetail = endpoint { return json(#"{"code":41007,"status":404,"message":"\#(Mark.message)"}"#) }
        return healthy(endpoint)
    }
    try expect(try await later.call("inspect_share", request).fails("unknown_cause", ["httpStatus": 200, "providerCode": 41007]), "or call it wrong")

    // As the provider answered the web page: with other parts than the code, or with none.
    let owner = #""data":{"author":{"nick_name":"\#(Mark.user)"},"title":"\#(Mark.title)","file_num":1},"#
    let wrong = try ProviderRig(base) { endpoint in
        if case .shareToken = endpoint { return json(#"{"code":41007,\#(owner)"status":404,"message":"\#(Mark.message)"}"#) }
        return healthy(endpoint)
    }
    try expect(try await wrong.call("inspect_share", request).fails("passcode_wrong") && wrong.stub.endpoints.count == 2, "a wrong passcode is final")
    try expect(try await wrong.call("inspect_share", ["shareUrl": link]).fails("unknown_cause", ["httpStatus": 200, "providerCode": 41007]), "no passcode cannot be a wrong one")
    for code in [41006, 41010, 41012] {
        // The link may end while it is being read.
        for (index, target) in [(1, tokenCall), (2, page("0")), (4, page(Mark.inner))] {
            let rig = try ProviderRig(base) { endpoint in
                endpoint == target ? json(#"{"code":\#(code),"status":404,"message":"\#(Mark.message)","req_id":"r"}"#, 404) : healthy(endpoint)
            }
            try expect(try await rig.call("inspect_share", request).fails("link_invalid"), "\(code) at request \(index) means that the link has ended")
            try expect(rig.stub.endpoints == Array(wholeWalk.prefix(index + 1)), "no call after \(code) at request \(index)")
        }
    }
    let mine = try ProviderRig(base) { endpoint in
        endpoint == page("0") ? json(#"{"code":0,"status":200,"data":{"is_owner":1,"list":[]}}"#) : healthy(endpoint)
    }
    let own = try await mine.call("inspect_share", request)
    try expect(own.ok && own.result["saveable"] as? Bool == false && own.result["notSaveableReason"] as? String == "own_share", "the user's own share")
}

private func checkInterruptions(_ base: URL) async throws {
    enum Event: CaseIterable { case signOut, otherAccount, switchOff }
    final class Box: @unchecked Sendable { weak var rig: ProviderRig? }
    for event in Event.allCases {
        for index in wholeWalk.indices {
            let turn = Turn(index), box = Box()
            let rig = try ProviderRig(base) { endpoint in
                if turn.isNow(), let rig = box.rig {
                    switch event {
                    case .signOut: rig.holder.clear()
                    case .otherAccount: rig.holder.install("session=another")
                    case .switchOff: rig.session.disable()
                    }
                }
                return healthy(endpoint)
            }
            box.rig = rig
            try expect(try await rig.call("inspect_share", request).fails(event == .switchOff ? "entry_disabled" : "not_signed_in"),
                       "\(event) during request \(index) drops the inspection")
            try expect(rig.stub.endpoints == Array(wholeWalk.prefix(index + 1)), "no call after \(event) during request \(index)")
        }
    }
}

private func checkTime(_ base: URL) async throws {
    let delayed: SaveShareStub.Answer = { endpoint in
        if endpoint == page(Mark.outer) { try await Task.sleep(for: .milliseconds(600)) }
        return healthy(endpoint)
    }
    let own = try ProviderRig(base, limits: { $0.statusTimeout = 0.2; $0.listTimeout = 0.2 }, delayed)
    try expect(try await own.call("inspect_share", request).ok, "the time limits of the other operations do not apply")
    // Long enough for the three requests before it, also on a busy machine.
    let late = try ProviderRig(base, limits: { $0.inspectTimeout = 2 }) { endpoint in
        if endpoint == page(Mark.outer) { try await Task.sleep(for: .seconds(60)) }
        return healthy(endpoint)
    }
    try expect(try await late.call("inspect_share", request).fails("unknown_cause", ["reason": "timeout"]), "one time limit for the whole inspection")
    try expect(await eventually { late.stub.interruptions == 1 }, "the time limit ends the request")
    try expect(late.stub.endpoints == Array(wholeWalk.prefix(4)), "no call after the time limit")
}

private func checkRedaction(_ base: URL) async throws {
    func text(_ value: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes), as: UTF8.self) }
    func files(_ rig: ProviderRig) throws -> String {
        let found = FileManager.default.enumerator(at: rig.directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        try expect(!found.isEmpty, "the salt file is the positive control")
        return found.map { String(decoding: (try? Data(contentsOf: $0)) ?? Data(), as: UTF8.self) }.joined()
    }
    let always = [Mark.passcode, Mark.token, Mark.user, Mark.outer, Mark.inner, Mark.file, Mark.message, ProviderRig.cookie, "session="]
    let names = [Mark.share, Mark.title, "电影", "剧集", "星环战记", "时轨之门", "雾港的回声"]
    let good = try ProviderRig(base, healthy)
    let share = try await good.call("inspect_share", request)
    let answer = try text(share.result)
    try expect(share.ok && names.allSatisfy(answer.contains), "the names in the answer are the positive control")
    try expect(!always.contains(where: answer.contains), "the answer has no passcode, token, provider ID or cookie")
    let kept = try files(good)
    try expect(!(always + names).contains(where: kept.contains), "a file has nothing of the share")

    let body = #"{"code":42,"status":503,"message":"\#((always + names).joined(separator: " "))"}"#
    for index in wholeWalk.indices {
        for broken in [false, true] {
            let turn = Turn(index)
            let rig = try ProviderRig(base) { endpoint in
                guard turn.isNow() else { return healthy(endpoint) }
                if broken { throw URLError(.networkConnectionLost, userInfo: [NSLocalizedDescriptionKey: body, NSURLErrorFailingURLStringErrorKey: link]) }
                return json(body, 503)
            }
            let reply = try await rig.call("inspect_share", request), shown = try text(reply.error)
            try expect(!reply.ok && !(always + names).contains(where: shown.contains), "an error has nothing of the share: request \(index)")
        }
    }
}

func runSaveShareInspectChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("ss-inspect-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, (URL) async throws -> Void)] = [
        ("order", checkOrder), ("pages", checkPages), ("account", checkAccount), ("invalid requests", checkInvalid), ("counting", checkCounting), ("failures", checkEachFailure),
        ("passcode", checkPasscode), ("interruptions", checkInterruptions), ("time limit", checkTime), ("redaction", checkRedaction),
    ]
    var failures = [String]()
    for (name, check) in groups {
        do { try await check(base) } catch { failures.append("\(name): \(error)") }
    }
    guard failures.isEmpty else { throw ProviderCheck("save-share inspect: " + failures.joined(separator: "\n      ")) }
    print("PASS: \(groups.count) save-share inspect groups (order, pages, account, counting, failures, interruptions, time limit, redaction)")
}
