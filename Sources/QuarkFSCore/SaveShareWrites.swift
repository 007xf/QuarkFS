import Foundation

// `create_folder` and `save_share` (contract sections 3.2, 4.4 and 4.5): one at
// a time, and each sent at most once. Until it is sent, everything that is
// not certain ends the write; from then on it ends the answer to "what
// happened", never the write.

// MARK: What is asked for

/// Checked for its form only.
package enum SaveShareWriteRequest: Sendable {
    package struct Folder: Sendable { let key: String, account: String, parent: String, path: SaveSharePath, name: String, target: SaveSharePath }
    package struct Save: Sendable {
        let key: String, account: String, share: SaveShareInspectRequest, folder: String, path: SaveSharePath, expectedItems: Int64?
    }
    case createFolder(Folder), save(Save)

    init(_ op: SaveShareWriteOp, _ params: SaveShareJSONObject) throws {
        func checked<T>(_ value: T?, _ field: SaveShareField, _ isValid: (T) -> Bool = { _ in true }) throws -> T {
            guard let value, isValid(value) else { throw SaveShareInvalidField(field: field) }
            return value
        }
        let key = try checked(params["idempotencyKey"]?.string, .idempotencyKey) { $0.utf8.count >= 16 && SaveShareWire.identifier($0) }
        let account = try checked(params["expectedAccountId"]?.string, .expectedAccountId, SaveShareWire.accountID)
        switch op {
        case .createFolder:
            let parent = try checked(params["parentFolderId"]?.string, .parentFolderId, SaveShareWire.identifier)
            let path = try checked(SaveSharePath(params["parentFolderPath"]?.string), .parentFolderPath)
            let typed = try checked(params["name"]?.string, .name) {
                $0.utf8.count <= 255 && $0.unicodeScalars.first?.properties.isWhitespace == false && $0.unicodeScalars.last?.properties.isWhitespace == false
                    && SaveShareName.isPathSegment($0)
            }
            // The engine does not show every name as it was typed.
            let name = try checked(SaveShareName.decodeFileName(SaveShareName.encodeFileName(typed)), .name)
            self = .createFolder(.init(key: key, account: account, parent: parent, path: path, name: name, target: try checked(path.appending(name), .name)))
        case .saveShare:
            let share = try SaveShareInspectRequest(params)
            let folder = try checked(params["destinationFolderId"]?.string, .destinationFolderId, SaveShareWire.identifier)
            let path = try checked(SaveSharePath(params["destinationFolderPath"]?.string), .destinationFolderPath)
            let expected = try params["expectedTopLevelItemCount"].map { try checked($0.int64, .expectedTopLevelItemCount, (1...100).contains) }
            self = .save(.init(key: key, account: account, share: share, folder: folder, path: path, expectedItems: expected))
        }
    }
    fileprivate func ticket(salt: URL) throws -> SaveShareWriteTicket {
        switch self {
        case let .createFolder(r): try .create(key: r.key, parent: r.parent, name: r.name, account: r.account, salt: salt)
        case let .save(r): try .save(key: r.key, share: r.share.shareId, destination: r.folder, account: r.account, salt: salt)
        }
    }
}

// MARK: What is answered

private struct SaveShareFolderResult: SaveShareWriteResult {
    let accountId: String, parentFolderId: String, folderId: String, name: String, folderPath: String, created: Bool, dirCacheRefreshed: Bool
    var deduplicated = false
}
private struct SaveShareSaveResult: SaveShareWriteResult {
    enum Listing: String, Encodable { case complete, truncated, unavailable }
    let accountId: String, destinationFolderId: String, destinationFolderPath: String
    let savedItems: [SaveShareSavedFiles.Item], savedFileCount: Int, skippedItemCount: Int, listing: Listing, dirCacheRefreshed: Bool
    var deduplicated = false
}

/// Until a write is sent, the first reason to stop answers it at once; from
/// then on nothing does but its own end. In between, while the files change, a
/// reason is only noted: the write then ends itself, and leaves nothing behind.
private final class SaveShareWriteRun: @unchecked Sendable {
    private enum Phase { case checking, storing, sent, ended }
    private let lock = NSLock()
    private var phase = Phase.checking, noted: Data?, answer: Data?
    private var caller: CheckedContinuation<Data, Never>?, work: Task<Void, Never>?, timer: Task<Void, Never>?

    func start(_ caller: CheckedContinuation<Data, Never>, limit: TimeInterval, late: @escaping @Sendable () -> Data, _ body: @escaping @Sendable () async -> Data) {
        let early: Data? = lock.withLock {
            if let answer { return answer }
            self.caller = caller
            work = Task { self.finish(await body()) }
            timer = Task { if (try? await Task.sleep(for: .seconds(limit))) != nil { self.stop(late()) } }
            return nil
        }
        if let early { caller.resume(returning: early) }
    }
    func stop(_ answer: Data) {
        let end: (() -> Void)? = lock.withLock {
            if phase == .storing, noted == nil { noted = answer }
            return phase == .checking ? close(answer) : nil
        }
        end?()
    }
    func finish(_ answer: Data) {
        let end: (() -> Void)? = lock.withLock {
            guard phase != .ended else { return nil }
            return close(phase == .sent ? answer : noted ?? answer)
        }
        end?()
    }
    /// False if the write is answered already.
    func store() -> Bool {
        lock.withLock {
            guard phase == .checking else { return false }
            phase = .storing; return true
        }
    }
    func send() throws {
        try lock.withLock {
            guard phase == .storing, noted == nil else { throw CancellationError() }
            phase = .sent
        }
    }
    private func close(_ answer: Data) -> () -> Void {
        let (caller, tasks) = (caller, [work, timer])
        phase = .ended; self.answer = answer; self.caller = nil; work = nil; timer = nil
        return { tasks.forEach { $0?.cancel() }; caller?.resume(returning: answer) }
    }
}

/// The cookie that one write works with. What the provider renews of it
/// meanwhile stays here; the app hears of it, but the shared cookie does not change.
private final class SaveShareOwnCookie: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String
    init(_ text: String) { self.text = text }
    var value: String { lock.withLock { text } }
    func merge(_ headers: [String]) { lock.withLock { text = SaveShareCookieHolder.merging(text, headers: headers) } }
}

private struct SaveShareExpired: Error {}
/// Ends `body` when the time is over, and returns only after it has ended.
private func within<T: Sendable>(_ end: ContinuousClock.Instant, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask { try await Task.sleep(until: end, clock: .continuous); throw SaveShareExpired() }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw SaveShareExpired() }
        return first
    }
}

// MARK: The writes

final class SaveShareWriter: @unchecked Sendable {
    fileprivate let holder: SaveShareCookieHolder, provider: SaveShareProviderClient, salt: URL
    fileprivate let journal: SaveShareJournal, records: SaveShareRecords, rate: SaveShareRate, limits: SaveShareLimits
    fileprivate let present: @Sendable () throws -> Bool, refresh: @Sendable () -> Bool
    private let lock = NSLock()
    private var isBusy = false

    init(holder: SaveShareCookieHolder, provider: SaveShareProviderClient, salt: URL, journal: SaveShareJournal, records: SaveShareRecords, rate: SaveShareRate,
         limits: SaveShareLimits, present: @escaping @Sendable () throws -> Bool, refresh: @escaping @Sendable () -> Bool) {
        self.holder = holder; self.provider = provider; self.salt = salt; self.journal = journal; self.records = records
        self.rate = rate; self.limits = limits; self.present = present; self.refresh = refresh
    }

    func respond(_ request: SaveShareWriteRequest, id: String, session: SaveShareSession) async -> Data {
        let ticket: SaveShareWriteTicket
        do { ticket = try request.ticket(salt: salt) } catch { return Self.failure(error, id) }
        // In one step: a write that ends in between may have been this one.
        let early: Data? = lock.withLock {
            if let answer = earlier(ticket, id) { return answer }
            if isBusy { return SaveShareWire.error(.busy, requestId: id) }
            isBusy = true; return nil
        }
        if let early { return early }
        defer { lock.withLock { isBusy = false } }

        let run = SaveShareWriteRun(), watcher = UUID(), stopped = SaveShareWire.error(.entryDisabled, requestId: id)
        guard session.watch(watcher, { run.stop(stopped) }) else { return stopped }
        defer { session.unwatch(watcher) }
        let job = SaveShareWriteJob(writer: self, ticket: ticket, id: id, session: session, run: run)
        let limit = if case .save = request { limits.saveCheckTimeout } else { limits.folderCheckTimeout }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { caller in
                run.start(caller, limit: limit, late: { job.refusal(SaveShareFailure(.unknownCause, reason: .timeout)) }) { await job.perform(request) }
            }
        } onCancel: { run.stop(stopped) }
    }
    /// The answer to a write that was sent before with the same key.
    private func earlier(_ ticket: SaveShareWriteTicket, _ id: String) -> Data? {
        do {
            switch try journal.earlier(ticket) {
            case .none: return nil
            case .running: return SaveShareWire.error(.busy, requestId: id)
            case .conflict: return Self.failure(SaveShareInvalidField(field: .idempotencyKey), id)
            case let .succeeded(result): return SaveShareWire.success(result, requestId: id, limit: limits.maxResponseBytes)
            case let .unknown(failure): return Self.failure(failure, id)
            }
        } catch { return Self.failure(error, id) }
    }
    fileprivate static func failure(_ error: Error, _ id: String) -> Data {
        if let invalid = error as? SaveShareInvalidField { return SaveShareWire.failure(.init(.invalidRequest), requestId: id, field: invalid.field) }
        return SaveShareWire.failure(error as? SaveShareFailure ?? .init(.unknownCause), requestId: id)
    }
}

/// One write, from its checks to its answer. Its steps follow each other, so
/// what changes here is never touched by two of them.
private final class SaveShareWriteJob: @unchecked Sendable {
    private let writer: SaveShareWriter, ticket: SaveShareWriteTicket, id: String, session: SaveShareSession, run: SaveShareWriteRun
    private let snapshot: SaveShareSnapshot, cookie: SaveShareOwnCookie
    private var isCharged = false, isSent = false
    private var folder = "", shareIdHash: String?
    private var limits: SaveShareLimits { writer.limits }
    private var provider: SaveShareProviderClient { writer.provider }

    init(writer: SaveShareWriter, ticket: SaveShareWriteTicket, id: String, session: SaveShareSession, run: SaveShareWriteRun) {
        self.writer = writer; self.ticket = ticket; self.id = id; self.session = session; self.run = run
        snapshot = writer.holder.snapshot(); cookie = SaveShareOwnCookie(snapshot.cookie ?? "")
    }

    func perform(_ request: SaveShareWriteRequest) async -> Data {
        do {
            let isPresent = try writer.present()
            guard isPresent, snapshot.cookie?.isEmpty == false else {
                throw isPresent && snapshot.cookie == nil ? SaveShareFailure(.unknownCause, reason: .credentialUnavailable) : SaveShareFailure(.notSignedIn)
            }
            switch request {
            case let .createFolder(r): return try await createFolder(r)
            case let .save(r): return try await save(r)
            }
        } catch { return refusal(error) }
    }

    // MARK: Before

    /// The switch is on, and the sign-in is the one that the write began with.
    private func current<T>(_ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        return try session.active { try writer.holder.current(snapshot.generation, body) }
    }
    /// The answer to a write that was not sent.
    func refusal(_ error: Error) -> Data {
        do { return try session.active { try writer.holder.current(snapshot.generation) { SaveShareWriter.failure(error, id) } } }
        catch is SaveShareCookieHolder.GenerationChanged {
            return SaveShareWire.error(writer.holder.snapshot().cookie == nil ? .notSignedIn : .accountMismatch, requestId: id)
        } catch { return SaveShareWire.error(.entryDisabled, requestId: id) }
    }
    @Sendable private func receive(_ headers: [String]) {
        cookie.merge(headers)
        writer.holder.report(headers, generation: snapshot.generation)
    }
    /// A write counts as one read, however much it asks for.
    private func read<T>(_ call: (_ cookie: String, _ limit: Int, _ receive: @escaping @Sendable ([String]) -> Void) async throws -> T) async throws -> T {
        if isSent { try Task.checkCancellation() } else {
            try current { if !isCharged { try writer.rate.take(); isCharged = true } }
        }
        return try await call(cookie.value, limits.maxProviderBytes, receive)
    }
    private func checkAccount(_ expected: String) async throws {
        var account = snapshot.account
        if account == nil {
            let own = try await read { try await provider.account(cookie: $0, limit: $1, receive: $2) { try SaveShareAccount.derive($0, at: self.writer.salt) } }
            try session.active { try writer.holder.store(account: own, generation: snapshot.generation) }
            account = own
        }
        guard account == expected else { throw SaveShareFailure(.accountMismatch) }
    }
    private func destination(_ id: String, _ path: SaveSharePath) -> SaveShareDestination {
        folder = id
        return SaveShareDestination(id: id, path: path, limits: limits) { folder, page in
            try await self.read { try await self.provider.entries(of: folder, page: page, cookie: $0, limit: $1, receive: $2) }
        }
    }

    // MARK: Sending

    /// Returns only if the write may be sent now, and has to be: from here on
    /// the files say that it may have happened.
    private func dispatch() throws {
        guard run.store() else { throw CancellationError() }
        try current {}
        try writer.journal.checkRoom(ticket)
        var isStored = false
        do {
            try writer.journal.begin(ticket)
            isStored = true
            try record(.dispatched)
            try current { try run.send() }
        } catch {
            if isStored { writer.journal.discard(ticket) }
            try? record(.notSent)
            throw error
        }
        isSent = true
    }
    private func record(_ outcome: SaveShareRecord.Outcome, reason: SaveShareReason? = nil, files: Int? = nil, size: Int64? = nil, isRefreshed: Bool? = nil) throws {
        try writer.records.append(.init(time: Date(), requestId: id, ticket: ticket, shareIdHash: shareIdHash, destinationFolderId: folder, savedFileCount: files,
                                        totalSizeBytes: size, outcome: outcome, reason: reason, dirCacheRefreshed: isRefreshed))
    }

    // MARK: After

    // The files say less than the answer if they cannot be written now; the
    // answer stays right. A repetition may be answered once the journal knows the
    // end, so by then `status` must not know the old space any more.
    private func succeeded(_ result: some SaveShareWriteResult, files: Int? = nil, size: Int64? = nil, isRefreshed: Bool) -> Data {
        writer.holder.writeEnded()
        writer.journal.finish(ticket, .succeeded(result))
        try? record(.succeeded, files: files, size: size, isRefreshed: isRefreshed)
        return SaveShareWire.success(result, requestId: id, limit: limits.maxResponseBytes)
    }
    private func unknown(_ error: Error) -> Data {
        let failure = error is SaveShareExpired ? SaveShareFailure(.outcomeUnknown, reason: .taskTimeout) : SaveShareProviderClient.outcomeUnknown(error)
        writer.holder.writeEnded()
        writer.journal.finish(ticket, .unknown(failure))
        try? record(.outcomeUnknown, reason: failure.reason)
        return SaveShareWriter.failure(failure, id)
    }
    private func end(after time: TimeInterval) -> ContinuousClock.Instant { .now.advanced(by: .seconds(time)) }

    // MARK: create_folder

    private func createFolder(_ request: SaveShareWriteRequest.Folder) async throws -> Data {
        func result(_ folder: String, _ name: String, _ path: SaveSharePath, isNew: Bool, isRefreshed: Bool) -> SaveShareFolderResult {
            .init(accountId: request.account, parentFolderId: request.parent, folderId: folder, name: name, folderPath: path.text, created: isNew, dirCacheRefreshed: isRefreshed)
        }
        try await checkAccount(request.account)
        let parent = destination(request.parent, request.path)
        try await parent.check()

        let name = SaveShareName.loose(request.name), incomplete = SaveShareFailure(.unknownCause, reason: .collisionCheckIncomplete)
        var same = [SaveShareListing.Entry](), isClear = true
        let isWhole = try await parent.entries { entry in
            guard let own = entry.name else { isClear = false; return true }
            if SaveShareName.loose(own) == name { same.append(entry) }
            return true
        }
        guard same.allSatisfy(\.isDirectory) else { throw SaveShareInvalidField(field: .name) }
        guard isWhole else { throw incomplete }
        guard same.count <= 1 else { throw SaveShareFailure(.destinationMissing, reason: .ambiguousName) }
        if let folder = same.first {
            guard let folderId = folder.id, let own = folder.name, let path = request.path.appending(own) else { throw SaveShareFailure(.unknownCause) }
            let existing = result(folderId, own, path, isNew: false, isRefreshed: false)
            return try current { SaveShareWire.success(existing, requestId: id, limit: limits.maxResponseBytes) }
        }
        guard isClear else { throw incomplete }

        let write = try provider.seal(.createFolder(parent: request.parent, name: request.name), cookie: cookie.value)
        try dispatch()
        let end = end(after: limits.folderSendTimeout), created: String
        do { created = try await within(end) { try await self.provider.createFolder(write, limit: self.limits.maxProviderBytes, receive: self.receive) } }
        catch { return unknown(error) }
        // It exists. The engine is told only when its listing would show it.
        let isVisible = (try? await within(end) { try await self.wait(for: created, in: parent) }) != nil
        let isRefreshed = isVisible && writer.refresh()
        return succeeded(result(created, request.name, request.target, isNew: true, isRefreshed: isRefreshed), isRefreshed: isRefreshed)
    }
    private func wait(for id: String, in folder: SaveShareDestination) async throws {
        while true {
            var isThere = false
            _ = try await folder.entries { isThere = $0.id == id; return !isThere }
            if isThere { return }
            try await Task.sleep(for: .seconds(limits.pollInterval))
        }
    }

    // MARK: save_share

    private func save(_ request: SaveShareWriteRequest.Save) async throws -> Data {
        try await checkAccount(request.account)
        let share = request.share
        let grant = try await read { try await provider.grant(share: share.shareId, passcode: share.passcode, cookie: $0, limit: $1, receive: $2) }
        let entries = try await topLevel(of: share.shareId, grant.token)
        if let expected = request.expectedItems, expected != entries.count { throw SaveShareFailure(.shareNotSaveable, reason: .changedSinceInspection) }
        // Each has to be named to the provider; without one the share would not be saved whole.
        let items = try entries.map { entry in
            guard let id = entry.id, let token = entry.token else { throw SaveShareFailure(.unknownCause) }
            return SaveShareWrite.Item(id: id, token: token)
        }
        let destination = destination(request.folder, request.path)
        try await destination.check()
        let old = try await checkNames(entries, in: destination)
        let quota = try await read { try await provider.quota(cookie: $0, limit: $1, receive: $2) }, free = max(0, quota.total - quota.used)
        guard let required = Self.sum(entries.map(\.size)) else { throw SaveShareFailure(.unknownCause) }
        guard required <= free else { throw SaveShareFailure(.noSpace, requiredBytes: required, freeBytes: free) }

        shareIdHash = try SaveShareRecord.shareIdHash(share.shareId, salt: writer.salt)
        let write = try provider.seal(.save(share: share.shareId, token: grant.token, items: items, destination: request.folder), cookie: cookie.value)
        try dispatch()
        let reported: [String]
        do {
            reported = try await within(end(after: limits.saveSendTimeout)) {
                let task = try await self.provider.save(write, limit: self.limits.maxProviderBytes, receive: self.receive)
                return try await self.wait(for: task)
            }
        } catch { return unknown(error) }

        // It is saved. What follows only finds out what to show.
        let files = SaveShareSavedFiles(), new = reported.filter { !old.contains($0) }
        if !new.isEmpty { try? await within(end(after: limits.saveListTimeout)) { try await files.read(new, below: destination) } }
        let isRefreshed = writer.refresh(), isKnown = files.found > 0
        let result = result(request, files, isWhole: files.isWhole && new.count >= items.count, isRefreshed: isRefreshed)
        return succeeded(result, files: isKnown ? files.items.count : nil, size: isKnown ? Self.sum(files.items.map(\.sizeBytes)) : nil, isRefreshed: isRefreshed)
    }
    /// All of them, with nothing below them: a share is saved whole or not at all.
    private func topLevel(of share: String, _ token: String) async throws -> [SaveShareListing.Entry] {
        var entries = [SaveShareListing.Entry](), pages = limits.inspectPages
        let isWhole = try await SaveShareWalk.entries(of: "0", pages: &pages, page: { folder, page in
            let listing = try await self.read { try await self.provider.listing(share: share, token: token, folder: folder, page: page, cookie: $0, limit: $1, receive: $2) }
            // The provider's own page does not offer to save it either.
            guard !listing.isOwn else { throw SaveShareFailure(.shareNotSaveable, reason: .ownShare) }
            return listing
        }) { entries.append($0); return entries.count <= limits.inspectTopLevelItems }
        guard entries.count <= limits.inspectTopLevelItems else { throw SaveShareFailure(.shareNotSaveable, reason: .tooManyTopLevelItems) }
        guard isWhole else { throw SaveShareFailure(.unknownCause) }
        guard !entries.isEmpty else { throw SaveShareFailure(.shareNotSaveable, reason: .emptyShare) }
        return entries
    }
    /// What the provider does with a second entry of the same name is not known.
    /// Returns the IDs of what is there already.
    private func checkNames(_ entries: [SaveShareListing.Entry], in destination: SaveShareDestination) async throws -> Set<String> {
        let own = entries.compactMap(\.name).map(SaveShareName.loose), names = Set(own)
        guard names.count == own.count else { throw SaveShareFailure(.shareNotSaveable, reason: .nameConflict) }
        var isClear = entries.allSatisfy { $0.name != nil }, old = Set<String>()
        let isWhole = try await destination.entries { entry in
            if let id = entry.id { old.insert(id) }
            guard let own = entry.name else { isClear = false; return true }
            if names.contains(SaveShareName.loose(own)) { throw SaveShareFailure(.shareNotSaveable, reason: .nameConflict) }
            return true
        }
        guard isWhole, isClear else { throw SaveShareFailure(.shareNotSaveable, reason: .collisionCheckIncomplete) }
        return old
    }
    /// The IDs of the new entries. A question that got lost is asked again; one that was refused is not.
    private func wait(for task: String) async throws -> [String] {
        var failures = 0, polls = 0
        while true {
            do {
                defer { polls += 1 }
                switch try await read({ try await provider.progress(of: task, poll: polls, cookie: $0, limit: $1, receive: $2) }) {
                case let .done(ids): return ids
                case .failed: throw SaveShareFailure(.outcomeUnknown, reason: .providerErrorAfterDispatch)
                case .running: failures = 0
                }
            } catch let failure as SaveShareFailure where failure.kind == .unknownCause && failure.httpStatus.map({ $0 >= 500 }) != false {
                failures += 1
                guard failures < limits.pollFailures else { throw failure }
            }
            try await Task.sleep(for: .seconds(limits.pollInterval))
        }
    }
    private func result(_ request: SaveShareWriteRequest.Save, _ files: SaveShareSavedFiles, isWhole: Bool, isRefreshed: Bool) -> SaveShareSaveResult {
        let items = files.items.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        func result(_ count: Int) -> SaveShareSaveResult {
            .init(accountId: request.account, destinationFolderId: request.folder, destinationFolderPath: request.path.text, savedItems: Array(items.prefix(count)),
                  savedFileCount: count, skippedItemCount: files.skipped,
                  listing: files.found == 0 ? .unavailable : isWhole && count == items.count ? .complete : .truncated, dirCacheRefreshed: isRefreshed)
        }
        // A list that is too long for one answer would make an error of it, also
        // for a later request with the longest ID.
        var count = items.count
        while count > 0, SaveShareWire.success(result(count), requestId: String(repeating: "r", count: 128), limit: .max).count > limits.maxResponseBytes {
            count -= max(1, count / 8)
        }
        return result(count)
    }
    /// Nil if there is no such number.
    private static func sum(_ sizes: [Int64?]) -> Int64? {
        sizes.reduce(0) { sum, size in
            guard let sum, let size else { return nil }
            let (next, isTooLarge) = sum.addingReportingOverflow(size)
            return isTooLarge ? nil : next
        }
    }
}
