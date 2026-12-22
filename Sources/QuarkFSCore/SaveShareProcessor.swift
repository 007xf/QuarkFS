import Foundation

/// Bound to one server launch. An accepted client cannot use the next launch's
/// token or receive a result from it, even during a fast stop/start.
public final class SaveShareSession: @unchecked Sendable {
    private let lock = NSLock()
    private var token: [UInt8]?
    private var watchers = [UUID: @Sendable () -> Void]()
    public init(token: String) { self.token = Array(token.utf8) }
    public var isEnabled: Bool { lock.withLock { token != nil } }
    public func disable() {
        let wake: [@Sendable () -> Void] = lock.withLock {
            token = nil
            let values = Array(watchers.values); watchers.removeAll(); return values
        }
        wake.forEach { $0() }
    }
    func active<T>(_ f: () throws -> T) throws -> T {
        try lock.withLock {
            guard token != nil else { throw SaveShareFailure(.entryDisabled) }
            return try f()
        }
    }
    fileprivate func auth(_ supplied: String?) -> SaveShareErrorKind? {
        lock.withLock {
            guard let token else { return .entryDisabled }
            // The loop always examines the full secret; never use String ==.
            let bytes = Array((supplied ?? "").utf8.prefix(44))
            var diff: UInt64 = UInt64(bytes.count ^ 43) | UInt64(token.count ^ 43)
            for i in 0..<43 {
                diff |= UInt64((i < bytes.count ? bytes[i] : 0) ^ (i < token.count ? token[i] : 0))
            }
            return diff == 0 ? nil : .unauthorized
        }
    }
    func watch(_ id: UUID, _ action: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard token != nil else { return false }
            watchers[id] = action; return true
        }
    }
    func unwatch(_ id: UUID) { lock.withLock { _ = watchers.removeValue(forKey: id) } }
}

private enum SaveShareOp: Sendable {
    case status, list(String, String?, Int, Int), inspect(SaveShareInspectRequest)
    var isStatus: Bool { if case .status = self { return true }; return false }
}

private struct SaveShareStatus: Encodable {
    let signedIn: Bool, credentialUnavailable: Bool?, accountId: String?
    let totalBytes: Int64?, usedBytes: Int64?, freeBytes: Int64?
    let webdavRunning: Bool, appVersion: String
}

private struct SaveShareRefresh: Encodable { let dirCacheRefreshed: Bool, webdavRunning: Bool }

/// At most `rate` requests in any span of time.
struct SaveShareWindow {
    private var times = [ContinuousClock.Instant]()
    mutating func take(_ rate: Int, per span: TimeInterval, at time: ContinuousClock.Instant) throws {
        let span = Duration.seconds(max(0, span))
        times.removeAll { $0.advanced(by: span) <= time }
        guard times.count < rate else {
            throw SaveShareFailure(.rateLimited, retryAfterSeconds: Self.seconds(from: time, to: (times.first ?? time).advanced(by: span)))
        }
        times.append(time)
    }
    /// Whole seconds, rounded up, at least one.
    static func seconds(from time: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let wait = time.duration(to: end).components
        return max(1, Int(wait.seconds) + (wait.attoseconds > 0 ? 1 : 0))
    }
}

/// All requests of the channel that ask the provider something share one limit.
final class SaveShareRate: @unchecked Sendable {
    private let lock = NSLock(), limits: SaveShareLimits, now: @Sendable () -> ContinuousClock.Instant
    private var calls = SaveShareWindow()
    init(_ limits: SaveShareLimits, now: @escaping @Sendable () -> ContinuousClock.Instant) { self.limits = limits; self.now = now }
    func take() throws { try lock.withLock { try calls.take(limits.readRate, per: limits.readWindow, at: now()) } }
}

/// The operation does not join an uncooperative fixture on stop or deadline.
/// Only the winning answer is delivered; timed-out work cannot mutate state.
private final class SaveShareRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Never>?
    private var result: Data?
    private var tasks = [Task<Void,Never>]()
    func start(_ c: CheckedContinuation<Data,Never>) {
        let done: Data? = lock.withLock {
            if let result { return result }
            continuation = c; return nil
        }
        if let done { c.resume(returning: done) }
    }
    func add(_ task: Task<Void,Never>) {
        let done = lock.withLock { if result != nil { return true }; tasks.append(task); return false }
        if done { task.cancel() }
    }
    func finish(_ answer: Data) {
        let outputs: (CheckedContinuation<Data,Never>?,[Task<Void,Never>]) = lock.withLock {
            guard result == nil else { return (nil,[]) }
            result = answer
            let c = continuation, t = tasks; continuation = nil; tasks = []; return (c,t)
        }
        outputs.1.forEach { $0.cancel() }; outputs.0?.resume(returning: answer)
    }
}

public final class SaveShareProcessor: @unchecked Sendable {
    private let holder: SaveShareCookieHolder, provider: SaveShareProviderClient, salt: URL
    private let writer: SaveShareWriter, rate: SaveShareRate
    private let present: @Sendable () throws -> Bool
    private let running: @Sendable () -> Bool, refresh: @Sendable () -> Bool
    private let version: @Sendable () -> String
    private let limits: SaveShareLimits
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var reads = 0
    private var refreshes = SaveShareWindow()

    /// `refreshWebDAV` and `webDAVRunning` have to return at once and may never
    /// wait for the main thread: whoever turns the switch off waits for them.
    package init(holder: SaveShareCookieHolder, provider: SaveShareProviderClient, saltFile: URL, journal: SaveShareJournal, records: SaveShareRecords,
                credentialPresent: @escaping @Sendable () throws -> Bool, webDAVRunning: @escaping @Sendable () -> Bool,
                refreshWebDAV: @escaping @Sendable () -> Bool, appVersion: @escaping @Sendable () -> String, limits: SaveShareLimits = .init(),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.holder = holder; self.provider = provider; self.salt = saltFile
        self.present = credentialPresent; self.running = webDAVRunning; self.refresh = refreshWebDAV; self.version = appVersion
        self.limits = limits; self.now = now
        rate = SaveShareRate(limits, now: now)
        writer = SaveShareWriter(holder: holder, provider: provider, salt: saltFile, journal: journal, records: records, rate: rate, limits: limits,
                                 present: credentialPresent, refresh: refreshWebDAV)
    }

    func clearCredentialsOnDisable() { holder.clear() }

    public func respond(_ payload: Data, session: SaveShareSession) async -> Data {
        await respond(SaveShareParsedRequest(payload, limit: limits.maxRequestBytes), session: session)
    }

    func respond(_ request: SaveShareParsedRequest, session: SaveShareSession) async -> Data {
        func invalid(_ id: String, _ field: SaveShareField? = nil) -> Data {
            SaveShareWire.failure(.init(.invalidRequest), requestId: id, field: field)
        }
        guard let obj = request.object else { return invalid("") }
        let id = request.echoID
        guard !id.isEmpty else { return invalid("", .requestId) }
        guard let protocolVersion = obj["protocolVersion"]?.int64 else { return invalid(id,.protocolVersion) }
        guard protocolVersion == 1 else { return SaveShareWire.error(.versionNotSupported, requestId: id) }
        if let kind = session.auth(obj["token"]?.string) { return SaveShareWire.error(kind, requestId: id) }
        guard let name = obj["op"]?.string else { return invalid(id,.op) }
        let isStatus = name.utf8.elementsEqual("status".utf8), isInspect = name.utf8.elementsEqual("inspect_share".utf8)
        let isRefresh = name.utf8.elementsEqual("refresh_cache".utf8)
        guard isStatus || isInspect || isRefresh || request.writeOp != nil || name.utf8.elementsEqual("list_folders".utf8) else { return invalid(id,.op) }
        if obj["params"] != nil, obj["params"]?.object == nil { return invalid(id,.params) }
        if isRefresh { return refreshCache(id, session) }
        let params = obj["params"]?.object ?? SaveShareJSONObject()
        if let write = request.writeOp {
            do { return await writer.respond(try SaveShareWriteRequest(write, params), id: id, session: session) }
            catch { return invalid(id, (error as? SaveShareInvalidField)?.field) }
        }
        let op: SaveShareOp
        if isStatus { op = .status }
        else if isInspect {
            do { op = .inspect(try SaveShareInspectRequest(params)) }
            catch { return invalid(id, (error as? SaveShareInvalidField)?.field) }
        } else {
            let parent = params["parentFolderId"]?.string ?? "0"
            if params["parentFolderId"] != nil, params["parentFolderId"]?.string == nil || !SaveShareWire.identifier(parent) {
                return invalid(id,.parentFolderId)
            }
            let expected = params["expectedAccountId"]?.string
            if params["expectedAccountId"] != nil && (expected == nil || !SaveShareWire.accountID(expected!)) { return invalid(id,.expectedAccountId) }
            let page = params["page"]?.int64 ?? 1, size = params["pageSize"]?.int64 ?? 100
            if params["page"] != nil && (params["page"]?.int64 == nil || !(1...100).contains(page)) { return invalid(id,.page) }
            if params["pageSize"] != nil && (params["pageSize"]?.int64 == nil || !(1...200).contains(size)) { return invalid(id,.pageSize) }
            op = .list(parent, expected, Int(page), Int(size))
        }
        guard lock.withLock({ if reads >= limits.maxReads { return false }; reads += 1; return true }) else {
            return SaveShareWire.error(.busy, requestId: id)
        }
        defer { lock.withLock { reads -= 1 } }
        let race = SaveShareRace(), watcher = UUID()
        let stopped = SaveShareWire.error(.entryDisabled, requestId: id)
        let timeout = SaveShareWire.failure(.init(.unknownCause, reason: .timeout), requestId: id)
        guard session.watch(watcher, { race.finish(stopped) }) else { return stopped }
        defer { session.unwatch(watcher) }
        let snapshot = holder.snapshot()
        let budget = op.isStatus ? limits.statusTimeout : isInspect ? limits.inspectTimeout : limits.listTimeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { receive in
                race.start(receive)
                let timer = Task {
                    do {
                        try await Task.sleep(for: .seconds(max(0,budget)))
                        let answer = try session.active {
                            do { return try self.holder.current(snapshot.generation) { timeout } }
                            catch { return SaveShareWire.error(op.isStatus ? .unknownCause : .notSignedIn, requestId: id) }
                        }
                        race.finish(answer)
                    } catch is CancellationError {} catch { race.finish(stopped) }
                }
                race.add(timer)
                let worker = Task {
                    guard !Task.isCancelled else { return }
                    let result = await perform(op, id: id, session: session, snapshot: snapshot)
                    race.finish(result)
                }
                race.add(worker)
            }
        } onCancel: { race.finish(stopped) }
    }

    /// Local and immediate: it needs no sign-in, no slot and no time limit.
    private func refreshCache(_ id: String, _ session: SaveShareSession) -> Data {
        do {
            let isSent = try session.active {
                try lock.withLock { try refreshes.take(limits.refreshRate, per: limits.refreshWindow, at: now()) }
                return refresh()
            }
            return SaveShareWire.success(SaveShareRefresh(dirCacheRefreshed: isSent, webdavRunning: running()), requestId: id, limit: limits.maxResponseBytes)
        } catch { return SaveShareWire.failure((error as? SaveShareFailure) ?? SaveShareFailure(.unknownCause), requestId: id) }
    }
    private func status(_ data: SaveShareStatusData, id: String) -> Data {
        let q = data.quota
        let result = SaveShareStatus(signedIn: data.signedIn, credentialUnavailable: data.unavailable ? true : nil, accountId: data.account,
                                     totalBytes: q?.total, usedBytes: q?.used, freeBytes: q.map { max(0,$0.total-$0.used) },
                                     webdavRunning: running(), appVersion: version())
        return SaveShareWire.success(result, requestId: id, limit: limits.maxResponseBytes)
    }

    private func perform(_ op: SaveShareOp, id: String, session: SaveShareSession, snapshot: SaveShareSnapshot) async -> Data {
        let g = snapshot.generation
        var charged = false
        func current<T>(_ f: () throws -> T) throws -> T {
            try Task.checkCancellation()
            return try session.active { try holder.current(g, f) }
        }
        func beforeCall() throws { try current { if !charged { try rate.take(); charged = true } } }
        let receive: @Sendable ([String]) -> Void = { [holder] headers in
            guard !Task.isCancelled else { return }
            _ = try? session.active { holder.merge(headers, generation: g) }
        }
        func identity(_ cookie: String) async throws -> String {
            if let account = snapshot.account { return account }
            try beforeCall()
            let account = try await provider.account(cookie: cookie, limit: limits.maxProviderBytes, receive: receive) {
                try current { () }
                return try SaveShareAccount.derive($0, at: self.salt)
            }
            try Task.checkCancellation()
            try session.active { try holder.store(account: account,generation: g) }
            return account
        }
        func identity(_ cookie: String, expected: String?) async throws -> String {
            let account = try await identity(cookie)
            if let expected, !expected.utf8.elementsEqual(account.utf8) { throw SaveShareFailure(.accountMismatch) }
            return account
        }
        func cache(_ s: SaveShareStatusData) throws -> Data {
            try Task.checkCancellation()
            try session.active { try holder.store(status:s, at:now(), for:snapshot) }
            let result = status(s,id:id)
            return try current { result }
        }
        do {
            let exists = try present(), isLocked = exists && snapshot.cookie == nil
            guard exists, let cookie = snapshot.cookie, !cookie.isEmpty else {
                if op.isStatus {
                    let result = status(.init(signedIn:isLocked, unavailable:isLocked),id:id)
                    return try current { result }
                }
                throw isLocked ? SaveShareFailure(.unknownCause,reason:.credentialUnavailable) : SaveShareFailure(.notSignedIn)
            }
            switch op {
            case .status:
                if let (when,value) = snapshot.cached, when.advanced(by:.seconds(limits.statusCache)) > now() {
                    let result = status(value,id:id)
                    return try current { result }
                }
                try beforeCall()
                let quota: SaveShareQuota
                do { quota = try await provider.quota(cookie: cookie, limit: limits.maxProviderBytes, receive:receive) }
                catch let e as SaveShareFailure where e.kind == .notSignedIn { return try cache(.init(signedIn:false)) }
                let account = try await identity(cookie)
                return try cache(.init(signedIn:true,account:account,quota:quota))
            case let .list(parent,expected,page,size):
                let account = try await identity(cookie, expected: expected)
                try beforeCall()
                let folders = try await provider.folders(parent:parent,page:page,size:size,account:account,cookie:cookie,limit:limits.maxProviderBytes,receive:receive)
                let result = SaveShareWire.success(folders,requestId:id,limit:limits.maxResponseBytes)
                return try current { result }
            case let .inspect(request):
                let account = try await identity(cookie, expected: request.expectedAccountId)
                try beforeCall()
                let grant = try await provider.grant(share: request.shareId, passcode: request.passcode, cookie: cookie,
                                                     limit: limits.maxProviderBytes, receive: receive)
                let tree = try await SaveShareWalk.run(root: "0", limits: limits) { folder, page in
                    try beforeCall()
                    return try await provider.listing(share: request.shareId, token: grant.token, folder: folder, page: page, cookie: cookie,
                                                      limit: limits.maxProviderBytes, receive: receive)
                }
                // Last, so that the free space is as recent as possible; that of `status` may be older.
                try beforeCall()
                let quota = try await provider.quota(cookie: cookie, limit: limits.maxProviderBytes, receive: receive)
                let inspection = SaveShareInspection(accountId: account, shareId: request.shareId, title: grant.title, tree: tree,
                                                     freeBytes: max(0, quota.total - quota.used), limits: limits)
                let result = SaveShareWire.success(inspection, requestId: id, limit: limits.maxResponseBytes)
                return try current { result }
            }
        } catch {
            do {
                return try current { SaveShareWire.failure((error as? SaveShareFailure) ?? SaveShareFailure(.unknownCause), requestId:id) }
            } catch is SaveShareCookieHolder.GenerationChanged {
                return SaveShareWire.error(op.isStatus ? .unknownCause : .notSignedIn,requestId:id)
            } catch { return SaveShareWire.error(.entryDisabled,requestId:id) }
        }
    }
}
