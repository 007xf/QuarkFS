import Foundation
import QuarkFSCore

/// `create_folder` from the request to the files it leaves, and what both
/// writes have in common: order, repetition, limits, interruption, records.
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }
private typealias Drive = SaveShareDrive
private func list(_ folder: String, _ page: Int = 1) -> SaveShareEndpoint { .list(parent: folder, page: page, size: 200) }
private let post = SaveShareEndpoint.createFolder(parent: "f_1", name: "时轨之门")
/// A name of which nobody can say how the engine shows it.
private let unclear = "晴空&hellip;物语"
private func files(_ count: Int, _ prefix: String = "雾港的回声") -> [Drive.Entry] { (0..<count).map { .file("x_\($0)", "\(prefix) \($0).mkv") } }
private func same(_ a: [String: Any], _ b: [String: Any]) -> Bool { NSDictionary(dictionary: a) == NSDictionary(dictionary: b) }

private func checkCreation(_ base: URL) async throws {
    let rig = try await WriteRig(base)
    let reply = try await rig.createFolder()
    try expect(rig.calls == [list("0"), list("f_1"), post, list("f_1")], "the path, the names, the folder, and whether it is there: \(rig.calls)")
    let result: [String: Any] = ["accountId": rig.account, "parentFolderId": "f_1", "folderId": "new_1", "name": "时轨之门", "folderPath": "/电影/时轨之门",
                                 "created": true, "dirCacheRefreshed": true, "deduplicated": false]
    try expect(reply.ok && same(reply.result, result), "the whole result: \(reply)")
    try expect(rig.engine.signals == 1, "one signal for the new folder")
    let entry = try rig.journal().first ?? [:]
    try expect(try rig.journal().count == 1 && entry["state"] as? String == "succeeded" && entry["idempotencyKey"] as? String == WriteRig.key
               && entry["op"] as? String == "create_folder" && entry["accountId"] as? String == rig.account, "the journal says that it is done")
    let lines = try rig.records()
    try expect(lines.count == 2 && lines.map { $0["outcome"] as? String } == ["dispatched", "succeeded"], "two records")
    try expect(Set(lines[0].keys) == ["timestamp", "requestId", "idempotencyKey", "op", "accountId", "destinationFolderId", "outcome"]
               && lines[0]["requestId"] as? String == "r" && lines[0]["destinationFolderId"] as? String == "f_1", "what a record says before")
    try expect(Set(lines[1].keys) == Set(lines[0].keys).union(["dirCacheRefreshed"]) && lines[1]["dirCacheRefreshed"] as? Bool == true, "what a record says after")

    // At the root there is no path to look up, and a stopped engine gets no signal.
    let root = try await WriteRig(base)
    root.engine.stop()
    let top = try await root.createFolder(["parentFolderId": "0", "parentFolderPath": "/", "name": "Tom & Jerry's: e\u{301}"])
    try expect(root.calls == [list("0"), .createFolder(parent: "0", name: "Tom &amp; Jerry&#39;s： e\u{301}"), list("0")], "a folder at the top: \(root.calls)")
    try expect(top.ok && top.result["folderPath"] as? String == "/Tom & Jerry's: e\u{301}" && top.result["dirCacheRefreshed"] as? Bool == false, "without an engine nothing is refreshed: \(top)")

    // The name as the engine will show it, which is not always the one that was typed.
    let odd = try await WriteRig(base)
    let shown = try await odd.createFolder(["name": "a‛"])
    try expect(shown.result["name"] as? String == "a‛‛" && shown.result["folderPath"] as? String == "/电影/a‛‛" && odd.calls.contains(.createFolder(parent: "f_1", name: "a‛‛")), "the name that the engine shows: \(shown)")
}

private func checkExisting(_ base: URL) async throws {
    for (wanted, there) in [("时轨之门", "时轨之门"), ("Star Ring", "sTAR rING"), ("Caf\u{E9}", "CAFE\u{301}"), ("Strasse", "Stra\u{DF}e"), ("a: b", "A： B")] {
        let rig = try await WriteRig(base, Drive(["0": [.folder("f_1", "电影")], "f_1": [.file("x", "雾港的回声.mkv"), .folder("old", there), .file("y", unclear)]]))
        let reply = try await rig.createFolder(["name": wanted])
        let name = there == "A： B" ? "A: B" : there
        let result: [String: Any] = ["accountId": rig.account, "parentFolderId": "f_1", "folderId": "old", "name": name, "folderPath": "/电影/" + name,
                                     "created": false, "dirCacheRefreshed": false, "deduplicated": false]
        try expect(reply.ok && same(reply.result, result) && (reply.result["name"] as? String).map { Array($0.utf8) } == Array(name.utf8), "the folder that is there is used: \(there): \(reply)")
        try expect(rig.calls == [list("0"), list("f_1")] && (try rig.isUntouched()), "and nothing is sent or written down: \(there)")
        // Nothing is remembered of it either.
        rig.drive.set("f_1", [])
        try expect(try await rig.createFolder(["name": wanted]).result["created"] as? Bool == true, "the same key can still create it: \(there)")
    }
    let table: [(String, [Drive.Entry], String, [String: Any])] = [
        ("a file", [.file("x", "时轨之门")], "invalid_request", ["field": "name"]),
        ("a file and a folder", [.folder("a", "时轨之门"), .file("x", "时轨之门")], "invalid_request", ["field": "name"]),
        ("two folders", [.folder("a", "时轨之门"), .folder("b", "时轨之门")], "destination_missing", ["reason": "ambiguous_name"]),
        ("an unclear name", [.folder("a", "电影"), .file("x", unclear)], "unknown_cause", ["reason": "collision_check_incomplete"]),
        ("a folder without an ID", [.folder(nil, "时轨之门")], "unknown_cause", [:]),
        ("ten full pages", files(2_000), "unknown_cause", ["reason": "collision_check_incomplete"]),
        ("a match in ten full pages", [.folder("a", "时轨之门")] + files(1_999), "unknown_cause", ["reason": "collision_check_incomplete"]),
    ]
    for (label, entries, kind, rest) in table {
        let rig = try await WriteRig(base, Drive(["0": [.folder("f_1", "电影")], "f_1": entries]))
        let reply = try await rig.createFolder()
        try expect(reply.fails(kind, rest) && (try rig.isUntouched()), "\(label) prevents a new folder: \(reply)")
        try expect(rig.calls.count == (entries.count >= 2_000 ? 11 : 2), "\(label): \(rig.calls.count) requests")
    }
    // The match is the 226th entry, and the second page shows the first one again.
    let shifted = try await WriteRig(base, Drive(["0": [.folder("f_1", "电影")], "f_1": files(225) + [.folder("a", "时轨之门")]]))
    shifted.drive.instead { [drive = shifted.drive] in $0 == list("f_1", 2) ? drive.usual(list("f_1")) : nil }
    let unseen = try await shifted.createFolder()
    try expect(unseen.fails("unknown_cause", ["reason": "collision_check_incomplete"]) && (try shifted.isUntouched()), "an entry that was not shown: \(unseen)")
    let long = try await WriteRig(base, Drive(["0": [.folder("f_1", "电影")], "f_1": files(1_999)]))
    try expect(try await long.createFolder().ok && long.calls.count == 13, "a folder of 1999 entries is read to its end: \(long.calls.count)")
    // A name that WebDAV cannot show is still known.
    let family = try await WriteRig(base, Drive(["0": [.folder("f_1", "电影")], "f_1": [.file("x", "家\u{200D}人.mkv")]]))
    try expect(try await family.createFolder().ok, "a name that is only not representable leaves nothing open")
}

private func checkPath(_ base: URL) async throws {
    func deep(_ count: Int) -> ([String: [Drive.Entry]], String) {
        var tree = [String: [Drive.Entry]](), parent = "0"
        for level in 1...count { tree[parent] = [.file("n_\(level)", "层"), .folder("d_\(level)", "层")]; parent = "d_\(level)" }
        tree[parent] = []
        return (tree, String(repeating: "/层", count: count))
    }
    let (tree, path) = deep(16)
    let rig = try await WriteRig(base, Drive(tree))
    let reply = try await rig.createFolder(["parentFolderId": "d_16", "parentFolderPath": path])
    try expect(reply.ok && reply.result["folderPath"] as? String == path + "/时轨之门" && rig.calls.count == 16 + 3, "sixteen folders deep: \(reply)")

    let two: [String: [Drive.Entry]] = ["0": [.folder("f_1", "电影"), .file("x", "剧集")], "f_1": [.folder("f_2", "e\u{301}"), .folder("a", "双"), .folder("b", "双"), .folder(nil, "无号")], "f_2": []]
    let table: [(String, String, String, Int)] = [
        ("/没有", "f_1", "not_found", 1), ("/剧集", "f_1", "not_found", 1), ("/电影/没有", "f_1", "not_found", 2),
        // Unlike the check for existing names, a path is compared byte by byte.
        ("/电影/\u{E9}", "f_2", "not_found", 2), ("/电影/E\u{301}", "f_2", "not_found", 2),
        ("/电影", "f_2", "id_mismatch", 1), ("/电影", "0", "id_mismatch", 1), ("/", "f_1", "id_mismatch", 0), ("/电影/e\u{301}", "F_2", "id_mismatch", 2),
        ("/电影/双", "a", "ambiguous_name", 2),
        (path + "/层", "d_17", "not_resolved_within_limits", 0),
    ]
    for (path, id, reason, count) in table {
        let rig = try await WriteRig(base, Drive(two))
        let reply = try await rig.createFolder(["parentFolderId": id, "parentFolderPath": path])
        try expect(reply.fails("destination_missing", ["reason": reason]) && rig.calls.count == count && (try rig.isUntouched()), "\(path) is not \(id): \(reply), \(rig.calls.count)")
    }
    let nameless = try await WriteRig(base, Drive(two))
    try expect(try await nameless.createFolder(["parentFolderPath": "/电影/无号"]).fails("unknown_cause"), "a folder that cannot be asked about")

    // Ten pages of one folder, twenty of all.
    let wide = try await WriteRig(base, Drive(["0": files(2_000) + [.folder("f_1", "电影")], "f_1": []]))
    try expect(try await wide.createFolder().fails("destination_missing", ["reason": "not_resolved_within_limits"]) && wide.calls.count == 10, "ten pages of one folder: \(wide.calls.count)")
    let folders = { (id: String) -> [Drive.Entry] in [.folder(id, "层")] + files(1_400) }
    let many = try await WriteRig(base, Drive(["0": folders("a"), "a": folders("b"), "b": folders("c"), "c": []]))
    try expect(try await many.createFolder(["parentFolderId": "c", "parentFolderPath": "/层/层/层"]).fails("destination_missing", ["reason": "not_resolved_within_limits"])
               && many.calls.count == 20, "twenty pages of all folders: \(many.calls.count)")
    let second = try await WriteRig(base, Drive(["0": files(350) + [.folder("f_1", "电影")], "f_1": []]))
    try expect(try await second.createFolder().ok && Array(second.calls.prefix(3)) == [list("0"), list("0", 2), list("f_1")], "a folder on the second page")
}

private func checkInvalid(_ base: URL) async throws {
    let rig = try await WriteRig(base)
    let gone: Any = NSNull()
    let common: [(String, Any)] = [
        ("idempotencyKey", gone), ("idempotencyKey", "key-00000000001"), ("idempotencyKey", String(repeating: "k", count: 129)), ("idempotencyKey", "key 0000000000 1"),
        ("expectedAccountId", gone), ("expectedAccountId", "acct_0"),
    ]
    let ids: [Any] = [gone, "", "a/b", 7, String(repeating: "f", count: 129)]
    let paths: [Any] = [gone, "", "电影", "/电影/", "//电影", "/电影//剧集", "/./电影", "/电影/..", "/电\\影", "/电\u{200B}影", "/a%2Fb", "/a%2e", "/" + String(repeating: "a", count: 2_048)]
    let names: [Any] = [gone, "", " 时轨之门", "时轨之门\u{3000}", ".", "..", "a/b", "a\\b", "a\u{7}b", "a\u{200D}b", "a%2Fb", String(repeating: "a", count: 256)]
    for (field, value) in common + ids.map({ ("parentFolderId", $0) }) + paths.map({ ("parentFolderPath", $0) }) + names.map({ ("name", $0) }) {
        try expect(try await rig.createFolder([field: value]).fails("invalid_request", ["field": field]), "\(field) is refused: \(value)")
    }
    for (field, value) in common + ids.map({ ("destinationFolderId", $0) }) + paths.map({ ("destinationFolderPath", $0) })
        + [("shareUrl", gone), ("shareUrl", SaveShareDrive.link + "?"), ("passcode", ""), ("expectedTopLevelItemCount", 0), ("expectedTopLevelItemCount", 101),
           ("expectedTopLevelItemCount", "1"), ("expectedTopLevelItemCount", 1.5)] {
        try expect(try await rig.save([field: value]).fails("invalid_request", ["field": field]), "\(field) is refused for a save: \(value)")
    }
    for (op, request, optional) in [("create_folder", rig.folderRequest(), []), ("save_share", rig.saveRequest(), ["passcode"])] as [(String, [String: Any], [String])] {
        for field in request.keys where !optional.contains(field) {
            try expect(try await rig.rig.call(op, request.filter { $0.key != field }).fails("invalid_request", ["field": field]), "\(op) needs \(field)")
        }
    }
    // The path of the new folder has to be a path as well.
    let edge = "/" + String(repeating: "a", count: 2_000)
    try expect(try await rig.createFolder(["parentFolderPath": edge, "name": String(repeating: "b", count: 47)]).fails("invalid_request", ["field": "name"]), "a path that would be too long")
    try expect(rig.calls.isEmpty && (try rig.isUntouched()), "a wrong request reaches no provider")
    try expect(try await rig.createFolder(["parentFolderPath": edge, "name": String(repeating: "b", count: 46)]).fails("destination_missing", ["reason": "not_found"]), "the longest path")
}

private func checkSignIn(_ base: URL) async throws {
    for save in [false, true] {
        let rig = try await WriteRig(base)
        func send(_ change: [String: Any] = [:]) async throws -> ProviderRig.Reply { save ? try await rig.save(change) : try await rig.createFolder(change) }
        let other = "acct_" + String(repeating: "0", count: 32)
        try expect(try await send(["expectedAccountId": other]).fails("account_mismatch") && rig.calls.isEmpty, "another account is refused")
        rig.rig.holder.install(ProviderRig.cookie)
        try expect(try await send(["expectedAccountId": other]).fails("account_mismatch") && rig.calls == [.accountInfo], "also if the account has to be asked for first")
        try expect(try await send(["expectedAccountId": other]).fails("account_mismatch") && rig.calls == [.accountInfo], "and it is asked for once")
        rig.rig.holder.clear()
        try expect(try await send().fails("unknown_cause", ["reason": "credential_unavailable"]) && rig.calls.count == 1, "no cookie, no write")
        rig.rig.holder.install(ProviderRig.cookie)
        for (status, code, kind, rest) in [(401, 0, "not_signed_in", [:]), (200, 31001, "not_signed_in", [:]), (403, 7, "unknown_cause", ["httpStatus": 403, "providerCode": 7])] as [(Int, Int, String, [String: Any])] {
            rig.drive.instead { $0 == .accountInfo ? nil : Drive.json(["code": code, "status": status], status) }
            try expect(try await send().fails(kind, rest) && (try rig.isUntouched()), "a refusal before sending is said as it is: \(status), \(code)")
        }
        rig.drive.instead { _ in
            var answer = Drive.json(["code": 0], 401)
            answer.setCookie = ["session", "other"].map { $0 + "=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/" }
            return answer
        }
        _ = try await rig.rig.call("list_folders")
        let calls = rig.calls
        try expect(try await send().fails("not_signed_in") && rig.calls == calls, "no write once the provider has taken the sign-in away")
        rig.drive.instead(nil)
        rig.rig.holder.install(ProviderRig.cookie)
        rig.rig.credential.isPresent = { false }
        try expect(try await send().fails("not_signed_in"), "a sign-in that has left the Keychain")
        rig.rig.credential.isPresent = { throw URLError(.unknown) }
        try expect(try await send().fails("unknown_cause") && rig.calls == calls && (try rig.isUntouched()), "and one of which nobody can say")
        rig.rig.credential.isPresent = { true }
        try expect(try await send().ok, "and the key can be used again")
        let watchers = Mirror(reflecting: rig.rig.session).descendant("watchers") as? [UUID: @Sendable () -> Void]
        try expect(watchers?.isEmpty == true, "nothing stays behind in the session")
    }
}

/// What a second request with the same key gets, in this run and in the next.
private func checkRepetition(_ base: URL) async throws {
    let rig = try await WriteRig(base)
    let first = try await rig.createFolder(), before = rig.calls
    let again = try await rig.createFolder()
    try expect(again.ok && same(again.result, first.result.merging(["deduplicated": true]) { $1 }) && rig.calls == before, "the first answer once more: \(again)")
    try expect(try await rig.createFolder(["name": "晴空物语"]).fails("invalid_request", ["field": "idempotencyKey"]), "the key of another request")
    try expect(try await rig.createFolder(["parentFolderId": "0", "parentFolderPath": "/"]).fails("invalid_request", ["field": "idempotencyKey"]), "the key of another folder")
    try expect(rig.calls == before && rig.engine.signals == 1 && (try rig.records().count) == 2, "a repetition does nothing")
    try expect(try await rig.save().ok, "the other operation has keys of its own")
    // Without a sign-in it is still known; that needs no provider.
    rig.rig.holder.clear()
    try expect(try await rig.createFolder().result["deduplicated"] as? Bool == true, "a repetition needs no sign-in")

    let next = try await WriteRig(base, rig.drive, at: rig.folder)
    try expect(try await next.createFolder().fails("outcome_unknown", ["reason": "already_executed_before_restart"]) && next.calls.isEmpty, "the next launch only knows that it was sent")
    try expect(try next.records().count == 4, "a finished write gets no further record")

    let lost = try await WriteRig(base)
    lost.drive.instead { $0 == post ? Drive.json(["code": 5, "status": 500], 500) : nil }
    let numbers: [String: Any] = ["reason": "provider_error_after_dispatch", "httpStatus": 500, "providerCode": 5]
    for _ in 0..<2 { try expect(try await lost.createFolder().fails("outcome_unknown", numbers) && lost.writes == 1, "an unknown end stays unknown, and is not tried again") }
    try expect(try lost.states() == ["unknown_final"] && lost.outcomes() == ["dispatched", "outcome_unknown"] && lost.records()[1]["reason"] as? String == "provider_error_after_dispatch"
               && lost.engine.signals == 0, "and is written down as such")
}

/// Everything that can happen to a folder once its request is out.
private func checkAfterSending(_ base: URL) async throws {
    let table: [(String, SaveShareFixtureResponse, [String: Any])] = [
        ("401", Drive.json(["code": 0], 401), ["reason": "provider_error_after_dispatch", "httpStatus": 401]),
        ("31001", Drive.json(["code": 31001, "status": 401]), ["reason": "provider_error_after_dispatch", "httpStatus": 200, "providerCode": 31001]),
        ("no ID", Drive.data([:]), ["reason": "unrecognized_provider_response"]),
        ("not JSON", .init(status: 200, body: Data("ok".utf8)), ["reason": "unrecognized_provider_response"]),
    ]
    for (label, response, rest) in table {
        let rig = try await WriteRig(base)
        rig.drive.instead { $0 == post ? response : nil }
        let reply = try await rig.createFolder()
        try expect(reply.fails("outcome_unknown", rest) && rig.writes == 1 && rig.calls.last == post, "\(label) after sending: \(reply)")
        try expect(try await rig.rig.call("status").result["signedIn"] as? Bool == true, "\(label) after sending does not sign out")
    }
    // The folder is certain; only its place in the listing is not.
    let slow = try await WriteRig(base)
    slow.drive.delay = 3
    let late = try await slow.createFolder()
    try expect(late.result["dirCacheRefreshed"] as? Bool == true && slow.calls.count == 3 + 4 && slow.engine.signals == 1, "it is waited for: \(slow.calls.count)")

    let answers: [(String, @Sendable () async throws -> SaveShareFixtureResponse?)] = [
        ("an error", { throw URLError(.networkConnectionLost) }), ("a refusal", { Drive.json(["code": 31001], 401) }), ("no answer", { try await Task.sleep(for: .seconds(60)); return nil }),
    ]
    for (label, answer) in answers {
        let rig = try await WriteRig(base, limits: { $0.folderSendTimeout = 0.5 })
        rig.drive.instead { [drive = rig.drive] in $0 == list("f_1") && !drive.children(of: "f_1").isEmpty ? try await answer() : nil }
        let start = ContinuousClock.now, reply = try await rig.createFolder()
        try expect(reply.ok && reply.result["created"] as? Bool == true && reply.result["dirCacheRefreshed"] as? Bool == false && rig.engine.signals == 0, "\(label) while waiting leaves the folder certain: \(reply)")
        try expect(start.duration(to: .now) < .seconds(3) && rig.calls.count == 4 && (try rig.states()) == ["succeeded"], "\(label) while waiting: \(rig.calls.count)")
    }
    let hidden = try await WriteRig(base, limits: { $0.folderSendTimeout = 0.3 })
    hidden.drive.delay = 1_000_000
    let never = try await hidden.createFolder()
    try expect(never.ok && never.result["dirCacheRefreshed"] as? Bool == false && hidden.calls.count > 5, "a folder that never appears")

    let calm = try await WriteRig(base, limits: { $0.folderSendTimeout = 1; $0.pollInterval = 0.2 })
    calm.drive.delay = 1_000_000
    try expect(try await calm.createFolder().ok && (2...6).contains(calm.calls.count - 3), "with a pause between two questions: \(calm.calls.count - 3)")
    // One time for both, so that what the request took is missing from the wait.
    let shared = try await WriteRig(base, limits: { $0.folderSendTimeout = 1.5 })
    shared.drive.delay = 1_000_000
    shared.drive.instead { if $0 == post { try await Task.sleep(for: .seconds(1)) }; return nil }
    let start = ContinuousClock.now
    try expect(try await shared.createFolder().ok && start.duration(to: .now) < .seconds(2.2), "the wait gets no time of its own: \(start.duration(to: .now))")
}

private func checkTime(_ base: URL) async throws {
    let calls: [SaveShareEndpoint] = [list("0"), list("f_1"), post]
    for (index, call) in calls.enumerated() {
        let isSent = index == 2
        let rig = try await WriteRig(base, limits: { $0.folderCheckTimeout = isSent ? 60 : 0.3; $0.folderSendTimeout = isSent ? 0.3 : 60 })
        rig.drive.instead { if $0 == call { try await Task.sleep(for: .seconds(60)) }; return nil }
        let start = ContinuousClock.now, reply = try await rig.createFolder()
        try expect(isSent ? reply.fails("outcome_unknown", ["reason": "task_timeout"]) : reply.fails("unknown_cause", ["reason": "timeout"]), "no answer to request \(index): \(reply)")
        try expect(start.duration(to: .now) < .seconds(3), "no answer to request \(index) ends in time")
        try expect(isSent ? try rig.states() == ["unknown_final"] : try rig.isUntouched(), "no answer to request \(index): what is written down")
        rig.drive.instead(nil)
        let again = try await rig.createFolder()
        try expect(isSent ? again.fails("outcome_unknown", ["reason": "task_timeout"]) && rig.writes == 1 : again.ok, "no answer to request \(index): the same key again: \(again)")
    }
}

/// The switch, the account and the connection, at every step of both writes.
private func checkInterruptions(_ base: URL) async throws {
    enum Event: CaseIterable { case switchOff, signOut, otherAccount, disconnect }
    for save in [false, true] {
        let whole = try await WriteRig(base)
        try expect(save ? try await whole.save().ok : try await whole.createFolder().ok, "without an interruption")
        guard let sending = whole.calls.firstIndex(where: { if case .save = $0 { true } else { $0 == post } }) else { throw ProviderCheck("no write") }
        for event in Event.allCases {
            for index in whole.calls.indices {
                final class Box: @unchecked Sendable { weak var rig: WriteRig?; var left = 0, caller: Task<ProviderRig.Reply, Error>? }
                let box = Box(), rig = try await WriteRig(base)
                box.rig = rig; box.left = index
                rig.drive.instead { _ in
                    defer { box.left -= 1 }
                    guard box.left == 0, let rig = box.rig?.rig else { return nil }
                    switch event {
                    case .switchOff: rig.session.disable(); rig.holder.clear()
                    case .signOut: rig.holder.clear()
                    case .otherAccount: rig.holder.install("session=another")
                    case .disconnect: _ = await eventually { box.caller != nil }; box.caller?.cancel()
                    }
                    return nil
                }
                let caller = Task { save ? try await rig.save() : try await rig.createFolder() }
                box.caller = caller
                let reply = try await caller.value, label = "\(save ? "save" : "folder"), \(event) at request \(index)"
                if index < sending {
                    let kind = switch event { case .switchOff, .disconnect: "entry_disabled"; case .signOut: "not_signed_in"; case .otherAccount: "account_mismatch" }
                    try expect(reply.fails(kind), "\(label): \(reply)")
                    try expect(await eventually { rig.calls.count <= index + 1 } && (try rig.isUntouched()), "\(label): nothing was sent")
                } else {
                    try expect(reply.ok && rig.calls == whole.calls, "\(label): what was sent is finished: \(reply)")
                    try expect(Set(rig.cookies) == [ProviderRig.cookie], "\(label): with the sign-in it began with")
                    try expect(try rig.states() == ["succeeded"] && rig.outcomes() == ["dispatched", "succeeded"] && rig.engine.signals == 1, "\(label): and written down")
                }
            }
        }
    }
}

/// Between the last check and the request: the files, and what may happen meanwhile.
private func checkLastStep(_ base: URL) async throws {
    final class Hook: @unchecked Sendable { var action: (() -> Void)?; var calls = 0 }
    /// Runs when the journal takes the time of the entry that it is about to write.
    func rig(_ hook: Hook, limit: TimeInterval = 60) async throws -> WriteRig {
        try await WriteRig(base, limits: { $0.folderCheckTimeout = limit }, wall: { hook.calls += 1; if hook.calls == 2 { hook.action?() }; return Date() })
    }
    for (label, kind, action) in [("switch", "entry_disabled", { $0.session.disable() }), ("sign-out", "not_signed_in", { $0.holder.clear() }), ("account", "account_mismatch", { $0.holder.install("session=another") })]
        as [(String, String, (ProviderRig) -> Void)] {
        let hook = Hook(), rig = try await rig(hook)
        hook.calls = 0; hook.action = { action(rig.rig) }
        let reply = try await rig.createFolder()
        try expect(reply.fails(kind) && hook.calls >= 2 && rig.writes == 0, "\(label) turned right before sending: \(reply)")
        try expect(try rig.journal().isEmpty && rig.outcomes() == ["dispatched", "not_sent"], "\(label): it is written down that nothing was sent: \(try rig.outcomes())")
    }
    // The time is over, or nobody waits for the answer any more.
    for isGone in [false, true] {
        final class Caller: @unchecked Sendable { var task: Task<ProviderRig.Reply, Error>? }
        let hook = Hook(), caller = Caller(), rig = try await rig(hook, limit: isGone ? 60 : 0.5)
        hook.calls = 0
        hook.action = {
            guard isGone else { return Thread.sleep(forTimeInterval: 1) }
            while caller.task == nil { usleep(1_000) }
            caller.task?.cancel()
        }
        let task = Task { try await rig.createFolder() }
        caller.task = task
        let reply = try await task.value
        try expect(isGone ? reply.fails("entry_disabled") : reply.fails("unknown_cause", ["reason": "timeout"]), "\(isGone ? "disconnected" : "late") right before sending: \(reply)")
        try expect(await eventually { (try? rig.outcomes()) == ["dispatched", "not_sent"] } && rig.writes == 0 && (try rig.journal().isEmpty), "and nothing was sent: \(try rig.outcomes())")
    }
    // A journal that cannot be written.
    let closed = try await WriteRig(base)
    chmod(closed.folder.path, 0o500)
    let refused = try await closed.createFolder()
    chmod(closed.folder.path, 0o700)
    try expect(refused.fails("unknown_cause") && (try closed.isUntouched()), "no journal, no write: \(refused)")
    try expect(try await closed.createFolder().ok, "the key is still free")
    chmod(closed.folder.path, 0o500)
    let second = try await closed.createFolder(["idempotencyKey": "key-0000000000-2", "name": "晴空物语"])
    chmod(closed.folder.path, 0o700)
    try expect(second.fails("unknown_cause") && closed.writes == 1 && (try closed.outcomes()) == ["dispatched", "succeeded", "not_sent"], "the journal comes before the record: \(try closed.outcomes())")
    // Records that cannot be written.
    let blocked = try await WriteRig(base), records = blocked.folder.appendingPathComponent("SaveShare-Records.jsonl")
    try FileManager.default.createDirectory(at: records, withIntermediateDirectories: false)
    try expect(try await blocked.createFolder().fails("unknown_cause") && blocked.writes == 0 && (try blocked.journal().isEmpty), "no record, no write")
    try FileManager.default.removeItem(at: records)
    try expect(try await blocked.createFolder().ok, "nor does that use up the key")
    // Afterwards the answer counts, not the files.
    let late = try await WriteRig(base)
    late.drive.instead { [folder = late.folder] in if $0 == post { chmod(folder.path, 0o500) }; return nil }
    let reply = try await late.createFolder()
    chmod(late.folder.path, 0o700)
    try expect(reply.ok && (try late.states()) == ["dispatched_unknown"], "a finished write is said to be finished: \(reply)")
    let next = try await WriteRig(base, late.drive, at: late.folder)
    try expect(try next.states() == ["unknown_final"] && next.outcomes().last == "outcome_unknown", "a launch right now could not say how it ended")
    try expect(try await late.createFolder().result["deduplicated"] as? Bool == true && (try late.states()) == ["succeeded"], "a later request corrects the file")
}

private func checkRates(_ base: URL) async throws {
    final class Clock: @unchecked Sendable { var time = ContinuousClock.now }
    let clock = Clock(), rig = try await WriteRig(base, now: { clock.time })
    for number in 0..<12 { try expect(try await rig.createFolder(["idempotencyKey": "key-0000000000-\(number)", "name": "\(number)"]).ok, "twelve folders a minute") }
    clock.time = clock.time.advanced(by: .seconds(20))
    let more: [String: Any] = ["idempotencyKey": "key-0000000000-x", "name": "x"]
    let full = try await rig.createFolder(more)
    try expect(full.fails("rate_limited", ["retryAfterSeconds": 40]) && rig.writes == 12 && (try rig.journal().count) == 12 && (try rig.records().count) == 24, "the thirteenth waits: \(full)")
    try expect(try await rig.createFolder(["idempotencyKey": "key-0000000000-3", "name": "3"]).result["deduplicated"] as? Bool == true, "a repetition needs no room")
    for number in 0..<6 { try expect(try await rig.save(["idempotencyKey": "key-0000000000-\(number)", "destinationFolderId": "0", "destinationFolderPath": "/", "shareUrl": SaveShareDrive.link + "\(number)"]).ok || number > 0, "saves have a limit of their own") }
    clock.time = clock.time.advanced(by: .seconds(40))
    try expect(try await rig.createFolder(more).ok, "after a minute there is room again")

    // All requests of one write count as one read.
    let reads = try await WriteRig(base, limits: { $0.readRate = 2 }, now: { clock.time })
    try expect(try await reads.save().ok, "one read for the account, one for the save")
    let refused = try await reads.createFolder()
    try expect(refused.fails("rate_limited", ["retryAfterSeconds": 60]) && reads.writes == 1, "a write above the rate of reads: \(refused)")
    // One entry has about 300 bytes.
    let small = try await WriteRig(base, limits: { $0.journalBytes = 500 }, now: { clock.time })
    try expect(try await small.createFolder().ok, "a journal with room for one entry")
    try expect(try await small.createFolder(more).fails("rate_limited", ["retryAfterSeconds": 86_400]) && small.writes == 1 && (try small.records().count) == 2, "a full journal")

    let damaged = try await WriteRig(base)
    try Data("{".utf8).write(to: damaged.folder.appendingPathComponent("SaveShare-Journal.json"))
    let next = try await WriteRig(base, damaged.drive, at: damaged.folder)
    for reply in [try await next.createFolder(), try await next.save()] {
        try expect(reply.fails("unknown_cause", ["reason": "journal_corrupt"]) && next.calls.isEmpty, "no write after damage: \(reply)")
    }
    try expect(try await next.rig.call("list_folders").ok, "reading goes on")
}

private func checkOneAtATime(_ base: URL) async throws {
    final class Gate: @unchecked Sendable {
        let lock = NSLock(); var isOpen = false
        func open() { lock.withLock { isOpen = true } }
        func wait() async throws { while !lock.withLock({ isOpen }) { try await Task.sleep(for: .milliseconds(5)) } }
    }
    for stage in [list("f_1"), post] {
        let rig = try await WriteRig(base), gate = Gate()
        try expect(try await rig.createFolder(["idempotencyKey": "key-0000000000-0", "name": "晴空物语"]).ok, "an earlier write")
        rig.drive.instead { if $0 == stage { try await gate.wait() }; return nil }
        let before = rig.calls.count, running = Task { try await rig.createFolder() }
        try expect(await eventually { rig.calls.count > before && rig.calls.last == stage }, "a write is running")
        try expect(try await rig.save(["idempotencyKey": "key-0000000000-3"]).fails("busy"), "a save has to wait")
        try expect(try await rig.createFolder(["idempotencyKey": "key-0000000000-2"]).fails("busy"), "a second folder has to wait")
        try expect(try await rig.createFolder().fails("busy"), "also one with the same key")
        try expect(try await rig.createFolder(["idempotencyKey": "key-0000000000-0", "name": "晴空物语"]).result["deduplicated"] as? Bool == true, "a repetition does not")
        try expect(try await rig.rig.call("list_folders").ok, "nor does a read")
        gate.open()
        try expect(try await running.value.ok, "the first one ends")
        try expect(try await rig.save(["idempotencyKey": "key-0000000000-3"]).ok, "and makes room")
    }
    // The end of a write is news to `status`.
    let rig = try await WriteRig(base, limits: { $0.statusCache = 60 })
    _ = try await rig.rig.call("status")
    try expect(rig.calls.isEmpty, "the space is known")
    _ = try await rig.createFolder()
    _ = try await rig.rig.call("status")
    try expect(rig.calls.last == .member, "until a write has ended")
    let lost: [String: Any] = ["idempotencyKey": "key-0000000000-2", "name": "晴空物语"]
    rig.drive.instead { $0 == .createFolder(parent: "f_1", name: "晴空物语") ? Drive.json(["code": 5, "status": 500], 500) : nil }
    try expect(try await rig.createFolder(lost).fails("outcome_unknown", ["reason": "provider_error_after_dispatch", "httpStatus": 500, "providerCode": 5]), "a write with an unknown end")
    _ = try await rig.rig.call("status")
    try expect(rig.calls.last == .member, "however it has ended")

    // A repetition may hear of the end before the write itself has answered.
    final class Hold: @unchecked Sendable {
        let reached = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        func wait() { reached.signal(); _ = goOn.wait(timeout: .now() + 5) }
    }
    for isLost in [false, true] {
        let hold = Hold(), rig = try await WriteRig(base, limits: { $0.statusCache = 60 }, report: { _ in hold.wait() })
        if isLost { rig.drive.instead { if case .createFolder = $0 { return Drive.json(["code": 5, "status": 500], 500) }; return nil } }
        let first = Task { try await rig.createFolder() }
        try expect(await eventually { hold.reached.wait(timeout: .now()) == .success }, "the end is known, the answer is not out")
        let repeated = try await rig.createFolder()
        try expect(isLost ? repeated.fails("outcome_unknown", ["reason": "provider_error_after_dispatch", "httpStatus": 500, "providerCode": 5]) : repeated.result["deduplicated"] as? Bool == true, "a repetition is told: \(repeated)")
        _ = try await rig.rig.call("status")
        try expect(rig.calls.last == .member, "and no status after it knows only the old space")
        hold.goOn.signal()
        _ = try await first.value
    }

    // A status that began before the end of the write knows only the old space.
    let status = try await WriteRig(base, limits: { $0.statusCache = 60 })
    let gate = Gate(), end = Gate()
    status.drive.instead { if $0 == .accountInfo { try await gate.wait() }; return nil }
    status.rig.holder.install(ProviderRig.cookie)
    let asked = Task { try await status.rig.call("status") }
    try expect(await eventually { status.calls == [.member, .accountInfo] }, "a status is asked for")
    status.drive.instead(nil)
    try expect(try await status.createFolder().ok, "a write ends meanwhile")
    gate.open()
    _ = try await asked.value
    let count = status.calls.count
    _ = try await status.rig.call("status")
    try expect(status.calls.count > count, "the answer from before the write is not kept")
    // The same if the write belongs to the sign-in before.
    status.drive.instead { if $0 == .createFolder(parent: "f_1", name: "晴空物语") { try await end.wait() }; return nil }
    let old = Task { try await status.createFolder(lost) }
    try expect(await eventually { status.writes == 2 }, "a second write is sent")
    status.rig.holder.install(ProviderRig.cookie)
    _ = try await status.rig.call("status")
    end.open()
    try expect(try await old.value.ok, "and ends after a new sign-in")
    let before = status.calls.count
    _ = try await status.rig.call("status")
    try expect(status.calls.count > before, "which does not know the new space either")
}

/// What the provider renews during a write stays with that write.
private func checkCookies(_ base: URL) async throws {
    for save in [true, false] {
        let rig = try await WriteRig(base)
        final class Count: @unchecked Sendable { var value = 0 }
        let count = Count()
        rig.drive.instead { [drive = rig.drive] endpoint in
            count.value += 1
            var answer = drive.usual(endpoint)
            answer.setCookie = ["session=\(count.value); Path=/"]
            return answer
        }
        try expect(save ? try await rig.save().ok : try await rig.createFolder().ok, "a write with renewed cookies")
        let expected = ["session=first; other=kept"] + (1..<rig.calls.count).map { "session=\($0); other=kept" }
        try expect(rig.cookies == expected, "each request has the newest cookie: \(rig.cookies)")
        rig.drive.instead(nil)
        _ = try await rig.rig.call("list_folders")
        try expect(rig.cookies.last == ProviderRig.cookie, "the shared sign-in is as it was: \(rig.cookies.last ?? "")")
    }
}

func runSaveShareFolderChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("QuarkFS-SaveShare-Folder-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, (URL) async throws -> Void)] = [
        ("creation", checkCreation), ("existing", checkExisting), ("path", checkPath), ("invalid", checkInvalid), ("sign-in", checkSignIn),
        ("repetition", checkRepetition), ("after sending", checkAfterSending), ("time", checkTime), ("interruptions", checkInterruptions),
        ("last step", checkLastStep), ("rates", checkRates), ("one at a time", checkOneAtATime), ("cookies", checkCookies),
    ]
    let stray = SaveShareStub.strayRequests
    var failed = [String]()
    for (name, check) in groups { do { try await check(base) } catch { failed.append("\(name): \(error)") } }
    if SaveShareStub.strayRequests != stray { failed.append("a request that is not allowed") }
    guard failed.isEmpty else { throw ProviderCheck("save-share folder: " + failed.joined(separator: " | ")) }
    print("PASS: \(groups.count) save-share folder and write groups (creation, existing names, paths, requests, repetition, time, interruptions, files, rates, cookies)")
}
