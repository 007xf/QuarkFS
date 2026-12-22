import Darwin
import Foundation

package enum SaveShareWriteOp: String, Codable, Sendable, CaseIterable { case saveShare = "save_share", createFolder = "create_folder" }

/// What a finished write answers. It is kept in memory only.
package protocol SaveShareWriteResult: Encodable, Sendable { var deduplicated: Bool { get set } }

/// A write as the journal and the records know it: neither a link nor a name.
package struct SaveShareWriteTicket: Sendable {
    package let op: SaveShareWriteOp, key: String, account: String, fingerprint: String
    package init(op: SaveShareWriteOp, key: String, account: String, fingerprint: String) {
        self.op = op; self.key = key; self.account = account; self.fingerprint = fingerprint
    }
    /// The passcode is left out on purpose: another one is no other request.
    package static func save(key: String, share: String, destination: String, account: String, salt: URL) throws -> Self {
        try make(.saveShare, key, account, [share, destination], salt)
    }
    package static func create(key: String, parent: String, name: String, account: String, salt: URL) throws -> Self {
        try make(.createFolder, key, account, [parent, name], salt)
    }
    private static func make(_ op: SaveShareWriteOp, _ key: String, _ account: String, _ fields: [String], _ salt: URL) throws -> Self {
        // With its length before each field, no two requests give the same text.
        let text = ([op.rawValue] + fields + [account]).map { "\($0.utf8.count):\($0)" }.joined()
        return .init(op: op, key: key, account: account, fingerprint: try SaveShareAccount.mac("request-fingerprint", text, at: salt))
    }
    fileprivate func isSameWrite(as other: Self) -> Bool { op == other.op && key == other.key }
}

/// Which writes were sent in the last 24 hours, so that none is sent twice.
/// `begin` comes right before a write is sent; from then on the file says that
/// it may have happened, whatever becomes of this process.
///
/// Within a run a monotonic clock counts. The wall clock only tells a launch how
/// old the entries of earlier runs are.
package final class SaveShareJournal: @unchecked Sendable {
    package enum Outcome: Sendable { case succeeded(any SaveShareWriteResult), unknown(SaveShareFailure) }
    package enum Earlier: Sendable { case none, running, conflict, succeeded(any SaveShareWriteResult), unknown(SaveShareFailure) }
    private enum State: String, Codable { case dispatched = "dispatched_unknown", notSent = "not_sent", succeeded, unknown = "unknown_final" }
    private struct Line: Codable {
        let idempotencyKey: String, op: SaveShareWriteOp, accountId: String, fingerprintHmac: String, state: State, dispatchedAt: String
    }
    private struct Contents: Codable { let schemaVersion: Int, entries: [Line] }
    private struct Entry {
        let ticket: SaveShareWriteTicket, time: String, began: ContinuousClock.Instant
        var state = State.dispatched, outcome: Outcome?, isFromEarlierRun = false
    }
    private struct Damaged: Error {}

    private let file: URL, limits: SaveShareLimits
    private let now: @Sendable () -> ContinuousClock.Instant, wall: @Sendable () -> Date
    private let lock = NSLock()
    private var entries = [Entry]()
    /// After damage nobody knows what was sent, so writes wait until it no longer matters.
    private var refusesUntil: ContinuousClock.Instant?, refusesForThisRun = false
    /// The file does not say yet how a write of this run ended.
    private var isFileBehind = false

    package init(file: URL, records: SaveShareRecords, limits: SaveShareLimits = .init(),
                 now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, wall: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file; self.limits = limits; self.now = now; self.wall = wall
        do { load(try contents(), records) } catch { setAside() }
        checkDamagedFiles()
    }

    package var pause: SaveShareEntry.Pause? {
        lock.withLock {
            if refusesForThisRun { return .untilRestart }
            let time = now()
            guard let end = refusesUntil, end > time else { return nil }
            return .until(wall().addingTimeInterval(time.duration(to: end) / .seconds(1)))
        }
    }

    // MARK: Requests

    package func earlier(_ ticket: SaveShareWriteTicket) throws -> Earlier {
        try lock.withLock {
            try checkUsable()
            forgetOld()
            guard let entry = entries.first(where: { $0.ticket.isSameWrite(as: ticket) }) else { return .none }
            guard entry.ticket.fingerprint == ticket.fingerprint else { return .conflict }
            if entry.isFromEarlierRun { return .unknown(.init(.outcomeUnknown, reason: .alreadyExecutedBeforeRestart)) }
            switch entry.outcome {
            case nil: return .running
            case let .unknown(failure): return .unknown(failure)
            case var .succeeded(result): result.deduplicated = true; return .succeeded(result)
            }
        }
    }
    /// Refuses a write for which the file or the minute has no room. Writes nothing.
    package func checkRoom(_ ticket: SaveShareWriteTicket) throws {
        try lock.withLock {
            try checkUsable()
            forgetOld()
            if try encoded(entries + [entry(ticket)]).count > limits.journalBytes {
                throw full(until: entries.map(\.began).min(), limits.journalAge)
            }
            let window = Duration.seconds(limits.writeWindow), time = now()
            let recent = entries.filter { $0.ticket.op == ticket.op && $0.began.advanced(by: window) > time }.map(\.began).sorted()
            let rate = ticket.op == .saveShare ? limits.saveRate : limits.folderRate
            if recent.count >= rate { throw full(until: recent.dropFirst(recent.count - rate).first, limits.writeWindow) }
        }
    }
    /// The next step is to send the write, or `discard`.
    package func begin(_ ticket: SaveShareWriteTicket) throws {
        try lock.withLock {
            try checkUsable()
            forgetOld()
            guard !entries.contains(where: { $0.ticket.isSameWrite(as: ticket) }) else { throw SaveShareFailure(.unknownCause) }
            let next = entries + [entry(ticket)]
            guard (try? write(next)) != nil else { throw SaveShareFailure(.unknownCause) }
            entries = next; isFileBehind = false
        }
    }
    /// If the file cannot be written now, it goes on saying that the end is
    /// unknown, until a later request corrects it.
    package func finish(_ ticket: SaveShareWriteTicket, _ outcome: Outcome) {
        lock.withLock {
            guard let index = entries.firstIndex(where: { $0.ticket.isSameWrite(as: ticket) }) else { return }
            entries[index].outcome = outcome
            if case .succeeded = outcome { entries[index].state = .succeeded } else { entries[index].state = .unknown }
            isFileBehind = (try? write(entries)) == nil
        }
    }
    /// Takes back what `begin` wrote for a write that was not sent. If the file
    /// cannot be written now, a later request corrects it; if this process ends
    /// before, the key stays bound as if the write had been sent.
    package func discard(_ ticket: SaveShareWriteTicket) {
        lock.withLock {
            entries.removeAll { $0.ticket.isSameWrite(as: ticket) && $0.outcome == nil && !$0.isFromEarlierRun }
            isFileBehind = (try? write(entries)) == nil
        }
    }

    private func entry(_ ticket: SaveShareWriteTicket) -> Entry { .init(ticket: ticket, time: Self.text(wall()), began: now()) }
    private func checkUsable() throws {
        if refusesForThisRun || refusesUntil.map({ $0 > now() }) == true { throw SaveShareFailure(.unknownCause, reason: .journalCorrupt) }
    }
    private func forgetOld() {
        let age = Duration.seconds(limits.journalAge), time = now()
        entries.removeAll { $0.began.advanced(by: age) <= time }
        if isFileBehind { isFileBehind = (try? write(entries)) == nil }
    }
    private func full(until began: ContinuousClock.Instant?, _ span: TimeInterval) -> SaveShareFailure {
        let time = now()
        return SaveShareFailure(.rateLimited, retryAfterSeconds: SaveShareWindow.seconds(from: time, to: (began ?? time).advanced(by: .seconds(span))))
    }

    // MARK: File

    /// Rounded up, so that no entry seems older than it is.
    private static func text(_ date: Date) -> String {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.up)).formatted(.iso8601)
    }
    private static func date(_ text: String) -> Date? {
        guard let date = try? Date(text, strategy: .iso8601), Self.text(date) == text else { return nil }
        return date
    }
    private func encoded(_ entries: [Entry]) throws -> Data {
        try JSONEncoder().encode(Contents(schemaVersion: 1, entries: entries.map {
            Line(idempotencyKey: $0.ticket.key, op: $0.ticket.op, accountId: $0.ticket.account, fingerprintHmac: $0.ticket.fingerprint,
                 state: $0.state, dispatchedAt: $0.time)
        }))
    }
    /// Others see the old file or the new one, never a part.
    private func write(_ entries: [Entry]) throws {
        let data = try encoded(entries)
        guard data.count <= limits.journalBytes else { throw POSIXError(.EFBIG) }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".quarkfs-journal-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SaveSocketPOSIX.failure() }
        var moved = false
        defer {
            close(fd)
            if !moved { unlink(temporary.path) }
        }
        guard fchmod(fd, 0o600) == 0 else { throw SaveSocketPOSIX.failure() }
        try SaveShareRecords.write(data, to: fd)
        try Self.store(fd)
        guard rename(temporary.path, file.path) == 0 else { throw SaveSocketPOSIX.failure() }
        moved = true
        // The new name also has to outlive a power failure. The file is whole
        // either way, so an error here changes nothing.
        let folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folder >= 0 { try? Self.store(folder); close(folder) }
    }
    /// `fsync` alone leaves the data in the cache of the drive. Not every volume knows more.
    private static func store(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        while fsync(fd) != 0 { if errno != EINTR { throw SaveSocketPOSIX.failure() } }
    }
    /// A file with any flaw is not repaired: it may no longer say everything that was sent.
    private func contents() throws -> [Line] {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            throw Damaged()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink <= 1,
              info.st_mode & 0o7777 == 0o600, info.st_size <= Int64(limits.journalBytes) else { throw Damaged() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count <= limits.journalBytes {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw Damaged()
            }
            data.append(contentsOf: buffer[..<count])
        }
        let contents = try JSONDecoder().decode(Contents.self, from: data)
        var writes = Set<String>()
        guard data.count <= limits.journalBytes, contents.schemaVersion == 1, contents.entries.allSatisfy({
            (16...128).contains($0.idempotencyKey.utf8.count) && SaveShareWire.identifier($0.idempotencyKey) && SaveShareWire.accountID($0.accountId)
                && $0.fingerprintHmac.utf8.count == 64 && $0.fingerprintHmac.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                && Self.date($0.dispatchedAt) != nil && writes.insert($0.op.rawValue + " " + $0.idempotencyKey).inserted
        }) else { throw Damaged() }
        return contents.entries
    }

    // MARK: Launch

    private func load(_ lines: [Line], _ records: SaveShareRecords) {
        let time = now(), date = wall(), latest = Self.date(Self.text(date)) ?? date
        var isChanged = false, interrupted = [SaveShareWriteTicket]()
        for line in lines {
            guard line.state != .notSent else { isChanged = true; continue }
            // An entry from the future gets the time of this launch, also in the file: it would never grow old.
            let stored = Self.date(line.dispatchedAt) ?? latest, sent = min(stored, latest)
            if sent < stored { isChanged = true }
            var entry = Entry(ticket: .init(op: line.op, key: line.idempotencyKey, account: line.accountId, fingerprint: line.fingerprintHmac),
                              time: Self.text(sent), began: time.advanced(by: .seconds(-max(0, date.timeIntervalSince(sent)))), state: line.state)
            entry.isFromEarlierRun = true
            if line.state == .dispatched { interrupted.append(entry.ticket) }
            entries.append(entry)
        }
        let open = entries
        forgetOld()
        guard isChanged || !interrupted.isEmpty || entries.count < open.count else { return }
        for index in entries.indices where entries[index].state == .dispatched { entries[index].state = .unknown }
        // The records follow only if the file will not say it again at the next launch.
        if (try? write(entries)) != nil {
            for ticket in interrupted {
                try? records.append(.init(time: date, requestId: nil, ticket: ticket, outcome: .outcomeUnknown, reason: .alreadyExecutedBeforeRestart))
            }
        } else { entries = open }
    }
    private static let damagedName = (prefix: "SaveShare-Journal.", suffix: ".corrupt")
    private func setAside() {
        let stamp = Self.text(wall()).filter { $0 != "-" && $0 != ":" }
        let name = Self.damagedName.prefix + stamp + "." + UUID().uuidString.prefix(8) + Self.damagedName.suffix
        if rename(file.path, file.deletingLastPathComponent().appendingPathComponent(name).path) != 0 { refusesForThisRun = true }
    }
    private func checkDamagedFiles() {
        let folder = file.deletingLastPathComponent(), date = wall()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { refusesForThisRun = true; return }
        let ages = names.filter { $0.hasPrefix(Self.damagedName.prefix) && $0.hasSuffix(Self.damagedName.suffix) }.map { name in
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0 else { return 0.0 }
            let age = date.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) - TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
            // A time in the future becomes that of this launch, or each launch would start the wait again.
            if age < 0 { utimensat(AT_FDCWD, path, Array(repeating: timespec(tv_sec: Int(date.timeIntervalSince1970), tv_nsec: 0), count: 2), AT_SYMLINK_NOFOLLOW) }
            return max(0, age)
        }
        if let youngest = ages.min(), youngest < limits.journalAge { refusesUntil = now().advanced(by: .seconds(limits.journalAge - youngest)) }
    }
}
