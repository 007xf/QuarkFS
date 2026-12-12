import Darwin
import Foundation

/// Tiny, owner-only JSON records shared with local players. Readers see the old
/// complete file or the new complete file; the temporary inode is private from creation.
enum PrivateStateFile {
    private static let limit = 16 * 1024
    private static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // A missing file or symlink has no usable contents. Permission, space and I/O
    // errors propagate: temporary unavailability must never rotate a working secret.
    static func read(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ELOOP { return nil }
            throw systemError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemError() }
        // A concurrently renamed old generation can already have no directory link.
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink <= 1 else {
            throw POSIXError(.EPERM)
        }
        guard info.st_size >= 0, info.st_size <= Int64(limit) else { throw POSIXError(.EFBIG) }
        if info.st_mode & 0o7777 != 0o600, fchmod(fd, 0o600) != 0 { throw systemError() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n == 0 { return data }
            if n < 0 {
                if errno == EINTR { continue }
                throw systemError()
            }
            guard data.count + n <= limit else { throw POSIXError(.EFBIG) }
            data.append(contentsOf: buffer.prefix(n))
        }
    }

    static func publish(_ data: Data, to url: URL) throws {
        guard data.count <= limit else { throw POSIXError(.EFBIG) }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".quarkfs-state-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        var published = false
        defer {
            close(fd)
            if !published { unlink(temporary.path) }
        }
        guard fchmod(fd, 0o600) == 0 else { throw systemError() }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw systemError()
                }
                guard n > 0 else { throw POSIXError(.EIO) }
                offset += n
            }
        }
        while fsync(fd) != 0 { if errno != EINTR { throw systemError() } }
        guard rename(temporary.path, url.path) == 0 else { throw systemError() }
        published = true
    }

    /// Only first creation or repair acquires the lock. Keep the empty lock inode
    /// so simultaneous processes always synchronize on the same object.
    static func withRepairLock<T>(for url: URL, _ work: () throws -> T) throws -> T {
        let anchor = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock")
        let fd = open(anchor.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw POSIXError(.EPERM)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno != EINTR && errno != EWOULDBLOCK { throw systemError() }
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            usleep(5_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try work()
    }
}
