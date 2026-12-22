import Foundation
import QuarkFSCore

/// What `inspect_share` makes of the provider's answers, without a provider:
/// request fields, single values, the walk through the folders, and the result.
/// Which requests are sent is checked in SaveShareInspectChecks.
private struct InspectionCheck: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw InspectionCheck(label) } }
private func object(_ text: String) throws -> SaveShareJSONObject {
    guard let object = SaveShareJSONReader.parse(Data(text.utf8))?.object else { throw InspectionCheck("no JSON object: " + text.prefix(80)) }
    return object
}
private func failure(_ label: String, _ work: () async throws -> Void) async throws -> SaveShareFailure {
    do { try await work() } catch let error as SaveShareFailure { return error }
    throw InspectionCheck(label + " is a failure")
}
private func expectUnknown(_ label: String, _ work: () async throws -> Void) async throws {
    let error = try await failure(label, work)
    try expect(error.kind == .unknownCause && error.httpStatus == nil && error.providerCode == nil && error.reason == nil, label + " has an unknown cause")
}
private func quoted(_ text: String) -> String { String(decoding: (try? JSONEncoder().encode(text)) ?? Data(), as: UTF8.self) }

private func file(_ name: String, _ size: Int64 = 1, id: String? = nil, more: String = "") -> String {
    #"{"fid":\#(quoted(id ?? "f_" + UUID().uuidString)),"dir":false,"file_name":\#(quoted(name)),"size":\#(size)\#(more)}"#
}
private func folder(_ id: String, _ name: String) -> String { #"{"fid":\#(quoted(id)),"dir":true,"file_name":\#(quoted(name)),"size":0}"# }
private func files(_ count: Int) -> [String] { (0..<count).map { file("时轨之门\($0).mkv") } }
private func page(_ entries: [String], total: String? = nil) -> String {
    #"{"code":0,"data":{"list":[\#(entries.joined(separator: ","))]}\#(total.map { #","metadata":{"_total":\#($0)}"# } ?? "")}"#
}
private func page(_ entries: [String], total: Int) -> String { page(entries, total: String(total)) }

private struct Call: Equatable { let folder: String, page: Int }
/// A share as a list of pages per folder. A request for any other page fails.
private final class Share: @unchecked Sendable {
    static let root = "0"
    var pages: [String: [String]], calls = [Call](), limits = SaveShareLimits()
    var before: (Int) throws -> Void = { _ in }
    init(_ pages: [String: [String]]) { self.pages = pages }
    func walk() async throws -> SaveShareTree {
        calls = []
        return try await SaveShareWalk.run(root: Self.root, limits: limits) { folder, number in
            calls.append(Call(folder: folder, page: number))
            try before(calls.count)
            guard let list = pages[folder], list.indices.contains(number - 1) else { throw InspectionCheck("not asked for: \(folder) \(number)") }
            return try SaveShareInspectAnswer.listing(try object(list[number - 1]), pageSize: 50)
        }
    }
    func answer(title: String? = nil, free: Int64 = .max) async throws -> [String: Any] {
        let inspection = SaveShareInspection(accountId: "acct", shareId: "share", title: title, tree: try await walk(), freeBytes: free, limits: limits)
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(inspection)) as? [String: Any] ?? [:]
    }
}
private extension [String: Any] {
    func number(_ field: String) -> Int64? { (self[field] as? NSNumber)?.int64Value }
    var items: [[String: Any]] { self["items"] as? [[String: Any]] ?? [] }
    var paths: [String] { items.compactMap { $0["relativePath"] as? String } }
    var counts: [Int64?] { ["topLevelItemCount", "fileCount", "folderCount", "totalSizeBytes", "skippedItemCount"].map(number) }
    var truncated: Bool? { self["truncated"] as? Bool }
    /// Strings that differ only in their Unicode form are different names.
    func has(paths expected: [String]) -> Bool { paths.map { Array($0.utf8) } == expected.map { Array($0.utf8) } }
}

private func checkRequest() async throws {
    let link = "https://pan.quark.cn/s/", account = "acct_" + String(repeating: "0a", count: 16)
    func field(_ params: String) throws -> SaveShareField? {
        do { _ = try SaveShareInspectRequest(object(params)); return nil } catch let error as SaveShareInvalidField { return error.field }
    }
    func url(_ text: String) -> String { #"{"shareUrl":\#(quoted(text))}"# }
    func with(_ name: String, _ json: String) -> String { #"{"shareUrl":"\#(link)a","\#(name)":\#(json)}"# }

    let whole = try SaveShareInspectRequest(object(#"{"shareUrl":"\#(link)Ab_9-","passcode":"密e\u0301","expectedAccountId":"\#(account)","later":1}"#))
    try expect(whole.shareId == "Ab_9-" && whole.passcode.map { Array($0.utf8) } == Array("密e\u{301}".utf8) && whole.expectedAccountId == account, "a request with all fields")
    let short = try SaveShareInspectRequest(object(url(link + "a")))
    try expect(short.passcode == nil && short.expectedAccountId == nil, "a request with the link alone")

    try expect(try field(url(link + String(repeating: "a", count: 128))) == nil, "128 characters of ID")
    for bad in ["", "a", link, link + String(repeating: "a", count: 129), link + "a/", link + "a?pwd=b", link + "a#/list", link + "a b", link + "é", link + "\u{212A}",
                " " + link + "a", link + "a\n", "http://pan.quark.cn/s/a", "HTTPS://pan.quark.cn/s/a", "https://PAN.quark.cn/s/a", "https://pan.quark.cn:443/s/a",
                "https://me@pan.quark.cn/s/a", "https://pan.quark.cn./s/a", "https://pan.quark.cn/S/a", "https://pan.quark.cn//s/a", "https://drive.quark.cn/s/a"] {
        try expect(try field(url(bad)) == .shareUrl, "not a share link: " + bad)
    }
    for bad in ["{}", #"{"shareUrl":null}"#, #"{"shareUrl":1}"#, #"{"shareUrl":["\#(link)a"]}"#] { try expect(try field(bad) == .shareUrl, "no share link: " + bad) }

    for good in ["a", String(repeating: "a", count: 64), String(repeating: "密", count: 21), "a+/\"\\&=%"] {
        try expect(try field(with("passcode", quoted(good))) == nil, "a passcode: " + good)
    }
    for bad in ["", String(repeating: "a", count: 65), String(repeating: "密", count: 22), " a", "a b", "a\n", "a\u{A0}", "a\u{3000}", "a\u{0}", "a\u{7F}", "a\u{200B}", "\u{FEFF}a", "a\u{202E}"] {
        try expect(try field(with("passcode", quoted(bad))) == .passcode, "not a passcode: " + quoted(bad))
    }
    for bad in ["null", "1234", "[]"] { try expect(try field(with("passcode", bad)) == .passcode, "a passcode of another type: " + bad) }
    for bad in ["null", "1", #""""#, quoted(account.uppercased()), quoted(account + "0"), quoted(String(account.dropLast())), quoted("acct_" + String(repeating: "g", count: 32))] {
        try expect(try field(with("expectedAccountId", bad)) == .expectedAccountId, "not an account ID: " + bad)
    }
    try expect(try field(#"{"expectedAccountId":1,"passcode":1,"shareUrl":1}"#) == .shareUrl, "the link is named first")
    try expect(try field(#"{"expectedAccountId":1,"passcode":1,"shareUrl":"\#(link)a"}"#) == .passcode, "the passcode is named second")
}

private func checkGrant() async throws {
    let grant = try SaveShareInspectAnswer.grant(object(#"{"stoken":"a+/=\u0301","title":"晴空物语"}"#))
    try expect(Array(grant.token.utf8) == Array("a+/=\u{301}".utf8) && grant.title == "晴空物语", "token and title as received")
    for title in ["", #","title":null"#, #","title":1"#] {
        try expect(try SaveShareInspectAnswer.grant(object(#"{"stoken":"a"\#(title)}"#)).title == nil, "a share without a title" + title)
    }
    for bad in ["{}", #"{"stoken":""}"#, #"{"stoken":null}"#, #"{"stoken":1}"#] {
        try await expectUnknown("no share token: " + bad) { _ = try SaveShareInspectAnswer.grant(object(bad)) }
    }
    /// `passcode` is nil for the listing, which is not asked with one.
    func refusal(_ status: Int?, _ code: Int?, passcode: Bool?, _ kind: SaveShareErrorKind = .unknownCause) -> SaveShareFailure {
        SaveShareInspectAnswer.refusal(SaveShareFailure(kind, httpStatus: status, providerCode: code), passcodeGiven: passcode)
    }
    // Measured: 41007 and 41008 come with HTTP 200, the others with HTTP 404.
    var known: [(Int, Bool?, SaveShareErrorKind)] = [(41008, false, .passcodeRequired), (41007, true, .passcodeWrong)]
    for code in [41006, 41010, 41012] { for passcode in [nil, false, true] { known.append((code, passcode, .linkInvalid)) } }
    for (code, passcode, kind) in known {
        for status in [200, 299, 400, 404, 499] {
            let failure = refusal(status, code, passcode: passcode)
            try expect(failure.kind == kind && failure.httpStatus == nil && failure.providerCode == nil && failure.reason == nil, "\(code) with HTTP \(status) is \(kind)")
        }
        for status in [199, 302, 500] {
            let same = refusal(status, code, passcode: passcode)
            try expect(same.kind == .unknownCause && same.httpStatus == status && same.providerCode == code, "\(code) with HTTP \(status) is not explained")
        }
        try expect(refusal(nil, code, passcode: passcode).kind == .unknownCause && refusal(401, code, passcode: passcode, .notSignedIn).kind == .notSignedIn, "\(code) without a status, or without a sign-in")
    }
    for (code, passcode) in [(41008, true), (41008, nil), (41007, false), (41007, nil), (41009, true), (41009, false), (41011, nil), (41013, nil), (nil, false)] as [(Int?, Bool?)] {
        let same = refusal(404, code, passcode: passcode)
        try expect(same.kind == .unknownCause && same.httpStatus == 404 && same.providerCode == code, "another refusal stays as it is: \(code as Int?) \(passcode as Bool?)")
    }
}

private func checkExample() async throws {
    let share = Share([
        Share.root: [page([folder("outer", "星环战记")], total: 1)],
        "outer": [page([
            file("星环战记.S01E01.mkv", 3_221_225_472, more: #","format_type":"video/x-matroska""#),
            file("星环战记.S01E02.mkv", 3_221_143_552, more: #","format_type":"video/x-matroska""#),
            file("星环战记.S01E01.srt", 81_920, more: #","format_type":"application/x-subrip""#),
        ], total: 3)],
    ])
    let answer = try await share.answer(title: "星环战记", free: 884_763_262_976)
    // As text, because true and 1 are the same NSNumber.
    func text(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: .sortedKeys) }
    let expected = try JSONSerialization.jsonObject(with: Data(#"""
    { "accountId": "acct", "shareId": "share", "title": "星环战记", "topLevelItemCount": 1, "saveable": true,
      "fileCount": 3, "folderCount": 1, "totalSizeBytes": 6442450944, "skippedItemCount": 0, "truncated": false,
      "freeBytes": 884763262976, "hasEnoughSpace": true,
      "items": [
        { "relativePath": "星环战记", "isDirectory": true, "sizeBytes": 0 },
        { "relativePath": "星环战记/星环战记.S01E01.mkv", "isDirectory": false, "sizeBytes": 3221225472, "formatType": "video/x-matroska" },
        { "relativePath": "星环战记/星环战记.S01E02.mkv", "isDirectory": false, "sizeBytes": 3221143552, "formatType": "video/x-matroska" },
        { "relativePath": "星环战记/星环战记.S01E01.srt", "isDirectory": false, "sizeBytes": 81920, "formatType": "application/x-subrip" } ] }
    """#.utf8))
    try expect(try text(expected) == text(answer), "the example of the contract")

    for title in ["", "a/b", "&unknown;", "a\u{200B}", ".."] + [String(repeating: "a", count: 2049)] {
        // A slash and two dots have a form of their own in the engine.
        let shown = try await share.answer(title: title)["title"] as? String
        let expected: String? = title == "a/b" ? "a／b" : title == ".." ? "．．" : nil
        try expect(shown == expected, "title: " + title.prefix(20))
    }
    let named = try await share.answer(title: "&lt;a&gt;")["title"] as? String
    try expect(named == "<a>", "the title is decoded like a name")
    let untitled = try await share.answer()
    try expect(untitled["title"] == nil && untitled["notSaveableReason"] == nil, "fields without a value are left out")
}

private func checkSpace() async throws {
    let whole = Share([Share.root: [page([file("时轨之门.mkv", 7), file("时轨之门.srt", 3)])]])
    let part = Share([Share.root: [page([file("时轨之门.mkv", 10), folder("a+b", "电影")])]])
    for (share, free, enough) in [(whole, 9, false), (whole, 10, true), (whole, 11, true), (part, 9, false), (part, 10, nil)] as [(Share, Int64, Bool?)] {
        let answer = try await share.answer(free: free)
        try expect(answer.keys.contains("hasEnoughSpace") && answer["hasEnoughSpace"] as? Bool == enough, "space for \(free) bytes")
        try expect(answer["hasEnoughSpace"] is NSNull == (enough == nil), "an open question is null")
        try expect(answer.number("freeBytes") == free && answer.number("totalSizeBytes") == 10, "both sizes")
    }
    let most = try await Share([Share.root: [page([file("时轨之门.mkv", .max), file("时轨之门.srt", 0)])]]).answer()
    try expect(most.number("totalSizeBytes") == .max && most["hasEnoughSpace"] as? Bool == true, "the largest size")
    try await expectUnknown("a sum above the largest size") { _ = try await Share([Share.root: [page([file("时轨之门.mkv", .max), file("时轨之门.srt", 1)])]]).answer() }
}

private func checkTopLevel() async throws {
    for (count, reason) in [(0, "empty_share"), (1, nil), (100, nil), (101, "too_many_top_level_items")] as [(Int, String?)] {
        let entries = files(count), full = count / 50
        let share = Share([Share.root: (0...full).map { page(Array(entries.dropFirst($0 * 50).prefix(50)), total: count) }])
        let answer = try await share.answer()
        try expect(answer.number("topLevelItemCount") == Int64(count) && answer.truncated == false, "\(count) entries at the top")
        try expect(answer["saveable"] as? Bool == (reason == nil) && answer["notSaveableReason"] as? String == reason, "whether \(count) entries can be saved")
    }
    // The user's own share, whatever is in it; only the share itself says so, and only with this number.
    func owned(_ value: String, _ entries: [String]) -> String { page(entries).replacingOccurrences(of: #""list""#, with: #""is_owner":\#(value),"list""#) }
    for count in [0, 1, 101] {
        let entries = files(count), pages = (0...count / 50).map { owned("1", Array(entries.dropFirst($0 * 50).prefix(50))) }
        let mine = try await Share([Share.root: pages]).answer()
        try expect(mine["saveable"] as? Bool == false && mine["notSaveableReason"] as? String == "own_share" && mine.number("topLevelItemCount") == Int64(count), "a share of one's own with \(count) entries")
    }
    for other in ["0", "2", "null", "true", #""1""#] {
        let foreign = try await Share([Share.root: [owned(other, files(1))]]).answer()
        try expect(foreign["saveable"] as? Bool == true && foreign["notSaveableReason"] == nil, "not one's own share: " + other)
    }
    let deep = try await Share([Share.root: [page([folder("a", "电影")])], "a": [page(Array(files(50))), page(files(50)), page(files(1))]]).answer()
    try expect(deep["saveable"] as? Bool == true && deep.number("topLevelItemCount") == 1 && deep.number("fileCount") == 101, "only the top level counts for saving")

    // Whether the share can be saved is unknown as long as its top level is.
    try await expectUnknown("an empty top level that should have entries") { _ = try await Share([Share.root: [page([], total: 3)]]).answer() }
    try await expectUnknown("a top level that ends early") { _ = try await Share([Share.root: [page(files(2), total: 3), page([], total: 3)]]).answer() }
    try await expectUnknown("a top level that takes too many pages") { _ = try await Share([Share.root: (0..<20).map { _ in page(files(1), total: 30) }]).answer() }
    let many = try await Share([Share.root: (0..<3).map { _ in page(files(50), total: 200) } + [page([], total: 200)]]).answer()
    try expect(many.number("topLevelItemCount") == 150 && many.truncated == true && many["saveable"] as? Bool == false, "more than can be saved is certain without the rest")
}

private func checkPages() async throws {
    func calls(_ pages: [String]) async throws -> (Int, [String: Any]) {
        let share = Share([Share.root: [page([folder("a", "电影")], total: 1)], "a": pages]), answer = try await share.answer()
        try expect(share.calls == [Call(folder: "0", page: 1)] + pages.indices.map { Call(folder: "a", page: $0 + 1) }, "each page once and in order")
        return (Int(answer.number("fileCount") ?? -1), answer)
    }
    for total in [nil, "3", "2", "0", "-1", "null", #""9""#, "9.5"] {
        let (count, answer) = try await calls([page(files(3), total: total)])
        try expect(count == 3 && answer.truncated == false, "a short page is the last: " + (total ?? "no total"))
    }
    for total in [nil, "50", "1"] {
        let (count, answer) = try await calls([page(files(50), total: total), page([], total: total)])
        try expect(count == 50 && answer.truncated == false, "a full page may not be the last: " + (total ?? "no total"))
    }
    let (small, whole) = try await calls([page(files(20), total: 45), page(files(20), total: 45), page(files(5), total: 45)])
    try expect(small == 45 && whole.truncated == false, "pages smaller than asked for")
    let (early, part) = try await calls([page(files(20), total: 45), page([], total: 45)])
    try expect(early == 20 && part.truncated == true, "a folder that ends before its total")

    let two = Share([Share.root: [page([folder("a", "电影"), folder("b", "剧集")])], "a": [page([], total: 2)], "b": [page(files(3))]]), rest = try await two.answer()
    try expect(rest.number("fileCount") == 3 && rest.truncated == true, "the folders after it are read")

    // A server may answer a page after the last with one it has sent before.
    let same = files(50)
    let (once, repeated) = try await calls([page(same, total: 50), page(same, total: 50)])
    try expect(once == 50 && repeated.truncated == false && repeated.items.count == 51, "a page that is sent twice counts once")
    let moved = files(60)
    let (each, shifted) = try await calls([page(Array(moved.prefix(50))), page(Array(moved.suffix(11)))])
    try expect(each == 60 && shifted.truncated == true, "an entry on two pages counts once, and stands where another one may have been")
    let (all, certain) = try await calls([page(Array(moved.prefix(50)), total: 60), page(Array(moved.suffix(11)), total: 60)])
    try expect(all == 60 && certain.truncated == false, "unless the total says that none is missing")
    let short = files(40)
    let (behind, late) = try await calls([page(Array(short[0..<20]), total: 40), page(Array(short[15..<35]), total: 40), page(Array(short[35..<40]), total: 40)])
    try expect(behind == 40 && late.truncated == false, "repeated entries do not count towards the total")
    let long = files(104)
    let (hidden, full) = try await calls([page(Array(long[0..<50])), page(Array(long[49..<99])), page(Array(long[99..<104]))])
    try expect(hidden == 104 && full.truncated == true, "a page is full even if one of its entries is not new")
    let (lone, again) = try await calls([page(same), page(same)])
    try expect(lone == 50 && again.truncated == true, "the same page again, without a total")
    let (fewer, fallen) = try await calls([page(files(20), total: 45), page(files(20), total: 40)])
    try expect(fewer == 40 && fallen.truncated == false, "the latest total counts")
    // Entry 51 is never shown, and a total that is too small does not say so.
    let (seen, low) = try await calls([page(Array(moved[0..<50]), total: 50), page([moved[49]] + moved[51..<60], total: 10)])
    try expect(seen == 59 && low.truncated == true, "after a repetition only the exact total says that none is missing")
    let (halved, silent) = try await calls([page(same, total: 60), page([])])
    try expect(halved == 50 && silent.truncated == true, "a total stays known if a later page has none")
    let (steady, read) = try await calls([page(files(20), total: 45), page(files(20)), page(files(5))])
    try expect(steady == 45 && read.truncated == false, "and says that the next page is needed")
    let nameless = (0..<2).map { _ in file("时轨之门.mkv", id: "") }
    let (both, _) = try await calls([page(nameless)])
    try expect(both == 2, "entries without an ID are not the same entry")
}

private func checkLimits() async throws {
    // Folders d1/d2/.../d7 with a last entry at depth 8.
    func chain(_ last: String) -> Share {
        var pages = [Share.root: [page([folder("d1", "d1")])]]
        for depth in 1..<7 { pages["d\(depth)"] = [page([folder("d\(depth + 1)", "d\(depth + 1)")])] }
        pages["d7"] = [page([last])]
        return Share(pages)
    }
    let deepest = "d1/d2/d3/d4/d5/d6/d7/"
    let shallow = chain(file("时轨之门.mkv")), inside = try await shallow.answer()
    try expect(inside.paths.last == deepest + "时轨之门.mkv" && inside.truncated == false && shallow.calls.count == 8, "a file at depth 8")
    let deep = chain(folder("d8", "d8")), below = try await deep.answer()
    try expect(below.paths.last == deepest + "d8" && below.number("folderCount") == 8 && below.truncated == true && deep.calls.count == 8, "a folder at depth 8 is not entered")

    func wide(_ folders: Int) -> Share {
        var pages = [Share.root: [page((0..<folders).map { folder("w\($0)", "w\($0)") })]]
        for index in 0..<folders { pages["w\(index)"] = [page([file("时轨之门.mkv")])] }
        return Share(pages)
    }
    let twenty = wide(19), all = try await twenty.answer()
    try expect(twenty.calls.count == 20 && all.number("fileCount") == 19 && all.truncated == false, "20 pages")
    let more = wide(20), most = try await more.answer()
    try expect(more.calls.count == 20 && most.number("fileCount") == 19 && most.number("folderCount") == 20 && most.truncated == true, "no page after the 20th")

    let ended = wide(19)
    ended.pages["w18"] = [page(files(50), total: 50)]
    let last = try await ended.answer()
    try expect(ended.calls.count == 20 && last.number("fileCount") == 68 && last.truncated == false, "a full 20th page that reaches the total is the last")
    ended.pages["w18"] = [page(files(50))]
    let open = try await ended.answer()
    try expect(ended.calls.count == 20 && open.number("fileCount") == 68 && open.truncated == true, "a full 20th page without a total may not be the last")
    let two = wide(18), mixed = files(95)
    two.pages["w17"] = [page(Array(mixed[0..<50]), total: 100), page(Array(mixed[45..<95]), total: 100)]
    let twice = try await two.answer()
    try expect(two.calls.count == 20 && twice.number("fileCount") == 112 && twice.truncated == true, "repeated entries of the 20th page do not reach the total")
    two.pages["w17"] = [page(files(50), total: 50), page(files(50), total: 120)]
    let grown = try await two.answer()
    try expect(two.calls.count == 20 && grown.number("fileCount") == 117 && grown.truncated == true, "the total of the 20th page counts, not an earlier one")

    func long(_ count: Int, then: [String] = []) -> Share {
        let entries = [folder("a", "电影")] + files(count - 1) + then
        return Share([Share.root: [page([folder("b", "剧集")])], "b": stride(from: 0, through: entries.count, by: 50).map { page(Array(entries.dropFirst($0).prefix(50))) }, "a": [page([])]])
    }
    let full = long(499), exact = try await full.answer()
    try expect(exact.items.count == 500 && exact.number("fileCount") == 498 && exact.truncated == false && full.calls.last == Call(folder: "a", page: 1), "500 entries, and nothing after them")
    let over = long(499, then: [file("晴空物语.mkv", 1_000), folder("c", "c")]), cut = try await over.answer()
    try expect(cut.items.count == 500 && cut.counts == [1, 498, 2, 498, 0] && cut.truncated == true, "nothing after the 500th entry is counted")
    try expect(over.calls.last == Call(folder: "b", page: 10), "no request after the 501st entry")
    let unnamed = try await long(490, then: (0..<11).map { _ in file("a%2Fb") }).answer()
    try expect(unnamed.counts == [1, 498, 2, 498, 9] && unnamed.truncated == true, "an entry without a path counts for the limit")
    let many = files(450), again = Share([
        Share.root: [page([folder("a", "电影")] + files(49)), page([])],
        "a": stride(from: 0, to: 450, by: 50).map { page(Array(many[$0..<$0 + 50]), total: 450) } + [page(Array(many[400..<450]), total: 450)],
    ])
    let repeated = try await again.answer()
    try expect(repeated.items.count == 500 && repeated.truncated == false, "a repeated entry is not the 501st")
}

private func checkNames() async throws {
    let long = String(repeating: "n", count: 2_040)
    let share = Share([
        Share.root: [page([folder("bad", "a\u{200B}"), folder("good", "电影"), file("a%2Fb", 2), file("&unknown;", 4), folder("long", long)])],
        "bad": [page([file("时轨之门.mkv", 8), folder("under", "剧集")])],
        "under": [page([file("雾港的回声.mkv", 16)])],
        "good": [page([file("e\u{301}.mkv", 32), file("\u{E9}.mkv", 64), file("a/b", 128), file("&lt;a", 256)])],
        "long": [page([file("1234567", 512), file("12345678", 1_024), file("密密", 2_048), file("密密a", 4_096), file("密密ab", 8_192)])],
    ])
    let answer = try await share.answer()
    try expect(answer.counts == [5, 13, 4, 16_382, 8], "entries without a path are counted all the same")
    try expect(answer.has(paths: ["电影", long, "电影/e\u{301}.mkv", "电影/\u{E9}.mkv", "电影/a／b", "电影/<a", long + "/1234567", long + "/密密", long + "/密密a"]), "every path that is certain, and no other")
    try expect(share.calls.map(\.folder) == ["0", "bad", "good", "long", "under"], "a folder without a path is entered")
    try expect(answer.truncated == false, "a skipped name is no missing entry")

    let kinds = ["video/x-matroska": true, "a": true, "A1.+_/-": true, String(repeating: "a", count: 64): true,
                 String(repeating: "a", count: 65): false, "": false, "a b": false, "视频": false, "a;b": false, "a\n": false]
    for (kind, kept) in kinds {
        let item = try await Share([Share.root: [page([file("时轨之门.mkv", more: #","format_type":\#(quoted(kind))"#)])]]).answer().items.first
        try expect(item?["formatType"] as? String == (kept ? kind : nil) && item?["relativePath"] != nil, "format type: " + kind)
    }
    let typed = try await Share([Share.root: [page([#"{"fid":"a","dir":true,"file_name":"电影","size":9,"format_type":"video/mp4"}"#])], "a": [page([])]]).answer()
    try expect(typed.items.first?.number("sizeBytes") == 0 && typed.number("totalSizeBytes") == 0, "a folder has no size")
}

private func checkOrder() async throws {
    let share = Share([
        Share.root: [page([folder("a", "a"), file("0.mkv"), folder("b", "b")])],
        "a": [page([folder("aa", "aa"), file("1.mkv")])], "b": [page([folder("ba", "ba")])], "aa": [page([file("2.mkv")])], "ba": [page([])],
    ])
    let order = ["0", "a", "b", "aa", "ba"].map { Call(folder: $0, page: 1) }
    let answer = try await share.answer()
    try expect(share.calls == order, "level by level, in the order of the listing")
    try expect(answer.has(paths: ["a", "0.mkv", "b", "a/aa", "a/1.mkv", "b/ba", "a/aa/2.mkv"]), "the items in the same order")

    for index in order.indices {
        share.before = { if $0 == index + 1 { throw SaveShareFailure(.unknownCause, httpStatus: 500 + index) } }
        let error = try await failure("request \(index)") { _ = try await share.walk() }
        try expect(error.httpStatus == 500 + index && share.calls == Array(order.prefix(index + 1)), "request \(index) that fails ends the walk")
    }
    for index in order.indices.dropLast() {
        share.before = { if $0 == index + 1 { withUnsafeCurrentTask { $0?.cancel() } } }
        let cancelled = await Task { do { _ = try await share.walk(); return false } catch { return error is CancellationError } }.value
        try expect(cancelled && share.calls == Array(order.prefix(index + 1)), "no request after a cancellation during request \(index)")
    }

    let circle = Share([Share.root: [page([folder("a", "a")])], "a": [page([folder("a", "a"), folder("0", "0"), folder("b", "b")])], "b": [page([folder("a", "a")])]])
    let around = try await circle.answer()
    try expect(circle.calls.map(\.folder) == ["0", "a", "b"] && around.number("folderCount") == 5, "a folder is entered once")
    let alike = try await Share([Share.root: [page([folder("a", "a"), file("0.mkv", id: "0")])], "a": [page([file("1.mkv", id: "a")])]]).answer()
    try expect(alike.number("fileCount") == 2, "a file with the ID of a folder is a file")
    for id in [#""""#, "null", "7", #""a+b""#, quoted(String(repeating: "a", count: 129))] {
        let closed = Share([Share.root: [page([#"{"fid":\#(id),"dir":true,"file_name":"电影"}"#, file("时轨之门.mkv")])]]), partly = try await closed.answer()
        try expect(closed.calls.count == 1 && partly.counts == [2, 1, 1, 1, 0] && partly.truncated == true, "a folder that cannot be asked for: " + id)
    }
}

private func checkTypes() async throws {
    func answer(_ text: String) async throws -> [String: Any] { try await Share([Share.root: [text]]).answer() }
    for bad in ["{}", #"{"data":null}"#, #"{"data":[]}"#, #"{"data":{}}"#, #"{"data":{"list":null}}"#, #"{"data":{"list":{}}}"#, #"{"list":[]}"#,
                page(["1"]), page(["null"]), page([file("时轨之门.mkv"), "[]"]), page(files(51))] {
        try await expectUnknown("not a listing: " + bad.prefix(60)) { _ = try await answer(bad) }
    }
    for size in ["null", "-1", "1.5", "1e3", #""1""#, "9223372036854775808", "true"] {
        try await expectUnknown("not a size: " + size) { _ = try await answer(page([#"{"fid":"a","dir":false,"file_name":"a","size":\#(size)}"#])) }
    }
    try await expectUnknown("a file without a size") { _ = try await answer(page([#"{"fid":"a","dir":false,"file_name":"a"}"#])) }
    for dir in [#""dir":false,"#, #""dir":null,"#, #""dir":1,"#, #""dir":"true","#, ""] {
        let entry = try await answer(page([#"{"fid":"a",\#(dir)"file_name":"a","size":3}"#]))
        try expect(entry.counts == [1, 1, 0, 3, 0] && entry.items.first?["isDirectory"] as? Bool == false, "only true makes a folder: " + dir)
    }
    for name in [#""file_name":null,"#, #""file_name":1,"#, #""file_name":"","#, ""] {
        let entry = try await answer(page([#"{"fid":"a",\#(name)"dir":false,"size":3}"#]))
        try expect(entry.counts == [1, 1, 0, 3, 1] && entry.items.isEmpty, "a file without a name: " + name)
    }
    for metadata in ["null", "[]", "1", #"{"_total":[]}"#, #"{"total":9}"#] {
        let entry = try await answer(#"{"data":{"list":[\#(file("a"))],"metadata":{"_total":9}},"metadata":\#(metadata)}"#)
        try expect(entry.number("fileCount") == 1 && entry.truncated == false, "no total: " + metadata)
    }
    for kind in ["null", "1", "[]"] {
        let entry = try await answer(page([file("a", more: #","format_type":\#(kind)"#)]))
        try expect(entry.items.count == 1 && entry.items[0]["formatType"] == nil, "no format type: " + kind)
    }
}

func runSaveShareInspectionChecks() async throws {
    let groups: [(String, () async throws -> Void)] = [
        ("request", checkRequest), ("token and refusal", checkGrant), ("example", checkExample), ("space", checkSpace), ("top level", checkTopLevel),
        ("pages", checkPages), ("limits", checkLimits), ("names", checkNames), ("order", checkOrder), ("types", checkTypes),
    ]
    var failures = [String]()
    for (name, check) in groups {
        do { try await check() } catch { failures.append("\(name): \(error)") }
    }
    guard failures.isEmpty else { throw InspectionCheck("save-share inspection: " + failures.joined(separator: "\n      ")) }
    print("PASS: \(groups.count) save-share inspection groups (request, values, walk, limits, names, result), without a provider")
}
