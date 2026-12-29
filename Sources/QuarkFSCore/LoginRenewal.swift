import Foundation
import Security

/// Why the renewed login is not in the Keychain yet.
public enum LoginSaveIssue: Equatable, Sendable {
    case willRetry
    /// Nothing more happens by itself.
    case needsAttention
}

/// The login that the app works with, in the engine's obscured form. Quark renews
/// it while the engines and the save-share entry run; each of them only knows its
/// own renewals. They come together here, by name and time, and go into the
/// Keychain item in the background. Never log or print any of it.
@MainActor
public final class LoginRenewal {
    public enum Engine: Hashable, Sendable { case bridge, mount }

    public struct Timing: Sendable {
        public var retryDelay: Duration = .seconds(60)
        /// How long an account change or a quit waits for macOS to end a write.
        public var waitLimit: Duration = .seconds(2)
        public var logInterval: Duration = .seconds(60)
        public init() {}
    }

    /// What an engine's file said the last time: only what differs from it is a renewal.
    private struct Source {
        let config: URL, tail: EngineLogTail
        var stamp: RuntimeConfiguration.Stamp?, obscured: String
    }

    /// Items that others do not have yet, as `name=value; name=value`.
    public var changed: (String) -> Void = { _ in }
    public var saved: () -> Void = {}
    public var issueChanged: (LoginSaveIssue?) -> Void = { _ in }

    public private(set) var obscured: String?
    private var sources = [Engine: Source]()
    /// When the value of each name was made, in nanoseconds.
    private var accepted = [String: Int64]()
    /// An engine that is gone has said that the login, as it is here, has ended.
    private var hasEnded = false

    private let store: any CredentialStoring, timing: Timing
    /// Counts the accounts: what belongs to an earlier one is dropped.
    private var epoch = 0
    private var isDirty = false, isWriting = false, isPaused = false, isHeldBack = false, isBlocked = false, isRetryUsed = false
    /// The last chance came during a write: if that fails, there is one more.
    private var isLastTryDue = false
    private var retryTimer: Task<Void, Never>?
    private var lastLog: ContinuousClock.Instant?
    private var issue: LoginSaveIssue? { didSet { if issue != oldValue { issueChanged(issue) } } }

    public init(store: any CredentialStoring, timing: Timing = .init()) {
        self.store = store
        self.timing = timing
    }

    public var cookie: String? { obscured.flatMap { try? RcloneObscure.reveal($0) } }
    public var isLoginExpired: Bool { hasEnded || sources.values.contains { $0.tail.isLoginExpired } }
    public var isReadingSlowly: Bool { sources.values.contains { $0.tail.isReadingSlowly } }

    /// Takes over what the Keychain has.
    public func load(_ cookie: String) throws { obscured = try RcloneObscure.obscure(cookie) }

    // MARK: - Engines

    /// Writes the engine's configuration. Nothing may wait between this and the
    /// start of the process, or it would start with a login that is old by then.
    public func start(_ engine: Engine, config: URL, tail: EngineLogTail) throws {
        guard let obscured else { throw RcloneObscureError.invalidText }
        try RuntimeConfiguration.write(obscuredCookie: obscured, to: config)
        sources[engine] = Source(config: config, tail: tail, stamp: RuntimeConfiguration.stamp(of: config), obscured: obscured)
    }

    /// The engine has reached Quark with this login.
    public func works(_ engine: Engine) {
        if sources[engine]?.tail.isLoginExpired == false { hasEnded = false }
    }

    /// Cheap as long as the engine has not written its file again.
    public func poll(_ engine: Engine) {
        guard var source = sources[engine], !source.tail.isLoginExpired,
              RuntimeConfiguration.stamp(of: source.config) != source.stamp,
              // Between two renames of the engine there is no file. The next round finds it.
              let file = RuntimeConfiguration.read(source.config),
              let before = try? RcloneObscure.reveal(source.obscured), let cookie = try? RcloneObscure.reveal(file.obscuredCookie) else { return }
        let changes = SaveShareCookieMerge.changes(from: before, to: cookie)
        guard accept(changes, at: file.stamp.modified) else { return }
        // Quark does not renew what it has refused.
        if !changes.isEmpty { hasEnded = false }
        // Also if something newer was here already: it is not a renewal a second time.
        source.stamp = file.stamp
        source.obscured = file.obscuredCookie
        sources[engine] = source
    }

    /// The engine has ended, or did not start. Reads its last renewal at once,
    /// because the file is removed here.
    public func finish(_ engine: Engine) {
        guard let source = sources[engine] else { return }
        // Nobody reads the log any more, and it may say that the login has ended.
        _ = source.tail.readNewLines()
        // Not if a value of the refused login has been replaced here since.
        if source.tail.isLoginExpired, let cookie, let refused = try? RcloneObscure.reveal(source.obscured),
           SaveShareCookieMerge.changes(from: cookie, to: refused).isEmpty { hasEnded = true }
        RuntimeConfiguration.restore(at: source.config)
        poll(engine)
        sources[engine] = nil
        RuntimeConfiguration.remove(at: source.config)
        write(evenBeforeRetry: true)
    }

    // MARK: - Save share

    /// - Parameter held: the sign-in that the entry was given, for when no engine has needed it here yet.
    public func receive(_ headers: [String], at time: Int64, held: String) {
        let items = SaveShareCookieMerge.changes(from: "", to: SaveShareCookieMerge.merge("", headers: headers, now: Date()))
        guard !items.isEmpty else { return }
        if obscured == nil {
            guard !held.isEmpty, (try? load(held)) != nil else { return }
        }
        accept(items, at: time, tellAll: true)
    }

    /// False if nothing could be taken over; then nothing has changed here.
    @discardableResult
    private func accept(_ items: [SaveShareCookieMerge.Item], at time: Int64, tellAll: Bool = false) -> Bool {
        guard let cookie else { return false }
        let new = items.filter { time >= accepted[$0.name] ?? .min }
        let merged = SaveShareCookieMerge.setting(new, in: cookie)
        let changes = SaveShareCookieMerge.changes(from: cookie, to: merged)
        // A new start value of the cipher is no change.
        let value = changes.isEmpty ? obscured : try? RcloneObscure.obscure(merged)
        guard let value else { return false }
        for item in new { accepted[item.name] = time }
        if !changes.isEmpty {
            obscured = value
            isDirty = true
            if retryTimer == nil { isRetryUsed = false }
            write()
        }
        let names = Set(items.map(\.name))
        let told = tellAll ? SaveShareCookieMerge.changes(from: "", to: merged).filter { names.contains($0.name) } : changes
        if !told.isEmpty { changed(told.map(\.pair).joined(separator: "; ")) }
        return true
    }

    // MARK: - Keychain

    /// An account change writes the item itself: no background write may begin during it.
    public func pause() { isPaused = true }
    public func resume() {
        isPaused = false
        if isHeldBack { isHeldBack = false; write() }
    }

    /// Whether the write that has begun is over. One that macOS holds back, for
    /// example with a question to the user, cannot be ended; the caller has to give up.
    public func writeEnded() async -> Bool {
        let end = ContinuousClock.now + timing.waitLimit
        while isWriting, .now < end {
            // Not in the caller's task: a cancelled one would not sleep.
            await Task { try? await Task.sleep(for: .milliseconds(10)) }.value
        }
        return !isWriting
    }

    /// The last try before the app quits.
    public func settle() async {
        write(evenBeforeRetry: true)
        _ = await writeEnded()
    }

    /// After a sign-in or sign-out: nothing of the earlier account comes back.
    public func forget() {
        epoch += 1
        obscured = nil
        sources = [:]
        accepted = [:]
        cancelRetry()
        (isDirty, isPaused, isHeldBack, isBlocked, isRetryUsed, isLastTryDue, hasEnded) = (false, false, false, false, false, false, false)
        issue = nil
    }

    /// The user asks for it, so macOS may ask the user.
    public func retry() {
        guard !isWriting else { return }
        cancelRetry()
        (isBlocked, isRetryUsed) = (false, false)
        write()
    }

    private func cancelRetry() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func write(evenBeforeRetry: Bool = false) {
        guard isDirty, !isBlocked, let obscured, evenBeforeRetry || retryTimer == nil else { return }
        guard !isWriting else { isLastTryDue = isLastTryDue || evenBeforeRetry; return }
        guard !isPaused else { isHeldBack = true; return }
        isWriting = true
        let epoch = epoch, store = store
        // macOS can hold this call for as long as it asks the user. Not at a low
        // priority, because a sign-in or a quit may be waiting for it.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try store.updateExisting(try RcloneObscure.reveal(obscured)) }
            Task { @MainActor in self.ended(result, of: obscured, epoch) }
        }
    }

    private func ended(_ result: Result<Void, any Error>, of value: String, _ epoch: Int) {
        isWriting = false
        guard epoch == self.epoch else { return write() }
        let isLastTryDue = isLastTryDue
        self.isLastTryDue = false
        switch result {
        case .success:
            cancelRetry()
            (isDirty, isRetryUsed) = (value != obscured, false)
            issue = nil
            if lastLog.map({ $0.duration(to: .now) >= timing.logInterval }) ?? true {
                lastLog = .now
                saved()
            }
            write()
        case .failure(let error):
            if Self.isFinal(error) {
                cancelRetry()
                isBlocked = true
                issue = .needsAttention
            } else if retryTimer != nil {
                break
            } else if isRetryUsed {
                issue = .needsAttention
            } else {
                issue = .willRetry
                retryTimer = Task { [weak self, delay = timing.retryDelay] in
                    guard (try? await Task.sleep(for: delay)) != nil, let self, !Task.isCancelled else { return }
                    retryTimer = nil
                    isRetryUsed = true
                    write()
                }
            }
            if isLastTryDue { write(evenBeforeRetry: true) }
        }
    }

    /// The user or macOS has refused it, or the item is gone. Asking again by
    /// itself would only annoy, and a missing item means signed out.
    private static func isFinal(_ error: any Error) -> Bool {
        guard case CredentialStoreError.unexpectedStatus(let status) = error else { return false }
        return [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired,
                errSecNoAccessForItem, errSecItemNotFound].contains(status)
    }
}
