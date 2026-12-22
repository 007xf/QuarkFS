import Foundation
import QuarkFSCore

/// `save_share` from the request to the answer. What every write does is in
/// `SaveShareFolderChecks`.
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }
private typealias Drive = SaveShareDrive
private func list(_ folder: String, _ page: Int = 1) -> SaveShareEndpoint { .list(parent: folder, page: page, size: 200) }
private let token = SaveShareEndpoint.shareToken(id: Drive.share, passcode: Drive.passcode)
private func detail(_ page: Int = 1) -> SaveShareEndpoint { .shareDetail(id: Drive.share, token: Drive.shareToken, parent: "0", page: page) }
private let poll = SaveShareEndpoint.task(id: Drive.task, poll: 0)
private let unclear = "晴空&hellip;物语", joined = "家\u{200D}人.mkv"
private let folders = ["0": [Drive.Entry.folder("f_1", "电影")]]
private func drive(_ share: [Drive.Entry]) -> Drive { drive([], share) }
private func drive(_ inside: [Drive.Entry], _ share: [Drive.Entry]) -> Drive { Drive(folders.merging(["f_1": inside]) { $1 }, share: ["0": share]) }
private func isPost(_ endpoint: SaveShareEndpoint) -> Bool { if case .save = endpoint { true } else { false } }
private func isList(_ endpoint: SaveShareEndpoint) -> Bool { if case .list = endpoint { true } else { false } }

private let season: [String: [Drive.Entry]] = [
    "0": [.folder("s_d", "星环战记"), .file("s_1", "雾港的回声.mkv", 10, type: "video/x-matroska")],
    "s_d": [.file("s_2", "E02.MKV", 20), .file("s_3", "E01.srt", 3, type: "application/x-subrip"), .folder("s_e", "花絮")],
    "s_e": [.file("s_4", "预告", 7, type: "video/mp4")],
]
private extension ProviderRig.Reply {
    var items: [[String: Any]] { result["savedItems"] as? [[String: Any]] ?? [] }
    var paths: [String] { items.compactMap { $0["path"] as? String } }
    var listing: String { result["listing"] as? String ?? "" }
    var skipped: Int { result["skippedItemCount"] as? Int ?? -1 }
}
/// Saved, whatever could be said about the files.
private func isSaved(_ rig: WriteRig, _ reply: ProviderRig.Reply, _ listing: String, _ count: Int) throws -> Bool {
    try reply.ok && reply.listing == listing && reply.items.count == count && reply.result["savedFileCount"] as? Int == count
        && rig.writes == 1 && rig.engine.signals == 1 && reply.result["dirCacheRefreshed"] as? Bool == true
        && rig.states() == ["succeeded"] && rig.outcomes() == ["dispatched", "succeeded"]
}

private func checkWhole(_ base: URL) async throws {
    let rig = try await WriteRig(base, Drive(folders.merging(["f_1": [.file("old", "旧.mkv")]]) { $1 }, share: season))
    let reply = try await rig.save(["expectedTopLevelItemCount": 2])
    let save = SaveShareEndpoint.save(share: Drive.share, token: Drive.shareToken, ids: ["s_d", "s_1"], tokens: ["t/s_d", "t/s_1"], destination: "f_1")
    try expect(rig.calls == [token, detail(), list("0"), list("f_1"), .member, save, poll, list("f_1"), list("new_1"), list("new_4")], "exactly these requests: \(rig.calls)")
    let items: [[String: Any]] = [
        ["path": "/电影/星环战记/E01.srt", "sizeBytes": 3, "isVideo": false, "formatType": "application/x-subrip"],
        ["path": "/电影/星环战记/E02.MKV", "sizeBytes": 20, "isVideo": true],
        ["path": "/电影/星环战记/花絮/预告", "sizeBytes": 7, "isVideo": true, "formatType": "video/mp4"],
        ["path": "/电影/雾港的回声.mkv", "sizeBytes": 10, "isVideo": true, "formatType": "video/x-matroska"],
    ]
    let result: [String: Any] = ["accountId": rig.account, "destinationFolderId": "f_1", "destinationFolderPath": "/电影", "savedItems": items, "savedFileCount": 4,
                                 "skippedItemCount": 0, "listing": "complete", "dirCacheRefreshed": true, "deduplicated": false]
    try expect(try isSaved(rig, reply, "complete", 4) && NSDictionary(dictionary: reply.result) == NSDictionary(dictionary: result), "the whole result, sorted: \(reply.result)")
    let lines = try rig.records(), common: Set = ["timestamp", "requestId", "idempotencyKey", "op", "accountId", "shareIdHash", "destinationFolderId", "outcome"]
    try expect(Set(lines[0].keys) == common && (lines[0]["shareIdHash"] as? String)?.count == 16 && lines[0]["op"] as? String == "save_share", "what a record says before: \(lines[0])")
    try expect(Set(lines[1].keys) == common.union(["savedFileCount", "totalSizeBytes", "dirCacheRefreshed"]) && lines[1]["savedFileCount"] as? Int == 4
               && lines[1]["totalSizeBytes"] as? Int == 40, "what a record says after: \(lines[1])")

    let hash = try SaveShareRecord.shareIdHash(Drive.share, salt: rig.folder.appendingPathComponent("SaveShare-Salt.json"))
    try expect(lines.allSatisfy { $0["shareIdHash"] as? String == hash }, "which share it was, for somebody who has the salt")

    let root = try await WriteRig(base)
    root.engine.stop()
    let top = try await root.save(["destinationFolderId": "0", "destinationFolderPath": "/"])
    try expect(top.paths == ["/星环战记.mkv"] && top.result["dirCacheRefreshed"] as? Bool == false && root.calls.filter(isList) == [list("0"), list("0")], "a save at the top, without an engine: \(top)")
    // Sorted by bytes, not as a person would: "Z" comes before "a", and U+FF5E before U+1F600.
    let order = try await WriteRig(base, drive(["a", "Z", "\u{1F600}", "x～", "é1", "e\u{301}2"].enumerated().map { .file("s_\($0)", $1) }))
    let sorted = try await order.save().paths.map { Array($0.utf8) }
    try expect(sorted.count == 6 && zip(sorted, sorted.dropFirst()).allSatisfy { $0.lexicographicallyPrecedes($1) }, "sorted by the bytes of the path")
}

private func checkRefusals(_ base: URL) async throws {
    let film = Drive.Entry.file("s_1", "星环战记.mkv", 10)
    func many(_ count: Int) -> [Drive.Entry] { (0..<count).map { .file("s_\($0)", "第\($0)集.mkv") } }
    func others(_ count: Int) -> [Drive.Entry] { (0..<count).map { .file("x_\($0)", "旧 \($0).mkv") } }
    var noToken = film; noToken.token = nil
    var empty = film; empty.token = ""
    typealias Case = (label: String, drive: Drive, change: [String: Any], kind: String, rest: [String: Any], calls: Int)
    let saveable = "share_not_saveable", incomplete: [String: Any] = ["reason": "collision_check_incomplete"], conflict: [String: Any] = ["reason": "name_conflict"]
    var table: [Case] = [
        ("an empty share", drive([]), [:], saveable, ["reason": "empty_share"], 2),
        ("an empty share that was not empty", drive([]), ["expectedTopLevelItemCount": 1], saveable, ["reason": "empty_share"], 2),
        ("101 items", drive(many(101)), ["expectedTopLevelItemCount": 100], saveable, ["reason": "too_many_top_level_items"], 4),
        ("160 items, of which the last are not read", drive(many(160)), [:], saveable, ["reason": "too_many_top_level_items"], 4),
        ("another number", drive(many(2)), ["expectedTopLevelItemCount": 1], saveable, ["reason": "changed_since_inspection"], 2),
        ("an item without an ID", drive([film, .file(nil, "雾港的回声.mkv")]), [:], "unknown_cause", [:], 2),
        ("an item without a token", drive([noToken]), [:], "unknown_cause", [:], 2),
        ("an item with an empty token", drive([empty]), [:], "unknown_cause", [:], 2),
        ("another folder", drive([film]), ["destinationFolderPath": "/剧集"], "destination_missing", ["reason": "not_found"], 3),
        ("another ID", drive([film]), ["destinationFolderId": "f_2"], "destination_missing", ["reason": "id_mismatch"], 3),
        ("an unclear name in the share", drive([film, .file("s_2", unclear)]), [:], saveable, incomplete, 4),
        ("an unclear name in the folder", drive([.folder("x", unclear)], [film]), [:], saveable, incomplete, 4),
        ("ten full pages", drive(others(2_000), [film]), [:], saveable, incomplete, 13),
        ("a name on the tenth page", drive(others(1_999) + [film], [film]), [:], saveable, conflict, 13),
        ("two items of one name", drive([film, .file("s_2", "星环战记.MKV")]), [:], saveable, conflict, 3),
        ("a name and an unclear one", drive([.file("x", unclear), film], [film, .file("s_2", unclear)]), [:], saveable, conflict, 4),
    ]
    for (one, other) in [("星环战记.mkv", "星环战记.mkv"), ("Star.MKV", "sTAR.mkv"), ("Caf\u{E9}", "CAFE\u{301}"), ("Strasse", "Stra\u{DF}e"), ("Stra\u{DF}e", "STRA\u{1E9E}E"), ("STRA\u{1E9E}E", "strasse"), ("a: b", "A： B")] {
        table.append(("\(one) and \(other)", drive([.folder("x", other)], [.file("s_9", "雾港的回声.mkv"), .file("s_1", one)]), [:], saveable, conflict, 4))
    }
    for (total, used, free) in [(100, 91, 9), (100, 300, 0)] {
        let full = drive([.folder("s_d", "花絮"), .file("s_1", "a.mkv", 6), .file("s_2", "b.mkv", 4)])
        full.setQuota(total: total, used: used)
        table.append(("only \(free) bytes", full, [:], "no_space", ["requiredBytes": 10, "freeBytes": free], 5))
    }
    table.append(("a size above all numbers", drive([.file("s_1", "a.mkv", .max), .file("s_2", "b.mkv", 1)]), [:], "unknown_cause", [:], 5))
    for (label, drive, change, kind, rest, calls) in table {
        let rig = try await WriteRig(base, drive), reply = try await rig.save(change)
        try expect(reply.fails(kind, rest), "\(label): \(reply)")
        try expect(rig.calls.count == calls && (try rig.isUntouched()), "\(label): \(rig.calls.count) requests")
    }
    // A share that says it has more than it shows.
    let half = try await WriteRig(base)
    half.drive.instead { endpoint in
        guard case let .shareDetail(_, _, _, number) = endpoint else { return nil }
        let shown: [[String: Any]] = [["fid": "s_1", "file_name": "星环战记.mkv", "dir": false, "size": 10, "share_fid_token": "t/s_1"]]
        return Drive.data(["list": number == 1 ? shown : []], total: 3)
    }
    let part = try await half.save()
    try expect(part.fails("unknown_cause") && half.calls == [token, detail(), detail(2)] && (try half.isUntouched()), "a share is not saved in part: \(part)")
    // The conflict is the last of 250 entries. The second page shows entries of the first one
    // again, all or some, so others were not shown; the third one is another matter.
    let crowd = others(249) + [film]
    for (label, second, third, reason, count) in [("all", Array(crowd[..<200]), [], "collision_check_incomplete", 5), ("some", Array(crowd[190..<240]), [], "collision_check_incomplete", 5),
                                                  ("a full page", Array(crowd[1..<201]), [film], "name_conflict", 6)] as [(String, [Drive.Entry], [Drive.Entry], String, Int)] {
        let rig = try await WriteRig(base, drive(crowd, [film])), pages = drive([])
        rig.drive.instead { endpoint in
            guard endpoint == list("f_1", 2) || endpoint == list("f_1", 3) else { return nil }
            pages.set("f_1", endpoint == list("f_1", 2) ? second : third)
            return pages.usual(list("f_1"))
        }
        let reply = try await rig.save()
        try expect(reply.fails(saveable, ["reason": reason]) && rig.calls.count == count && (try rig.isUntouched()), "\(label) of a page again: \(reply), \(rig.calls.count)")
    }
    // The nearest cases that are saved.
    let hundred = try await WriteRig(base, drive(many(100)))
    try expect(try isSaved(hundred, try await hundred.save(["expectedTopLevelItemCount": 100]), "complete", 100), "a hundred items")
    let known = try await WriteRig(base, drive([.file("x", joined)] + others(1_998), [film, .file("s_2", "祖" + joined)]))
    let shown = try await known.save()
    try expect(try isSaved(known, shown, "complete", 1) && shown.skipped == 1, "a name that WebDAV cannot show is no unclear one: \(shown)")
    let exact = drive([.file("s_1", "a.mkv", 6), .file("s_2", "b.mkv", 4)]); exact.setQuota(total: 100, used: 90)
    try expect(try await WriteRig(base, exact).save().ok, "space for exactly this")

    // The user's own share is refused whatever is in it.
    for entries in [[], [film], many(101)] {
        let mine = try await WriteRig(base, drive(entries))
        mine.drive.own()
        let reply = try await mine.save()
        try expect(reply.fails(saveable, ["reason": "own_share"]) && mine.calls == [token, detail()] && (try mine.isUntouched()), "the user's own share: \(reply)")
    }
    // A link that has ended, before the save and as the answer to it.
    for (code, kind, isListed) in [(41012, "link_invalid", false), (41012, "link_invalid", true), (41006, "link_invalid", false), (41010, "link_invalid", false), (41007, "passcode_wrong", false)] {
        let rig = try await WriteRig(base)
        rig.drive.instead { $0 == (isListed ? detail() : token) ? Drive.json(["code": code, "status": 404, "message": "message-mark"], code == 41007 ? 200 : 404) : nil }
        let reply = try await rig.save()
        try expect(reply.fails(kind) && rig.calls.count == (isListed ? 2 : 1) && (try rig.isUntouched()), "\(code), listed \(isListed): \(reply)")
        rig.drive.instead(nil)
        try expect(try await rig.save().ok, "the same request may be sent again after \(code)")
    }
    let ended = try await WriteRig(base)
    ended.drive.instead { isPost($0) ? Drive.json(["code": 41012, "status": 404, "message": "message-mark"], 404) : nil }
    try expect(try await ended.save().fails("outcome_unknown", ["reason": "provider_error_after_dispatch", "httpStatus": 404, "providerCode": 41012]) && ended.writes == 1, "nothing explains the answer to a save")

    // The passcode, and what is not known of a refusal.
    let refused = try await WriteRig(base)
    refused.drive.instead { if case .shareToken = $0 { Drive.json(["code": 41008, "status": 404, "message": "message-mark"], 404) } else { nil } }
    try expect(try await refused.save().fails("unknown_cause", ["httpStatus": 404, "providerCode": 41008]), "a refusal of a passcode is not explained")
    try expect(try await refused.rig.call("save_share", refused.saveRequest().filter { $0.key != "passcode" }).fails("passcode_required") && (try refused.isUntouched()), "a missing passcode")
}

private func checkPolling(_ base: URL) async throws {
    // Each question says how many came before it, as those of the web page do.
    @Sendable func isPoll(_ call: SaveShareEndpoint) -> Bool { if case .task = call { true } else { false } }
    func polls(_ rig: WriteRig) -> Int {
        let asked = rig.calls.filter(isPoll)
        return asked == asked.indices.map { .task(id: Drive.task, poll: $0) } ? asked.count : -1
    }
    let patient = try await WriteRig(base)
    patient.drive.setStates([nil, 0, 1, 7])
    try expect(try isSaved(patient, try await patient.save(), "complete", 1) && polls(patient) == 5, "a task takes its time")
    // The answer to the save may have a result in it that is not final; only the task says that it is done.
    let early = try await WriteRig(base)
    early.drive.instead { [weak drive = early.drive] endpoint in
        guard let drive, isPost(endpoint) else { return nil }
        _ = drive.usual(endpoint)
        let result: [String: Any] = ["task_id": Drive.task, "task_type": 17, "status": 1, "finished_at": 1, "save_as": ["save_as_top_fids": ["nowhere"], "save_as_sum_num": 1]]
        return Drive.data(["task_id": Drive.task, "task_sync": true, "task_resp": ["status": 200, "code": 0, "data": result, "metadata": [String: Any]()]])
    }
    early.drive.setStates([0])
    try expect(try isSaved(early, try await early.save(), "complete", 1) && polls(early) == 2, "a result inside the answer to the save")
    let failed = try await WriteRig(base)
    failed.drive.setStates([1, 3])
    try expect(try await failed.save().fails("outcome_unknown", ["reason": "provider_error_after_dispatch"]) && polls(failed) == 2 && (try failed.states()) == ["unknown_final"]
               && (try failed.outcomes()) == ["dispatched", "outcome_unknown"] && failed.engine.signals == 0, "a failed task may still have saved something")

    final class Script: @unchecked Sendable {
        private let lock = NSLock(); private var steps: [SaveShareFixtureResponse?]
        init(_ steps: [SaveShareFixtureResponse?]) { self.steps = steps }
        func next() throws -> SaveShareFixtureResponse? {
            guard let step = lock.withLock({ steps.isEmpty ? .none : .some(steps.removeFirst()) }) else { return nil }
            guard let step else { throw URLError(.networkConnectionLost) }
            return step
        }
    }
    let lost: SaveShareFixtureResponse? = nil, broken = Drive.json(["code": 9], 503), running = Drive.data(["status": 1])
    func run(_ steps: [SaveShareFixtureResponse?]) async throws -> (WriteRig, ProviderRig.Reply) {
        let rig = try await WriteRig(base), script = Script(steps)
        rig.drive.instead { isPoll($0) ? try script.next() : nil }
        return (rig, try await rig.save())
    }
    let (again, saved) = try await run([lost, broken, running, broken, lost])
    try expect(try isSaved(again, saved, "complete", 1) && polls(again) == 6, "two failures in a row are not the end: \(saved)")
    let (gone, unknown) = try await run([lost, broken, lost, running])
    try expect(unknown.fails("outcome_unknown", ["reason": "transport_lost"]) && polls(gone) == 3, "three are: \(unknown), \(polls(gone))")
    let refusals: [(SaveShareFixtureResponse, [String: Any])] = [
        (Drive.json(["code": 31001], 401), ["httpStatus": 401]), (Drive.json(["code": 0], 403), ["httpStatus": 403, "providerCode": 0]),
        (Drive.json(["code": 8], 429), ["httpStatus": 429, "providerCode": 8]), (Drive.json(["code": 31001, "status": 200]), ["httpStatus": 200, "providerCode": 31001]),
        (Drive.json(["code": 7, "status": 200]), ["httpStatus": 200, "providerCode": 7]), (Drive.json(["code": 0], 302), ["httpStatus": 302]),
    ]
    for (response, numbers) in refusals {
        let rest = numbers.merging(["reason": "provider_error_after_dispatch"]) { $1 }
        let (rig, reply) = try await run([response])
        try expect(reply.fails("outcome_unknown", rest) && polls(rig) == 1 && rig.writes == 1, "a refused question is not asked again: \(reply)")
        // The same answer to the save itself.
        let direct = try await WriteRig(base)
        direct.drive.instead { isPost($0) ? response : nil }
        let answer = try await direct.save()
        try expect(answer.fails("outcome_unknown", rest) && direct.writes == 1 && isPost(direct.calls.last ?? .member), "nor is a refused save: \(answer)")
        try expect(try await direct.save().fails("outcome_unknown", rest) && direct.writes == 1, "nor is it at the next request")
    }
    let (_, odd) = try await run([.init(status: 200, body: Data("{".utf8))])
    try expect(odd.fails("outcome_unknown", ["reason": "unrecognized_provider_response"]), "an answer that is none: \(odd)")

    for (label, change) in [("the save", { (rig: WriteRig) in rig.drive.instead { if isPost($0) { try await Task.sleep(for: .seconds(60)) }; return nil } }),
                            ("a question", { rig in rig.drive.instead { if $0 == poll { try await Task.sleep(for: .seconds(60)) }; return nil } }),
                            ("the task", { rig in rig.drive.setStates(.init(repeating: 1, count: 100_000)) })] {
        let rig = try await WriteRig(base, limits: { $0.saveSendTimeout = 0.4 })
        change(rig)
        let start = ContinuousClock.now, reply = try await rig.save()
        try expect(reply.fails("outcome_unknown", ["reason": "task_timeout"]) && start.duration(to: .now) < .seconds(3) && (try rig.states()) == ["unknown_final"], "\(label) without an end: \(reply)")
    }
    // With a pause between two questions, for the task and for its files.
    let calm = try await WriteRig(base, limits: { $0.saveSendTimeout = 1; $0.pollInterval = 0.2 })
    calm.drive.setStates(.init(repeating: 1, count: 100_000))
    try expect(try await calm.save().fails("outcome_unknown", ["reason": "task_timeout"]) && (2...6).contains(polls(calm)), "a running task is not asked for all the time: \(polls(calm))")
    let hidden = try await WriteRig(base, limits: { $0.saveListTimeout = 1; $0.pollInterval = 0.2 })
    hidden.drive.report { _ in ["nowhere"] }
    try expect(try await hidden.save().listing == "unavailable" && (2...6).contains(hidden.calls.filter(isList).count - 2), "nor are the files: \(hidden.calls.filter(isList).count - 2)")
    let slow = try await WriteRig(base, limits: { $0.saveCheckTimeout = 0.3 })
    slow.drive.instead { if $0 == .member { try await Task.sleep(for: .seconds(60)) }; return nil }
    let began = ContinuousClock.now
    try expect(try await slow.save().fails("unknown_cause", ["reason": "timeout"]) && (try slow.isUntouched()) && began.duration(to: .now) < .seconds(3), "checks without an end")
}

/// Which of the new entries the task names, and what is said of the rest.
private func checkReported(_ base: URL) async throws {
    let table: [(String, @Sendable ([String]) -> Any?, String, Int, Int)] = [
        ("no list", { _ in nil }, "unavailable", 0, 0),
        ("an empty list", { _ in [String]() }, "unavailable", 0, 0),
        ("no list but a text", { _ in "new_1" }, "unavailable", 0, 0),
        ("numbers", { _ in [1, 2] }, "unavailable", 0, 0),
        ("texts that are no IDs", { _ in ["a/b", ""] }, "unavailable", 0, 0),
        ("one of two", { [$0[1]] }, "truncated", 1, 1),
        ("one of two, twice", { [$0[1], $0[1]] }, "truncated", 1, 1),
        ("one of two and a bad one", { [$0[1], "a/b"] }, "truncated", 1, 1),
        ("both, one twice", { [$0[1], $0[0], $0[1]] }, "complete", 4, 3),
        ("one that is nowhere", { _ in ["nowhere"] }, "unavailable", 0, 20),
        ("one that was there before", { _ in ["old"] }, "unavailable", 0, 0),
        ("one new and one from before", { ["old", $0[1]] }, "truncated", 1, 1),
        // The folder is opened at once, before the other one is waited for.
        ("a folder, and one that is nowhere", { [$0[0], "nowhere"] }, "truncated", 3, 20),
    ]
    for (label, change, listing, count, lists) in table {
        let rig = try await WriteRig(base, Drive(folders.merging(["f_1": [.file("old", "旧.mkv")]]) { $1 }, share: season))
        rig.drive.report(change)
        let reply = try await rig.save(), sent = rig.calls.firstIndex(where: isPost) ?? 0
        try expect(try isSaved(rig, reply, listing, count), "\(label): \(reply)")
        try expect(rig.calls[sent...].filter(isList).count == lists, "\(label): \(rig.calls[sent...].filter(isList).count) listings")
        let last = try rig.records().last ?? [:]
        try expect((last["savedFileCount"] as? Int) == (count == 0 ? nil : count) && (last["totalSizeBytes"] == nil) == (count == 0), "\(label): no number that is not known is written down")
    }
}

private func checkListing(_ base: URL) async throws {
    func run(_ share: [String: [Drive.Entry]], limits: (inout SaveShareLimits) -> Void = { _ in }, _ prepare: (Drive) -> Void = { _ in }) async throws -> (WriteRig, ProviderRig.Reply) {
        let rig = try await WriteRig(base, Drive(folders.merging(["f_1": []]) { $1 }, share: share), limits: limits)
        prepare(rig.drive)
        return (rig, try await rig.save())
    }
    let (late, found) = try await run(season, { $0.delay = 3 })
    try expect(try isSaved(late, found, "complete", 4) && late.calls.filter { $0 == list("f_1") }.count == 1 + 4, "new entries are waited for: \(found)")

    let crowded = try await WriteRig(base, Drive(folders.merging(["f_1": (0..<250).map { .file("o_\($0)", "旧\($0).mkv") }]) { $1 }))
    try expect(try await crowded.save().ok, "a save into a full folder")
    let after = crowded.calls.firstIndex(where: isPost) ?? 0
    try expect(crowded.calls[after...].filter(isList) == [list("f_1")], "nothing is read once everything is found")

    func nested(_ depth: Int) -> [String: [Drive.Entry]] {
        var tree = [String: [Drive.Entry]](), parent = "0"
        for level in 1..<depth { tree[parent] = [.folder("d_\(level)", "层")]; parent = "d_\(level)" }
        tree[parent] = [.file("s_1", "a.mkv")]
        return tree
    }
    let (eight, deep) = try await run(nested(8)), (nine, deeper) = try await run(nested(9))
    try expect(try isSaved(eight, deep, "complete", 1) && isSaved(nine, deeper, "truncated", 0), "eight levels: \(deep), \(deeper)")

    func full(_ count: Int) -> [String: [Drive.Entry]] { ["0": [.folder("d", "全")], "d": (0..<count).map { .file("s_\($0)", $0 % 5 == 0 ? "\(joined)\($0)" : "\($0).mkv") }] }
    let (some, files) = try await run(full(500)), (more, above) = try await run(full(501))
    try expect(try isSaved(some, files, "complete", 400) && files.skipped == 100 && isSaved(more, above, "truncated", 400) && above.skipped == 100, "five hundred files: \(files.skipped), \(above.skipped)")
    try expect(try some.records().last?["savedFileCount"] as? Int == 400, "the record counts what the answer lists")
    let (ring, twice) = try await run(["0": [.folder("d", "全")], "d": [.file("s_1", "a.mkv")]], { drive in
        drive.instead { [weak drive] endpoint in
            // The new folder also has itself in it.
            guard let drive, endpoint == list("new_1") else { return nil }
            if !drive.children(of: "new_1").contains(where: \.isFolder) { drive.set("new_1", drive.children(of: "new_1") + [.folder("new_1", "全")]) }
            return drive.usual(endpoint)
        }
    })
    try expect(twice.paths == ["/电影/全/a.mkv"] && ring.calls.filter { $0 == list("new_1") }.count == 1, "a folder in itself is read once: \(twice.paths)")
    let (_, again) = try await run(["0": [.folder("d", "全")], "d": (0..<250).map { .file("s_\($0)", "\($0).mkv") }], { drive in
        drive.instead { [weak drive] in $0 == list("new_1", 2) ? drive?.usual(list("new_1")) : nil }
    })
    try expect(again.listing == "truncated" && again.items.count == 200, "files that were not shown: \(again.listing), \(again.items.count)")

    let video = "3gp asf avi f4v flv m2ts m4v mkv mov mp4 mpeg mpg mts ogv rm rmvb ts vob webm wmv".split(separator: " ").map(String.init), rest = ["srt", "ass", "mp3", "jpg", "nfo", "mkvx"]
    let (_, kinds) = try await run(["0": (video + rest).map { .file("s_" + $0, "a." + ($0.count == 3 ? $0.uppercased() : $0)) }])
    try expect(Set(kinds.items.filter { $0["isVideo"] as? Bool == true }.compactMap { $0["formatType"] == nil ? ($0["path"] as? String)?.split(separator: ".").last?.lowercased() : nil }) == Set(video), "what counts as a video")

    func wide(_ count: Int) -> [String: [Drive.Entry]] {
        var tree = ["0": (0..<count).map { Drive.Entry.folder("d_\($0)", "\($0)") }]
        for index in 0..<count { tree["d_\(index)"] = [.file("s_\(index)", "a.mkv")] }
        return tree
    }
    let (nineteen, pages) = try await run(wide(19)), (twenty, beyond) = try await run(wide(20))
    try expect(try isSaved(nineteen, pages, "complete", 19) && isSaved(twenty, beyond, "truncated", 19), "twenty pages: \(pages.listing), \(beyond.listing)")
    // A file on the second page of a new folder.
    let two: [String: [Drive.Entry]] = ["0": [.folder("d", "全")], "d": (0..<201).map { .file("s_\($0)", "\($0).mkv") }]
    let (_, second) = try await run(two)
    try expect(second.items.count == 201 && second.listing == "complete", "a folder of two pages")

    // Names: not certain, not allowed, too long; also of folders, whose files are counted.
    let long = String(repeating: "长", count: 85)
    var odd: [String: [Drive.Entry]] = [
        "0": [.folder("d", "全"), .folder("j", joined)],
        "d": [.file("s_1", "a.mkv", type: "bad type"), .file("s_2", joined), .file("s_3", unclear), .folder("u", unclear), .folder("l_0", long)],
        "u": [.file("s_4", "b.mkv"), .folder("v", "内")], "v": [.file("s_5", "c.mkv"), .file("s_6", "d.mkv")], "j": [.file("s_7", "e.mkv")],
    ]
    for level in 0..<5 { odd["l_\(level)"] = [.folder("l_\(level + 1)", long)] }
    odd["l_5"] = [.file("s_8", long + long + long + "\(long).mkv"), .file("s_9", "f.mkv")]
    let (names, reply) = try await run(odd)
    try expect(try isSaved(names, reply, "complete", 2) && reply.skipped == 7 && reply.paths.first == "/电影/全/a.mkv" && reply.items.first?["formatType"] == nil, "names that cannot be shown: \(reply.skipped), \(reply.paths.count)")

    let (none, empty) = try await run(["0": [.folder("d", "空")], "d": [.folder("e", "空")], "e": []])
    try expect(try isSaved(none, empty, "complete", 0) && empty.skipped == 0 && (try none.records().last?["savedFileCount"] as? Int) == 0, "only folders: \(empty)")
    let (_, sizeless) = try await run(["0": [.file("s_1", "a.mkv"), .folder("d", "全")], "d": [.file("s_2", "b.mkv", nil), .file("s_3", "c.mkv")]])
    try expect(sizeless.listing == "truncated" && sizeless.paths == ["/电影/a.mkv", "/电影/全/c.mkv"], "a file without a size: \(sizeless)")
    let (_, closed) = try await run(["0": [.folder("d", "全"), .file("s_1", "a.mkv")], "d": [.folder(nil, "内")]])
    try expect(closed.listing == "truncated" && closed.items.count == 1, "a folder that cannot be opened")

    // From here on nothing can make the save unknown again.
    let answers: [(String, @Sendable () async throws -> SaveShareFixtureResponse?)] = [
        ("401", { Drive.json(["code": 31001], 401) }), ("429", { Drive.json(["code": 1], 429) }), ("500", { Drive.json(["code": 1], 500) }),
        ("a lost connection", { throw URLError(.networkConnectionLost) }), ("no list", { Drive.data([:]) }), ("no answer", { try await Task.sleep(for: .seconds(60)); return nil }),
    ]
    for (label, answer) in answers {
        for (folder, listing, count) in [("f_1", "unavailable", 0), ("new_1", "truncated", 1)] {
            let start = ContinuousClock.now
            let (rig, reply) = try await run(season, limits: { $0.saveListTimeout = 0.5 }) { drive in
                drive.instead { [weak drive] in $0 == list(folder) && drive?.children(of: "f_1").isEmpty == false ? try await answer() : nil }
            }
            try expect(try isSaved(rig, reply, listing, count) && start.duration(to: .now) < .seconds(4), "\(label) for \(folder): \(reply)")
            try expect(try await rig.rig.call("status").result["signedIn"] as? Bool == true, "\(label) for \(folder) does not sign out")
        }
    }
}

private func checkRepetition(_ base: URL) async throws {
    let rig = try await WriteRig(base, Drive(folders.merging(["f_1": []]) { $1 }, share: season))
    let first = try await rig.save(), before = rig.calls
    for change in [[:], ["passcode": "other"], ["expectedTopLevelItemCount": 9]] as [[String: Any]] {
        let again = try await rig.save(change)
        try expect(again.ok && NSDictionary(dictionary: again.result) == NSDictionary(dictionary: first.result.merging(["deduplicated": true]) { $1 }), "the first answer once more: \(change)")
    }
    for change in [["shareUrl": Drive.link + "x"], ["destinationFolderId": "0", "destinationFolderPath": "/"]] {
        try expect(try await rig.save(change).fails("invalid_request", ["field": "idempotencyKey"]), "the key of another save: \(change)")
    }
    try expect(rig.calls == before && rig.engine.signals == 1 && (try rig.records().count) == 2, "a repetition does nothing")
    let next = try await WriteRig(base, rig.drive, at: rig.folder)
    try expect(try await next.save().fails("outcome_unknown", ["reason": "already_executed_before_restart"]) && next.calls.isEmpty, "the next launch only knows that it was sent")

    final class Clock: @unchecked Sendable { var time = ContinuousClock.now }
    let clock = Clock(), quick = try await WriteRig(base, now: { clock.time })
    func one(_ number: Int) async throws -> ProviderRig.Reply {
        quick.drive.set("f_1", [])
        return try await quick.save(["idempotencyKey": "key-0000000000-\(number)"])
    }
    for number in 0..<6 { try expect(try await one(number).ok, "six saves a minute") }
    clock.time = clock.time.advanced(by: .seconds(15))
    try expect(try await one(6).fails("rate_limited", ["retryAfterSeconds": 45]) && quick.writes == 6, "the seventh waits")
    quick.drive.set("f_1", [])
    try expect(try await quick.createFolder().ok, "a folder does not")
    clock.time = clock.time.advanced(by: .seconds(45))
    try expect(try await one(6).ok, "after a minute there is room again")
}

/// A confirmed save is never turned into an error because its list is too long.
private func checkSize(_ base: URL) async throws {
    let share = ["0": (0..<60).map { Drive.Entry.file("s_\($0)", "\"第 \(100 + $0) 集\".mkv") }]
    let rig = try await WriteRig(base, Drive(folders.merging(["f_1": []]) { $1 }, share: share), limits: { $0.maxResponseBytes = 3_000 })
    for (id, isAgain) in [("r", false), (String(repeating: "r", count: 128), true)] {
        let request: [String: Any] = ["protocolVersion": 1, "requestId": id, "token": ProviderRig.token, "op": "save_share", "params": rig.saveRequest()]
        let data = await rig.rig.processor.respond(try JSONSerialization.data(withJSONObject: request), session: rig.rig.session)
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any], result = reply?["result"] as? [String: Any]
        let items = result?["savedItems"] as? [[String: Any]] ?? []
        try expect(data.count <= 3_000 && reply?["ok"] as? Bool == true && result?["listing"] as? String == "truncated" && result?["deduplicated"] as? Bool == isAgain, "a long list is cut: \(data.count)")
        try expect((10..<60).contains(items.count) && result?["savedFileCount"] as? Int == items.count && items.first?["path"] as? String == "/电影/\"第 100 集\".mkv", "to its beginning: \(items.count)")
    }
}

/// What may not be written down or answered (contract section 7).
private func checkRedaction(_ base: URL) async throws {
    let secrets = [Drive.share, Drive.passcode, Drive.shareToken, Drive.task, Drive.user, "session=", "message-mark", "晴空物语", "://", "t/s_"]
    let names = ["星环战记", "雾港", "E01", "电影", "时轨"]
    let answers: [@Sendable (SaveShareEndpoint) -> SaveShareFixtureResponse?] = [
        { _ in nil }, { isPost($0) ? Drive.json(["code": 5, "status": 500, "message": "message-mark"], 500) : nil },
        { $0 == poll ? Drive.json(["code": 5, "message": "message-mark"], 403) : nil }, { $0 == .member ? Drive.json(["code": 5, "message": "message-mark"], 400) : nil },
    ]
    for (index, answer) in answers.enumerated() {
        let rig = try await WriteRig(base, Drive(folders.merging(["f_1": []]) { $1 }, share: season))
        rig.drive.instead { answer($0) }
        let reply = try await rig.save(), folder = try await rig.createFolder()
        var texts = ["\(reply.error)", "\(folder.error)"]
        for file in ["Journal.json", "Records.jsonl"] { texts.append(try String(contentsOf: rig.folder.appendingPathComponent("SaveShare-" + file), encoding: .utf8)) }
        for text in texts { for secret in secrets + names { try expect(!text.contains(secret), "answer \(index): \(secret) in \(text)") } }
        for secret in secrets { try expect(!"\(reply.result)".contains(secret), "answer \(index): \(secret) in the result") }
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: rig.folder.path)).subtracting(["SaveShare-Journal.json", "SaveShare-Records.jsonl", "SaveShare-Salt.json"])
        try expect(files.filter { !$0.contains("lock") }.isEmpty, "no other file: \(files)")
    }
}

/// Over a real socket, up to the switch and the end of the app.
private func checkSocket() throws {
    final class Gate: @unchecked Sendable {
        private let lock = NSLock(); private var isOpen = false
        func open() { lock.withLock { isOpen = true } }
        func wait() async throws { while !lock.withLock({ isOpen }) { try await Task.sleep(for: .milliseconds(5)) } }
    }
    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var list = [SaveShareEndpoint]()
        func add(_ endpoint: SaveShareEndpoint) { lock.withLock { list.append(endpoint) } }
        func has(_ endpoint: SaveShareEndpoint) -> Bool { lock.withLock { list.contains(endpoint) } }
        var writes: Int { lock.withLock { list.filter(isPost).count } }
    }
    let base = URL(fileURLWithPath: "/tmp/qsw-" + String(UUID().uuidString.prefix(13)), isDirectory: true)
    try expect(mkdir(base.path, 0o700) == 0, "a short directory")
    defer { try? FileManager.default.removeItem(at: base) }
    var limits = SaveShareLimits()
    limits.pollInterval = 0.01; limits.idleTimeout = 20
    func start(_ name: String, _ drive: Drive, _ calls: Calls) throws -> (SaveShareR1Fixture, (String, [String: Any]) throws -> Data) {
        let fixture = try SaveShareR1Fixture(base, name, limits: limits, provider: { calls.add($0); return try await drive.answer($0) })
        let token = try fixture.start()
        func request(_ op: String, _ params: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "requestId": "s", "token": token, "op": op, "params": params])
        }
        let peer = try fixture.peer(); defer { peer.finish() }
        let status = try peer.round(try request("status", [:]))["result"] as? [String: Any]
        guard let account = status?["accountId"] as? String else { throw ProviderCheck("no account over the socket") }
        return (fixture, { try request($0, $1.merging(["expectedAccountId": account]) { $1 }) })
    }
    let save: [String: Any] = ["idempotencyKey": WriteRig.key, "shareUrl": Drive.link, "destinationFolderId": "f_1", "destinationFolderPath": "/电影"]
    func paths(_ reply: [String: Any]) -> [String] { ((reply["result"] as? [String: Any])?["savedItems"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String } }
    do {
        let (fixture, request) = try start("w1", Drive(), Calls())
        defer { try? fixture.owner.stop(quitting: true) }
        let peer = try fixture.peer(); defer { peer.finish() }
        let inspection = try peer.round(request("inspect_share", ["shareUrl": Drive.link]))
        try expect((inspection["result"] as? [String: Any])?["fileCount"] as? Int == 1, "inspect_share over the socket")
        let folder = try peer.round(request("create_folder", ["idempotencyKey": WriteRig.key, "parentFolderId": "f_1", "parentFolderPath": "/电影", "name": "时轨之门"]))
        try expect((folder["result"] as? [String: Any])?["folderPath"] as? String == "/电影/时轨之门", "create_folder over the socket")
        try expect(paths(try peer.round(request("save_share", save))) == ["/电影/星环战记.mkv"], "save_share over the socket")
    }
    for (name, stage, isSent) in [("w2", poll, true), ("w3", detail(), false)] {
        let drive = Drive(), calls = Calls(), gate = Gate()
        let (fixture, request) = try start(name, drive, calls)
        defer { gate.open(); try? fixture.owner.stop(quitting: true) }
        drive.instead { if $0 == stage { try await gate.wait() }; return nil }
        let peer = try fixture.peer(); defer { peer.finish() }
        try peer.write(ssFrame(request("save_share", save.merging(["passcode": Drive.passcode]) { $1 })))
        try expect(ssUntil { calls.has(stage) }, "\(name): the save is running")
        let when = ContinuousClock.now
        try fixture.owner.stop(quitting: false)
        try expect(when.duration(to: .now) < .seconds(1), "\(name): the switch waits for nothing")
        if isSent { gate.open() }
        let reply = try peer.receive()
        if isSent { try expect(paths(reply) == ["/电影/星环战记.mkv"], "a save that was sent is answered after the switch is off: \(reply)") }
        else { try expect(ssKind(reply) == "entry_disabled" && calls.writes == 0, "one that was not sent is not: \(reply)") }
        try expect(reply["requestId"] as? String == "s" && peer.isEOF(), "\(name): and the connection ends")
    }
    do {
        // The other side does not read, so that the answer waits in full while the switch is turned off.
        let calls = Calls(), (fixture, request) = try start("w4", Drive(), calls)
        defer { try? fixture.owner.stop(quitting: true) }
        let peer = try fixture.peer(); defer { peer.finish() }
        let small = try request("nothing", [:]), size = 4 + (try JSONSerialization.data(withJSONObject: try peer.round(small))).count
        let count = (8_192 - 150) / size
        for _ in 0..<count { try peer.write(ssFrame(small)) }
        try peer.write(ssFrame(request("save_share", save)))
        let records = fixture.paths.records
        try expect(ssUntil { (try? String(contentsOf: records, encoding: .utf8))?.contains("succeeded") == true }, "the save is done")
        usleep(100_000)
        try fixture.owner.stop(quitting: false)
        for _ in 0..<count { try expect(ssKind(try peer.receive()) == "invalid_request", "the earlier answers") }
        let reply = try peer.receive()
        try expect(paths(reply) == ["/电影/星环战记.mkv"], "the answer of a save is not replaced: \(reply)")
    }
    do {
        let drive = Drive(), calls = Calls(), gate = Gate(), (fixture, request) = try start("w5", drive, calls)
        defer { gate.open() }
        drive.instead { if $0 == poll { try await gate.wait() }; return nil }
        let peer = try fixture.peer(); defer { peer.finish() }
        try peer.write(ssFrame(request("save_share", save)))
        try expect(ssUntil { calls.has(poll) }, "a save is running at the end")
        try fixture.owner.stop(quitting: true)
        try expect(peer.cleanEOF(by: .now() + .milliseconds(500)), "the app does not wait for it")
        try expect(try String(contentsOf: fixture.paths.journal, encoding: .utf8).contains("dispatched_unknown"), "and leaves it as unknown")
    }
}

func runSaveShareSaveChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("QuarkFS-SaveShare-Save-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, (URL) async throws -> Void)] = [
        ("whole", checkWhole), ("refusals", checkRefusals), ("polling", checkPolling), ("reported", checkReported), ("listing", checkListing),
        ("repetition", checkRepetition), ("size", checkSize), ("redaction", checkRedaction), ("socket", { _ in try checkSocket() }),
    ]
    let stray = SaveShareStub.strayRequests
    var failed = [String]()
    for (name, check) in groups { do { try await check(base) } catch { failed.append("\(name): \(error)") } }
    if SaveShareStub.strayRequests != stray { failed.append("a request that is not allowed") }
    guard failed.isEmpty else { throw ProviderCheck("save-share save: " + failed.joined(separator: " | ")) }
    print("PASS: \(groups.count) save-share save groups (requests, refusals, polling, reported IDs, listing, repetition, size, redaction, socket)")
}
