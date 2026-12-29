import Foundation

/// The save-share entry as the app uses it: one for the life of the process,
/// opened and closed by the switch. It gets the sign-in from the app and never
/// looks into the Keychain by itself.
public final class SaveShareEntry: Sendable {
    /// What the run log may say about a write. It names nothing.
    public enum Event: Sendable, Equatable {
        /// Without a number nobody knows which files are new.
        case saved(files: Int?), createdFolder
        case unclear(isFolder: Bool, isFromEarlierRun: Bool)
    }
    /// Why nothing is saved for now, although the entry is open.
    public enum Pause: Sendable, Equatable { case until(Date), untilRestart }

    private let holder: SaveShareCookieHolder, engine = ReadyEngine()
    private let records: SaveShareRecords, journal: SaveShareJournal, owner: SaveShareChannelOwner

    /// Reads files, and writes some after an interrupted run: not for the main thread.
    /// - Parameters:
    ///   - session: a parameter for tests only.
    ///   - credentialPresent: asked for each request, so it must not make macOS ask the user.
    ///   - report: called on any thread.
    ///   - renewed: called on any thread with the `Set-Cookie` headers of an answer, the
    ///     time in nanoseconds since 1970, and the number that `held` takes. Never log the headers.
    public init(paths: AppPaths, appVersion: String, session: URLSessionConfiguration = .ephemeral,
                credentialPresent: @escaping @Sendable () throws -> Bool, report: @escaping @Sendable (Event) -> Void,
                renewed: @escaping @Sendable (_ headers: [String], _ time: Int64, _ generation: UInt64) -> Void = { _, _, _ in }) throws {
        holder = SaveShareCookieHolder(renewed: renewed)
        let files = SaveShareChannelPaths(paths), engine = engine
        records = SaveShareRecords(file: files.records, report: report)
        journal = SaveShareJournal(file: files.journal, records: records)
        let processor = SaveShareProcessor(holder: holder, provider: SaveShareProviderClient(configuration: session), saltFile: files.salt,
                                           journal: journal, records: records, credentialPresent: credentialPresent,
                                           webDAVRunning: { engine.isRunning }, refreshWebDAV: { engine.refresh() }, appVersion: { appVersion })
        owner = try SaveShareChannelOwner(paths: paths, processor: processor, appVersion: { appVersion })
    }

    /// Tells players that the entry is off, and removes what a crash left.
    public func launchClosed() throws { try owner.prepareForLaunch(enabled: false) }
    public func open() throws { try owner.start() }
    /// Also forgets the sign-in, even if it throws.
    public func close() throws { try owner.stop(quitting: false) }
    /// For good: it cannot be opened again.
    public func quit() throws { try owner.stop(quitting: true) }

    public func install(_ cookie: String) { holder.install(cookie) }
    public func forgetCookie() { holder.clear() }
    /// The sign-in that was installed when the report was made; nil if it is gone.
    public func held(_ generation: UInt64) -> String? { holder.held(generation) }
    /// Takes over renewed items of the same sign-in.
    public func renew(_ pairs: String) { holder.renew(pairs) }
    /// The WebDAV engine, once it answers: before that, the signal that
    /// refreshes its directories would end it. When it stops, that shows by itself.
    public func use(_ record: EngineProcessRecord) { engine.set(record) }

    /// Fixed at the launch; it only ends.
    public var pause: Pause? { journal.pause }
    /// The records only. What prevents saving twice stays.
    public func clearRecords() throws { try records.clear() }

    private final class ReadyEngine: @unchecked Sendable {
        private let lock = NSLock()
        private var record: EngineProcessRecord?
        func set(_ record: EngineProcessRecord) { lock.withLock { self.record = record } }
        private var current: EngineProcessRecord? { lock.withLock { record } }
        var isRunning: Bool { current?.isAlive == true }
        func refresh() -> Bool { current.map(SaveShareDirectoryRefresh.send) ?? false }
    }
}
