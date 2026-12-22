import Darwin
import Foundation
import QuarkFSCore

private struct JournalCheck: Error, CustomStringConvertible { let description: String }
private func expect(_ condition: Bool, _ message: String) throws { if !condition { throw JournalCheck(description: message) } }

private struct Saved: SaveShareWriteResult, Equatable { var name: String, deduplicated = false }
private let account = "acct_" + String(repeating: "0a", count: 16)
private func ticket(_ number: Int, _ op: SaveShareWriteOp = .saveShare, print: Character = "a") -> SaveShareWriteTicket {
    .init(op: op, key: "key-0000000000-\(number)", account: account, fingerprint: String(repeating: print, count: 64))
}
private let day: TimeInterval = 86_400

/// Both clocks move only when a check says so.
private final class Clocks: @unchecked Sendable {
    var wall = Date(), instant = ContinuousClock.now
    func pass(_ seconds: TimeInterval) { wall += seconds; instant = instant.advanced(by: .seconds(seconds)) }
}
/// A support directory of its own; `launch` is what an app start does.
private final class Desk {
    let folder: URL, clocks = Clocks()
    var limits = SaveShareLimits(), records: SaveShareRecords
    var file: URL { folder.appendingPathComponent("SaveShare-Journal.json") }
    var lines: URL { folder.appendingPathComponent("SaveShare-Records.jsonl") }
    init(_ base: URL) throws {
        folder = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        records = SaveShareRecords(file: folder.appendingPathComponent("SaveShare-Records.jsonl"), limits: limits)
    }
    func launch() -> SaveShareJournal {
        records = SaveShareRecords(file: lines, limits: limits)
        let clocks = clocks
        return SaveShareJournal(file: file, records: records, limits: limits, now: { clocks.instant }, wall: { clocks.wall })
    }
    func entries() throws -> [[String: Any]] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        try expect(root.map { Set($0.keys) } == ["schemaVersion", "entries"] && root?["schemaVersion"] as? Int == 1, "the journal has a version and entries only")
        return root?["entries"] as? [[String: Any]] ?? []
    }
    func states() throws -> [String] { try entries().compactMap { $0["state"] as? String } }
    func recorded() throws -> [[String: Any]] {
        guard let text = try? String(contentsOf: lines, encoding: .utf8) else { return [] }
        try expect(text.isEmpty || text.hasSuffix("\n"), "each record is a whole line")
        return try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:] }
    }
    var moved: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".corrupt") } }
    var leftovers: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".tmp") } }
    func writable(_ on: Bool) { chmod(folder.path, on ? 0o700 : 0o500) }
}
private func mode(_ url: URL) -> mode_t? {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : nil
}
private func failure(_ body: () throws -> Void) -> SaveShareFailure? {
    do { try body(); return nil } catch { return error as? SaveShareFailure ?? .init(.accountMismatch) }
}
private func isNew(_ earlier: SaveShareJournal.Earlier) -> Bool { if case .none = earlier { return true }; return false }
private func isRunning(_ earlier: SaveShareJournal.Earlier) -> Bool { if case .running = earlier { return true }; return false }
private func isConflict(_ earlier: SaveShareJournal.Earlier) -> Bool { if case .conflict = earlier { return true }; return false }
private func reason(_ earlier: SaveShareJournal.Earlier) -> SaveShareReason? {
    if case let .unknown(failure) = earlier, failure.kind == .outcomeUnknown { return failure.reason }
    return nil
}

private func checkFile(_ base: URL) throws {
    let desk = try Desk(base)
    desk.clocks.wall = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down) + 0.25)
    let journal = desk.launch(), first = ticket(1)
    try expect(mode(desk.file) == nil, "a first launch writes no journal")
    try expect(isNew(try journal.earlier(first)), "an unknown key is new")
    try journal.checkRoom(first)
    try expect(mode(desk.file) == nil, "nothing is written before the last checks have passed")
    try journal.begin(first)
    let entry = try desk.entries().first ?? [:]
    try expect(Set(entry.keys) == ["idempotencyKey", "op", "accountId", "fingerprintHmac", "state", "dispatchedAt"], "an entry has the six fields of the contract")
    try expect(entry["idempotencyKey"] as? String == first.key && entry["op"] as? String == "save_share" && entry["accountId"] as? String == account
               && entry["fingerprintHmac"] as? String == first.fingerprint && entry["state"] as? String == "dispatched_unknown", "an entry says what was sent")
    let date = entry["dispatchedAt"] as? String ?? ""
    try expect(date.utf8.count == 20 && date.hasSuffix("Z"), "the time is UTC")
    try expect((try? Date(date, strategy: .iso8601))?.timeIntervalSince(desk.clocks.wall) == 0.75, "a part of a second is rounded up, so that no entry ends early")
    try expect(mode(desk.file) == 0o600, "the journal is private")
    journal.finish(first, .succeeded(Saved(name: "晴空物语")))
    try expect(try desk.states() == ["succeeded"], "a finished write is marked")
    let second = ticket(2, .createFolder)
    try journal.begin(second)
    journal.finish(second, .unknown(.init(.outcomeUnknown, reason: .timeout)))
    try expect(try desk.states() == ["succeeded", "unknown_final"], "a write without a known end is marked")
    try expect(!(try String(contentsOf: desk.file, encoding: .utf8)).contains("晴空物语"), "a result is not written to the journal")
    try expect(desk.leftovers.isEmpty, "no temporary file is left")
}

private func checkReplay(_ base: URL) throws {
    let desk = try Desk(base), journal = desk.launch(), first = ticket(1)
    try journal.begin(first)
    try expect(isRunning(try journal.earlier(first)), "the same key is still running")
    try expect(isConflict(try journal.earlier(ticket(1, print: "b"))), "the same key for something else is a conflict, also while it runs")
    try expect(isNew(try journal.earlier(ticket(1, .createFolder))), "each operation has its own keys")
    try expect(failure { try journal.begin(first) }?.kind == .unknownCause, "a key that was sent is not sent again")
    journal.finish(first, .succeeded(Saved(name: "晴空物语")))
    try expect(failure { try journal.begin(first) }?.kind == .unknownCause, "nor after its end")
    for _ in 0..<2 {
        guard case let .succeeded(result) = try journal.earlier(first) else { throw JournalCheck(description: "a finished write is answered again") }
        try expect(result as? Saved == Saved(name: "晴空物语", deduplicated: true), "the answer is the same and says that it is a repetition")
    }
    try expect(isConflict(try journal.earlier(ticket(1, print: "b"))), "a finished key stays bound to its request")
    let second = ticket(2)
    try journal.begin(second)
    journal.finish(second, .unknown(.init(.outcomeUnknown, httpStatus: 502, reason: .timeout)))
    guard case let .unknown(failure) = try journal.earlier(second) else { throw JournalCheck(description: "an unknown end is answered again") }
    try expect(failure.kind == .outcomeUnknown && failure.reason == .timeout && failure.httpStatus == 502, "the error is the stored one")
}

private func checkDiscard(_ base: URL) throws {
    let desk = try Desk(base), journal = desk.launch(), first = ticket(1), second = ticket(2)
    try journal.begin(first); journal.finish(first, .succeeded(Saved(name: "a")))
    try journal.begin(second); journal.discard(second)
    try expect(try desk.states() == ["succeeded"], "what was not sent leaves no entry")
    try expect(isNew(try journal.earlier(second)), "its key can be used again")
    // Only a write of this run without an end can be taken back.
    try expect(failure { try journal.begin(first) } != nil, "a finished key does not begin again")
    journal.discard(first)
    guard case .succeeded = try journal.earlier(first) else { throw JournalCheck(description: "a finished write is not taken back") }
    let twin = try Desk(base), both = twin.launch(), folder = ticket(1, .createFolder)
    try both.begin(first); try both.begin(folder)
    both.finish(folder, .succeeded(Saved(name: "b")))
    try expect(try isRunning(both.earlier(first)) && twin.states() == ["dispatched_unknown", "succeeded"], "an end belongs to its own operation")
    both.discard(folder)
    both.discard(first)
    try expect(try isNew(both.earlier(first)) && !isNew(both.earlier(folder)) && twin.states() == ["succeeded"], "and so does what is taken back")
    let pair = try Desk(base), open = pair.launch()
    try open.begin(first); try open.begin(folder); open.discard(folder)
    try expect(try isRunning(open.earlier(first)) && isNew(open.earlier(folder)), "also while both have no end")
    try both.begin(first)
    let later = twin.launch()
    later.discard(first)
    try expect(reason(try later.earlier(first)) == .alreadyExecutedBeforeRestart, "a write of an earlier run is not taken back")

    desk.writable(false)
    let refused = failure { try journal.begin(second) }
    desk.writable(true)
    try expect(refused?.kind == .unknownCause && refused?.reason == nil, "a journal that cannot be written refuses the write")
    try expect(try isNew(journal.earlier(second)) && desk.states() == ["succeeded"] && desk.leftovers.isEmpty, "and leaves nothing behind")

    // The file cannot be corrected now: it still says that something was sent.
    try journal.begin(second)
    desk.writable(false); journal.discard(second)
    try expect(isNew(try journal.earlier(second)), "the key can be used again in this run")
    try expect(try desk.states() == ["succeeded", "dispatched_unknown"], "the file is unchanged")
    desk.writable(true)
    try expect(try isNew(journal.earlier(ticket(5))) && desk.states() == ["succeeded"], "the next request corrects it")

    let late = ticket(4)
    try journal.begin(late)
    desk.writable(false); journal.finish(late, .succeeded(Saved(name: "b")))
    guard case .succeeded = try journal.earlier(late) else { throw JournalCheck(description: "a finished write stays finished if the file cannot say so") }
    try expect(try desk.states().last == "dispatched_unknown", "the file still says that the end is unknown")
    desk.writable(true)
    try journal.checkRoom(ticket(5))
    try expect(try desk.states() == ["succeeded", "succeeded"], "until the next request")
}

private func checkRestart(_ base: URL) throws {
    let desk = try Desk(base), journal = desk.launch()
    for number in 1...3 { try journal.begin(ticket(number)) }
    journal.finish(ticket(1), .succeeded(Saved(name: "a")))
    journal.finish(ticket(2), .unknown(.init(.outcomeUnknown, reason: .timeout)))
    desk.clocks.pass(5)
    for round in 1...3 {
        let next = desk.launch()
        for number in 1...3 {
            try expect(reason(try next.earlier(ticket(number))) == .alreadyExecutedBeforeRestart, "after a restart the end of write \(number) is not known, launch \(round)")
            try expect(isConflict(try next.earlier(ticket(number, print: "b"))), "its key stays bound, launch \(round)")
        }
        try expect(try desk.states() == ["succeeded", "unknown_final", "unknown_final"], "an interrupted write is closed, launch \(round)")
        let lines = try desk.recorded()
        try expect(lines.count == 1 && lines[0]["idempotencyKey"] as? String == ticket(3).key && lines[0]["outcome"] as? String == "outcome_unknown"
                   && lines[0]["reason"] as? String == "already_executed_before_restart" && lines[0]["op"] as? String == "save_share"
                   && lines[0]["accountId"] as? String == account, "exactly one record for the interrupted write, launch \(round)")
    }

    let held = try Desk(base)
    try held.launch().begin(ticket(1))
    // The records can be written here, unlike the journal.
    try held.records.append(SaveShareRecord(time: held.clocks.wall, requestId: nil, ticket: ticket(9), outcome: .notSent, reason: nil))
    held.writable(false)
    let early = held.launch()
    held.writable(true)
    try expect(reason(try early.earlier(ticket(1))) == .alreadyExecutedBeforeRestart, "an interrupted write is known although the file cannot be corrected")
    try early.begin(ticket(2)); early.finish(ticket(2), .succeeded(Saved(name: "b")))
    try expect(try held.states() == ["dispatched_unknown", "succeeded"] && held.recorded().count == 1, "it stays open, without a record, until a launch can close it")
    _ = held.launch()
    try expect(try held.states() == ["unknown_final", "succeeded"] && held.recorded().count == 2, "the next launch closes it with one record")

    let unsent = try Desk(base), old = unsent.launch()
    try old.begin(ticket(1)); try old.begin(ticket(2))
    try Data(String(contentsOf: unsent.file, encoding: .utf8).replacingOccurrences(of: "dispatched_unknown", with: "not_sent").utf8).write(to: unsent.file)
    chmod(unsent.file.path, 0o600)
    let again = unsent.launch()
    try expect(try isNew(again.earlier(ticket(1))) && unsent.states().isEmpty && unsent.recorded().isEmpty, "what was not sent is forgotten at launch")
}

private func checkAge(_ base: URL) throws {
    let desk = try Desk(base), journal = desk.launch()
    try journal.begin(ticket(1)); journal.finish(ticket(1), .succeeded(Saved(name: "a")))
    desk.clocks.pass(day - 2)
    guard case .succeeded = try journal.earlier(ticket(1)) else { throw JournalCheck(description: "a key is known for 24 hours") }
    try expect(reason(try desk.launch().earlier(ticket(1))) == .alreadyExecutedBeforeRestart, "also after a restart")
    desk.clocks.pass(4)
    try expect(isNew(try journal.earlier(ticket(1))), "an older key is forgotten")
    try journal.begin(ticket(2))
    try expect(try desk.entries().map { $0["idempotencyKey"] as? String } == [ticket(2).key], "and leaves the file with the next write")
    desk.clocks.pass(day + 2)
    try expect(isNew(try desk.launch().earlier(ticket(2))), "an older key is forgotten at launch")
    try expect(try desk.states().isEmpty && desk.recorded().map { $0["idempotencyKey"] as? String } == [ticket(2).key], "its interrupted write still gets a record")

    // Within a run the wall clock does not count.
    let steady = try Desk(base), running = steady.launch()
    try running.begin(ticket(1)); running.finish(ticket(1), .succeeded(Saved(name: "a")))
    steady.clocks.wall += 3 * day
    guard case .succeeded = try running.earlier(ticket(1)) else { throw JournalCheck(description: "a changed wall clock does not age a key") }

    // An entry from the future is as old as the launch that finds it.
    let ahead = try Desk(base)
    try ahead.launch().begin(ticket(1))
    ahead.clocks.wall -= 10 * day
    let found = ahead.launch()
    try expect(reason(try found.earlier(ticket(1))) == .alreadyExecutedBeforeRestart, "an entry from the future counts")
    ahead.clocks.pass(day - 2)
    try expect(reason(try ahead.launch().earlier(ticket(1))) == .alreadyExecutedBeforeRestart, "for 24 hours")
    ahead.clocks.pass(4)
    try expect(isNew(try found.earlier(ticket(1))) && isNew(try ahead.launch().earlier(ticket(1))), "but not longer, although its time was in the future")
    let done = try Desk(base), before = done.launch()
    try before.begin(ticket(1)); before.finish(ticket(1), .succeeded(Saved(name: "a")))
    done.clocks.wall -= 10 * day
    _ = done.launch()
    done.clocks.pass(day + 2)
    try expect(isNew(try done.launch().earlier(ticket(1))), "also if nothing else in the file had to change")
}

private func checkCapacity(_ base: URL) throws {
    let desk = try Desk(base)
    desk.limits.journalBytes = 1_200; desk.limits.saveRate = 1_000
    let journal = desk.launch()
    var number = 0
    while failure({ try journal.checkRoom(ticket(number + 1)) }) == nil, number < 50 {
        number += 1
        try journal.begin(ticket(number)); journal.finish(ticket(number), .succeeded(Saved(name: "a")))
        desk.clocks.pass(100)
    }
    try expect((3...5).contains(number), "the journal has room for some entries: \(number)")
    let size = try Data(contentsOf: desk.file).count
    try expect(size <= 1_200, "the file keeps its limit: \(size)")
    let full = failure { try journal.checkRoom(ticket(99)) }
    // The first entry was written `number` steps of 100 s ago.
    try expect(full?.kind == .rateLimited && full?.retryAfterSeconds == Int(day) - 100 * number, "a full journal says when its oldest entry ends: \(full?.retryAfterSeconds ?? -1)")
    try expect(failure { try journal.begin(ticket(99)) }?.kind == .unknownCause, "and takes no entry above its limit")
    desk.clocks.pass(day - TimeInterval(100 * number) + 1)
    try journal.checkRoom(ticket(99)); try journal.begin(ticket(99))
    try expect(try desk.entries().count == number, "the oldest entry made room")
}

private func checkRates(_ base: URL) throws {
    for (op, rate) in [(SaveShareWriteOp.saveShare, 6), (.createFolder, 12)] {
        let desk = try Desk(base), journal = desk.launch()
        for number in 1...rate {
            try journal.checkRoom(ticket(number, op)); try journal.begin(ticket(number, op))
            if number == 2 { journal.finish(ticket(number, op), .unknown(.init(.outcomeUnknown))) } else { journal.finish(ticket(number, op), .succeeded(Saved(name: "a"))) }
            desk.clocks.pass(2)
        }
        let wait = 60 - 2 * rate
        try expect(failure { try journal.checkRoom(ticket(99, op)) }?.retryAfterSeconds == wait, "\(op.rawValue): \(rate) a minute, whatever their end")
        try expect(failure { try journal.checkRoom(ticket(99, op == .saveShare ? .createFolder : .saveShare)) } == nil, "\(op.rawValue): the other operation has its own limit")
        let next = failure { try desk.launch().checkRoom(ticket(99, op)) }
        try expect(next?.kind == .rateLimited && (wait...wait + 1).contains(next?.retryAfterSeconds ?? 0), "\(op.rawValue): the limit outlives a restart")
        desk.clocks.pass(TimeInterval(wait) - 0.5)
        try expect(failure { try journal.checkRoom(ticket(99, op)) }?.retryAfterSeconds == 1, "\(op.rawValue): at least one second")
        desk.clocks.pass(0.5)
        try journal.checkRoom(ticket(99, op))
    }
    // Entries of the future count from the launch, and there can be more of them than the limit allows.
    let crowd = try Desk(base), instant = crowd.clocks.wall
    func line(_ number: Int, _ age: TimeInterval) -> String {
        #"{"idempotencyKey":"key-0000000000-\#(number)","op":"save_share","accountId":"\#(account)","fingerprintHmac":"\#(String(repeating: "a", count: 64))","state":"succeeded","dispatchedAt":"\#((instant - age).formatted(.iso8601))"}"#
    }
    let many = (1...8).map { line($0, $0 < 3 ? 50 : -600) }.joined(separator: ",")
    try Data(#"{"schemaVersion":1,"entries":[\#(many)]}"#.utf8).write(to: crowd.file); chmod(crowd.file.path, 0o600)
    let wait = failure { try crowd.launch().checkRoom(ticket(99)) }?.retryAfterSeconds ?? 0
    try expect((59...61).contains(wait), "the limit holds until enough of them are old: \(wait)")

    let desk = try Desk(base), journal = desk.launch()
    for number in 1...20 { try journal.checkRoom(ticket(number)); try journal.begin(ticket(number)); journal.discard(ticket(number)) }
    try journal.checkRoom(ticket(99))
}

private func checkCorrupt(_ base: URL) throws {
    let good = #"{"idempotencyKey":"key-0000000000-1","op":"save_share","accountId":"\#(account)","fingerprintHmac":"\#(String(repeating: "a", count: 64))","state":"succeeded","dispatchedAt":"\#(Date().formatted(.iso8601))"}"#
    func journal(_ entries: String) -> String { #"{"schemaVersion":1,"entries":[\#(entries)]}"# }
    let texts: [(String, String)] = [
        ("empty", ""), ("cut", String(journal(good).dropLast(3))), ("text", "journal"), ("list", "[]"), ("no entries", #"{"schemaVersion":1}"#),
        ("other version", journal(good).replacingOccurrences(of: ":1,", with: ":2,")), ("entry", journal("1")),
        ("no key", journal(good.replacingOccurrences(of: "idempotencyKey", with: "key"))), ("short key", journal(good.replacingOccurrences(of: "key-0000000000-1", with: "key"))),
        ("operation", journal(good.replacingOccurrences(of: "save_share", with: "delete"))), ("account", journal(good.replacingOccurrences(of: "acct_", with: "acct-"))),
        ("print", journal(good.replacingOccurrences(of: "aaaa", with: "zzzz"))), ("short print", journal(good.replacingOccurrences(of: "aaaaaaaa", with: "a"))),
        ("state", journal(good.replacingOccurrences(of: "succeeded", with: "done"))), ("time", journal(good.replacingOccurrences(of: "Z\"", with: "\""))),
        ("time zone", journal(good.replacingOccurrences(of: "Z\"", with: "+08:00\""))), ("number for time", journal(good.replacingOccurrences(of: #""dispatchedAt":""#, with: #""dispatchedAt":1,"x":""#))),
        ("twice", journal(good + "," + good)),
    ]
    let desk = try Desk(base)
    try Data(journal(good).utf8).write(to: desk.file); chmod(desk.file.path, 0o600)
    try expect(reason(try desk.launch().earlier(ticket(1))) == .alreadyExecutedBeforeRestart && desk.moved.isEmpty, "the pattern of these checks is a valid journal")

    typealias Damage = (Desk) throws -> Void
    var damages: [(String, Damage)] = texts.map { name, text in (name, { try Data(text.utf8).write(to: $0.file); chmod($0.file.path, 0o600) }) }
    let valid = Data(journal(good).utf8)
    damages += [
        ("readable by others", { try valid.write(to: $0.file); chmod($0.file.path, 0o644) }),
        ("not writable", { try valid.write(to: $0.file); chmod($0.file.path, 0o400) }),
        ("link", { let own = $0.folder.appendingPathComponent("own"); try valid.write(to: own); chmod(own.path, 0o600); symlink(own.path, $0.file.path) }),
        ("dangling link", { symlink("nowhere", $0.file.path) }),
        ("second name", { try valid.write(to: $0.file); chmod($0.file.path, 0o600); link($0.file.path, $0.folder.appendingPathComponent("own").path) }),
        ("directory", { mkdir($0.file.path, 0o700) }),
        ("pipe", { mkfifo($0.file.path, 0o600) }),
        ("too large", { try (valid + Data(repeating: 32, count: 1_048_577 - valid.count)).write(to: $0.file); chmod($0.file.path, 0o600) }),
    ]
    for (name, damage) in damages {
        let desk = try Desk(base)
        try damage(desk)
        let before = mode(desk.file), journal = desk.launch()
        for step in [{ _ = try journal.earlier(ticket(5)) }, { try journal.checkRoom(ticket(5)) }, { try journal.begin(ticket(5)) }] as [() throws -> Void] {
            try expect(failure(step)?.reason == .journalCorrupt, "no write with a damaged journal: \(name)")
        }
        try expect(journal.pause.map { if case let .until(end) = $0 { abs(end.timeIntervalSince(desk.clocks.wall) - day) < 60 } else { false } } == true, "the window can say until when: \(name)")
        try expect(mode(desk.file) == nil && desk.moved.count == 1, "a damaged journal is moved aside: \(name)")
        try expect(desk.moved.first.map { mode(desk.folder.appendingPathComponent($0)) } == before, "its mode is not repaired: \(name)")
        try expect(failure { _ = try desk.launch().earlier(ticket(5)) }?.reason == .journalCorrupt && desk.moved.count == 1, "nor after the next launch: \(name)")
        desk.clocks.pass(day - 60)
        try expect(failure { _ = try journal.earlier(ticket(5)) }?.reason == .journalCorrupt, "for 24 hours: \(name)")
        desk.clocks.pass(120)
        try expect(try isNew(journal.earlier(ticket(5))) && isNew(desk.launch().earlier(ticket(5))), "but not longer: \(name)")
        try expect(journal.pause == nil, "and no more: \(name)")
        try journal.begin(ticket(5))
        try expect(try desk.states() == ["dispatched_unknown"], "a new journal starts: \(name)")
    }
    let largest = try Desk(base)
    try (valid + Data(repeating: 32, count: 1_048_576 - valid.count)).write(to: largest.file); chmod(largest.file.path, 0o600)
    try expect(reason(try largest.launch().earlier(ticket(1))) == .alreadyExecutedBeforeRestart, "a journal of exactly 1 MiB is read")

    let longest = try Desk(base), key = String(repeating: "k", count: 128)
    try Data(journal(good.replacingOccurrences(of: "key-0000000000-1", with: key)).utf8).write(to: longest.file); chmod(longest.file.path, 0o600)
    let known = SaveShareWriteTicket(op: .saveShare, key: key, account: account, fingerprint: String(repeating: "a", count: 64))
    try expect(reason(try longest.launch().earlier(known)) == .alreadyExecutedBeforeRestart, "a key of 128 characters is read")

    // Nobody can see whether there is an earlier damaged file.
    let unseen = try Desk(base)
    chmod(unseen.folder.path, 0o300)
    let blind = unseen.launch()
    chmod(unseen.folder.path, 0o700)
    try expect(failure { _ = try blind.earlier(ticket(5)) }?.reason == .journalCorrupt, "no write if the folder cannot be read")
    try expect(blind.pause == .untilRestart, "which only a restart can change")

    // The clock was wrong when the file was damaged. Its time may not put off the end with every launch.
    let wrong = try Desk(base)
    try Data("journal".utf8).write(to: wrong.file)
    try FileManager.default.setAttributes([.modificationDate: wrong.clocks.wall + 300 * day], ofItemAtPath: wrong.file.path)
    try expect(failure { _ = try wrong.launch().earlier(ticket(5)) }?.reason == .journalCorrupt, "damage of the future counts")
    wrong.clocks.pass(0.9 * day)
    try expect(failure { _ = try wrong.launch().earlier(ticket(5)) }?.reason == .journalCorrupt, "for 24 hours")
    wrong.clocks.pass(0.2 * day)
    try expect(try isNew(wrong.launch().earlier(ticket(5))) && wrong.moved.count == 1, "from the launch that found it, and not longer")

    let two = try Desk(base)
    for (name, age) in [("a", 0.9), ("b", 0.1), ("c", 0.5)] {
        let moved = two.folder.appendingPathComponent("SaveShare-Journal.\(name).corrupt")
        try Data().write(to: moved)
        try FileManager.default.setAttributes([.modificationDate: two.clocks.wall - age * day], ofItemAtPath: moved.path)
    }
    let latest = two.launch()
    two.clocks.pass(0.8 * day)
    try expect(failure { _ = try latest.earlier(ticket(5)) }?.reason == .journalCorrupt, "the latest damage counts")
    two.clocks.pass(0.2 * day)
    try expect(isNew(try latest.earlier(ticket(5))), "and no other")

    let fixed = try Desk(base)
    try Data("journal".utf8).write(to: fixed.file)
    fixed.writable(false)
    let journalOfRun = fixed.launch()
    fixed.writable(true)
    fixed.clocks.pass(2 * day)
    try expect(failure { _ = try journalOfRun.earlier(ticket(5)) }?.reason == .journalCorrupt, "a damaged journal that cannot be moved stops writes for the whole run")
    try expect(journalOfRun.pause == .untilRestart, "and says so")
    try expect(try Data(contentsOf: fixed.file) == Data("journal".utf8), "and stays as it is")
    try expect(try isNew(fixed.launch().earlier(ticket(5))) && fixed.moved.count == 1, "the next launch moves it")
}

private func checkRecords(_ base: URL) throws {
    let desk = try Desk(base)
    _ = desk.launch()
    let whole = SaveShareRecord(time: desk.clocks.wall, requestId: "request", ticket: ticket(1), shareIdHash: "0123456789abcdef", destinationFolderId: "fld_1",
                                savedFileCount: 3, totalSizeBytes: 12, outcome: .succeeded, reason: nil, dirCacheRefreshed: true)
    try desk.records.append(whole)
    try desk.records.append(SaveShareRecord(time: desk.clocks.wall, requestId: nil, ticket: ticket(2, .createFolder), outcome: .notSent, reason: .timeout))
    let lines = try desk.recorded()
    try expect(lines.count == 2 && Set(lines[0].keys) == ["timestamp", "requestId", "idempotencyKey", "op", "accountId", "shareIdHash", "destinationFolderId",
                                                          "savedFileCount", "totalSizeBytes", "outcome", "dirCacheRefreshed"], "a record has the fields of the contract")
    try expect(lines[0]["outcome"] as? String == "succeeded" && lines[0]["savedFileCount"] as? Int == 3 && (lines[0]["timestamp"] as? String)?.hasSuffix("Z") == true, "a record says what happened")
    try expect(Set(lines[1].keys) == ["timestamp", "idempotencyKey", "op", "accountId", "outcome", "reason"] && lines[1]["outcome"] as? String == "not_sent"
               && lines[1]["reason"] as? String == "timeout", "what is not known is left out")
    try expect(mode(desk.lines) == 0o600, "records are private")
    chmod(desk.lines.path, 0o644)
    try desk.records.append(whole)
    try expect(mode(desk.lines) == 0o600, "and become so again")

    let backup = desk.folder.appendingPathComponent("SaveShare-Records.1.jsonl")
    let line = try Data(contentsOf: desk.lines).split(separator: 10)[0].count + 1
    for number in 0..<(2 * 262_144 / line + 20) {
        try desk.records.append(whole)
        let size = try Data(contentsOf: desk.lines).count
        guard size <= 262_144 else { throw JournalCheck(description: "records keep their limit after \(number)") }
    }
    let kept = try Data(contentsOf: backup)
    try expect(kept.count <= 262_144 && kept.count > 262_144 - 2 * line && kept.last == 10 && mode(backup) == 0o600, "one backup holds the lines before")
    try expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).filter { $0.contains("Records") }.count == 2, "there is only one backup")

    try desk.launch().begin(ticket(1))
    try desk.records.clear()
    try expect(mode(desk.lines) == nil && mode(backup) == nil, "clearing removes the records and their backup")
    try expect(try desk.states() == ["dispatched_unknown"], "but not the journal")
    try desk.records.clear()
    try desk.records.append(whole)
    try expect(try desk.recorded().count == 1, "records start again")

    // The run log hears of each end once, even if the records cannot be written.
    final class Heard: @unchecked Sendable { var events = [SaveShareEntry.Event]() }
    let heard = Heard(), deaf = SaveShareRecords(file: desk.folder, report: { heard.events.append($0) })
    for (op, outcome, reason) in [(.saveShare, .dispatched, nil), (.saveShare, .notSent, .timeout), (.saveShare, .succeeded, nil), (.createFolder, .succeeded, nil),
                                  (.createFolder, .outcomeUnknown, .timeout), (.saveShare, .outcomeUnknown, .alreadyExecutedBeforeRestart)] as [(SaveShareWriteOp, SaveShareRecord.Outcome, SaveShareReason?)] {
        let record = SaveShareRecord(time: desk.clocks.wall, requestId: nil, ticket: ticket(1, op), savedFileCount: outcome == .succeeded ? 3 : nil, outcome: outcome, reason: reason)
        try expect((try? deaf.append(record)) == nil, "a folder is no file for records")
    }
    try expect(heard.events == [.saved(files: 3), .createdFolder, .unclear(isFolder: true, isFromEarlierRun: false), .unclear(isFolder: false, isFromEarlierRun: true)],
               "what the run log hears: \(heard.events)")

    let own = desk.folder.appendingPathComponent("own")
    for (name, damage) in [("link", { symlink(own.path, desk.lines.path) }), ("second name", { link(own.path, desk.lines.path) }),
                           ("pipe", { mkfifo(desk.lines.path, 0o600) }), ("directory", { mkdir(desk.lines.path, 0o700) })] as [(String, () -> Int32)] {
        try? FileManager.default.removeItem(at: desk.lines); try? FileManager.default.removeItem(at: own)
        try Data("own".utf8).write(to: own)
        try expect(damage() == 0, "the check can prepare a \(name)")
        try expect(failure { try desk.records.append(whole) } != nil, "records are not written to a \(name)")
        try expect(try Data(contentsOf: own) == Data("own".utf8), "another file stays as it is: \(name)")
    }
}

private func checkPrints(_ base: URL) throws {
    let desk = try Desk(base), salt = desk.folder.appendingPathComponent("SaveShare-Salt.json")
    let save = try SaveShareWriteTicket.save(key: "key-0000000000-1", share: "abc", destination: "f1", account: account, salt: salt)
    let same = try SaveShareWriteTicket.save(key: "key-0000000000-2", share: "abc", destination: "f1", account: account, salt: salt)
    try expect(save.fingerprint == same.fingerprint && save.fingerprint.utf8.count == 64, "the same request has the same print, whatever its key")
    var prints: Set = [save.fingerprint]
    for other in [try SaveShareWriteTicket.save(key: save.key, share: "abcf", destination: "1", account: account, salt: salt),
                  try .save(key: save.key, share: "abd", destination: "f1", account: account, salt: salt),
                  try .save(key: save.key, share: "abc", destination: "f2", account: account, salt: salt),
                  try .save(key: save.key, share: "abc", destination: "f1", account: "acct_" + String(repeating: "1b", count: 16), salt: salt),
                  try .create(key: save.key, parent: "abc", name: "f1", account: account, salt: salt),
                  try .create(key: save.key, parent: "abc", name: "é", account: account, salt: salt),
                  try .create(key: save.key, parent: "abc", name: "e\u{301}", account: account, salt: salt)] {
        try expect(prints.insert(other.fingerprint).inserted, "another request has another print")
    }
    // Computed outside this program, with the bytes 0 to 31 as the secret.
    let fixed = desk.folder.appendingPathComponent("fixed.json")
    try Data(#"{"schemaVersion":1,"secret":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"}"#.utf8).write(to: fixed); chmod(fixed.path, 0o600)
    try expect(try SaveShareRecord.shareIdHash("abc", salt: fixed) == "34fb1a9b2e07ab29"
               && SaveShareWriteTicket.save(key: save.key, share: "abc", destination: "f1", account: account, salt: fixed).fingerprint
                  == "de4b2ce62afd8cd6db54d33b383f856111fc36e4f54009b5d0e63ee9991bb429", "the prints are the ones of the contract")
    let hash = try SaveShareRecord.shareIdHash("abc", salt: salt)
    try expect(hash.utf8.count == 16 && !save.fingerprint.hasPrefix(hash) && hash != (try SaveShareRecord.shareIdHash("abd", salt: salt)), "a share has a short print of its own")
    try FileManager.default.removeItem(at: salt)
    try expect(try SaveShareWriteTicket.save(key: save.key, share: "abc", destination: "f1", account: account, salt: salt).fingerprint != save.fingerprint, "prints depend on the secret of this installation")
}

private func checkParallel(_ base: URL) throws {
    let desk = try Desk(base)
    let journal = desk.launch()
    DispatchQueue.concurrentPerform(iterations: 4) { part in
        for number in 0..<12 {
            let own = ticket(100 * part + number, part == 3 ? .createFolder : .saveShare)
            guard (try? journal.begin(own)) != nil else { continue }
            if number % 3 == 0 { journal.discard(own) } else { journal.finish(own, .succeeded(Saved(name: "\(own.key)"))) }
        }
    }
    try expect(try desk.states() == .init(repeating: "succeeded", count: 32) && desk.leftovers.isEmpty, "every thread finds its own writes")
    for part in 0..<4 {
        let own = ticket(100 * part + 1, part == 3 ? .createFolder : .saveShare)
        guard case let .succeeded(result) = try journal.earlier(own), (result as? Saved)?.name == own.key else { throw JournalCheck(description: "with their own results") }
    }
}

private func checkRefresh(_ base: URL) async throws {
    final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0, ready = true, gone = false
        var signals: Int { lock.withLock { count } }
        func set(_ on: Bool, gone isGone: Bool = false) { lock.withLock { ready = on; gone = isGone } }
        func isReady() -> Bool { lock.withLock { ready } }
        func signal() -> Bool { lock.withLock { if ready, !gone { count += 1 }; return ready && !gone } }
    }
    let engine = Engine(), clocks = Clocks()
    func rig(_ answer: @escaping SaveShareStub.Answer) throws -> ProviderRig {
        try ProviderRig(base, running: { engine.isReady() }, refresh: { engine.signal() }, now: { clocks.instant }, answer)
    }
    let alone = try rig { _ in throw JournalCheck(description: "no request") }
    alone.holder.clear()
    for params in [[:], ["unknown": 1]] as [[String: Any]] {
        let reply = try await alone.call("refresh_cache", params)
        try expect(reply.ok && NSDictionary(dictionary: reply.result) == ["dirCacheRefreshed": true, "webdavRunning": true], "a refresh is sent without a sign-in")
    }
    try expect(engine.signals == 2 && alone.stub.endpoints.isEmpty, "one signal each, and no provider request")
    engine.set(false)
    let idle = try await alone.call("refresh_cache")
    try expect(idle.ok && NSDictionary(dictionary: idle.result) == ["dirCacheRefreshed": false, "webdavRunning": false] && engine.signals == 2, "without a server there is nothing to refresh")
    engine.set(true, gone: true)
    let late = try await alone.call("refresh_cache")
    try expect(late.ok && NSDictionary(dictionary: late.result) == ["dirCacheRefreshed": false, "webdavRunning": true], "a signal that could not be sent is not called sent")
    engine.set(true)
    for _ in 0..<6 { _ = try await alone.call("refresh_cache") }
    clocks.pass(12.5)
    for _ in 0..<10 {
        try expect(try await alone.call("refresh_cache").fails("rate_limited", ["retryAfterSeconds": 48]) && engine.signals == 8, "ten a minute, also those without a signal")
    }
    clocks.pass(47.5)
    try expect(try await alone.call("refresh_cache").ok, "a refused request does not count")

    // Its limit and that of the reads are separate, and it needs no slot.
    let hanging = try rig { _ in try await Task.sleep(for: .seconds(60)); throw JournalCheck(description: "no answer") }
    let reads = [Task { _ = try? await hanging.call("status") }, Task { _ = try? await hanging.call("list_folders") }]
    try expect(await eventually { hanging.stub.endpoints.count == 2 }, "two reads are running")
    for _ in 0..<10 { try expect(try await hanging.call("refresh_cache").ok, "a refresh needs no read slot") }
    let before = engine.signals
    hanging.session.disable()
    try expect(try await hanging.call("refresh_cache").fails("entry_disabled") && engine.signals == before, "no signal after the switch was turned off")
    for read in reads { await read.value }

    // Turned off after the switch was checked, right before the signal: what turns it off has to wait.
    final class Switch: @unchecked Sendable { weak var rig: ProviderRig?; let done = DispatchSemaphore(value: 0); var isOffFirst = false }
    let turned = Switch(), last = engine.signals
    let racing = try ProviderRig(base, refresh: { engine.signal() }, now: {
        if let session = turned.rig?.session {
            Thread.detachNewThread { session.disable(); turned.done.signal() }
            turned.isOffFirst = turned.done.wait(timeout: .now() + 0.1) == .success
        }
        return .now
    }) { _ in throw JournalCheck(description: "no request") }
    turned.rig = racing
    _ = try await racing.call("refresh_cache")
    try expect(!turned.isOffFirst || engine.signals == last, "no signal once the switch is off")
}

func runSaveShareJournalChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("QuarkFS-SaveShare-Journal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, (URL) async throws -> Void)] = [
        ("file", checkFile), ("replay", checkReplay), ("not sent", checkDiscard), ("restart", checkRestart), ("age", checkAge), ("capacity", checkCapacity),
        ("rates", checkRates), ("damage", checkCorrupt), ("threads", checkParallel), ("records", checkRecords), ("prints", checkPrints), ("refresh", checkRefresh),
    ]
    var failed = [String]()
    for (name, check) in groups { do { try await check(base) } catch { failed.append("\(name): \(error)") } }
    guard failed.isEmpty else { throw JournalCheck(description: "save-share journal: " + failed.joined(separator: " | ")) }
    print("PASS: \(groups.count) save-share journal groups (file, repetition, restart, age, capacity, rates, damage, threads, records, refresh)")
}
