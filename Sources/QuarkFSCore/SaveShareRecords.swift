import Darwin
import Foundation

/// One line about one write. It names nothing that was saved.
package struct SaveShareRecord: Encodable {
    package enum Outcome: String, Encodable { case dispatched, notSent = "not_sent", succeeded, outcomeUnknown = "outcome_unknown" }
    private let timestamp: String, requestId: String?, idempotencyKey: String, op: SaveShareWriteOp, accountId: String
    private let shareIdHash: String?, destinationFolderId: String?, savedFileCount: Int?, totalSizeBytes: Int64?
    private let outcome: Outcome, reason: SaveShareReason?, dirCacheRefreshed: Bool?

    package init(time: Date, requestId: String?, ticket: SaveShareWriteTicket, shareIdHash: String? = nil, destinationFolderId: String? = nil,
                 savedFileCount: Int? = nil, totalSizeBytes: Int64? = nil, outcome: Outcome, reason: SaveShareReason? = nil, dirCacheRefreshed: Bool? = nil) {
        timestamp = time.formatted(.iso8601); self.requestId = requestId; idempotencyKey = ticket.key; op = ticket.op; accountId = ticket.account
        self.shareIdHash = shareIdHash; self.destinationFolderId = destinationFolderId; self.savedFileCount = savedFileCount
        self.totalSizeBytes = totalSizeBytes; self.outcome = outcome; self.reason = reason; self.dirCacheRefreshed = dirCacheRefreshed
    }
    /// What the run log says of it.
    fileprivate var event: SaveShareEntry.Event? {
        switch outcome {
        case .dispatched, .notSent: nil
        case .succeeded: op == .createFolder ? .createdFolder : .saved(files: savedFileCount)
        case .outcomeUnknown: .unclear(isFolder: op == .createFolder, isFromEarlierRun: reason == .alreadyExecutedBeforeRestart)
        }
    }
    package static func shareIdHash(_ share: String, salt: URL) throws -> String {
        String(try SaveShareAccount.mac("share-id-hash", share, at: salt).prefix(16))
    }
}

/// What the user can look up, and clear, about finished and unfinished writes.
/// It decides nothing: that is the journal's part.
package final class SaveShareRecords: @unchecked Sendable {
    private let file: URL, backup: URL, limits: SaveShareLimits, lock = NSLock()
    private let report: @Sendable (SaveShareEntry.Event) -> Void
    package init(file: URL, limits: SaveShareLimits = .init(), report: @escaping @Sendable (SaveShareEntry.Event) -> Void = { _ in }) {
        self.file = file; self.limits = limits; self.report = report
        backup = file.deletingPathExtension().appendingPathExtension("1").appendingPathExtension(file.pathExtension)
    }

    package func append(_ record: SaveShareRecord) throws {
        // The run log says it even if the file cannot.
        if let event = record.event { report(event) }
        let line = try JSONEncoder().encode(record) + [10]
        try lock.withLock {
            var (fd, size) = try open()
            defer { close(fd) }
            if size > 0, size + Int64(line.count) > Int64(limits.recordBytes) {
                guard rename(file.path, backup.path) == 0 else { throw SaveSocketPOSIX.failure() }
                let next = try open()
                close(fd); (fd, size) = next
            }
            do { try Self.write(line, to: fd) } catch { ftruncate(fd, size); throw error }
        }
    }
    package func clear() throws {
        try lock.withLock {
            for url in [file, backup] where unlink(url.path) != 0 && errno != ENOENT { throw SaveSocketPOSIX.failure() }
        }
    }

    /// Only a file of its own is written to and made private.
    private func open() throws -> (Int32, Int64) {
        let fd = Darwin.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SaveSocketPOSIX.failure() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink <= 1,
              info.st_mode & 0o7777 == 0o600 || fchmod(fd, 0o600) == 0 else { close(fd); throw POSIXError(.EPERM) }
        return (fd, info.st_size)
    }
    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw SaveSocketPOSIX.failure() }
                offset += count
            }
        }
    }
}
