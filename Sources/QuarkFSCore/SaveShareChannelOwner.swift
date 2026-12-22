import Darwin
import Foundation
import Security

public struct SaveShareChannelPaths: Sendable {
    public let support, runtime, channel, credential, socket, salt, journal, records: URL
    public init(_ paths: AppPaths) {
        support = paths.supportDirectory
        runtime = paths.runtimeDirectory
        channel = runtime.appendingPathComponent("SaveShare-channel.json")
        credential = runtime.appendingPathComponent("SaveShare-credential.json")
        socket = runtime.appendingPathComponent("save.sock")
        salt = support.appendingPathComponent("SaveShare-Salt.json")
        journal = support.appendingPathComponent("SaveShare-Journal.json")
        records = support.appendingPathComponent("SaveShare-Records.jsonl")
    }
}

enum SaveSocketPOSIX {
    static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    static func flags(_ fd: Int32) throws {
        let ff = fcntl(fd, F_GETFL), df = fcntl(fd, F_GETFD)
        guard ff >= 0, df >= 0, fcntl(fd, F_SETFL, ff | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, df | FD_CLOEXEC) == 0 else { throw failure() }
    }
    static func configure(_ fd: Int32) throws {
        try flags(fd)
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0
            else { throw failure() }
    }
    static func bind(_ fd: Int32, path: String) throws {
        let bytes = Array(path.utf8CString)
        var address = sockaddr_un()
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = socklen_t((MemoryLayout<sockaddr_un>.size - MemoryLayout.size(ofValue: address.sun_path)) + bytes.count)
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { out in
            bytes.withUnsafeBytes { out.copyBytes(from: $0) }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard result == 0 else { throw failure() }
    }
}

/// The app must already hold its per-user instance lock and have prepared AppPaths.
/// Lifecycle calls serialize independently of clients and never wait for their I/O or provider calls.
public final class SaveShareChannelOwner: @unchecked Sendable {
    private let serial = DispatchQueue(label: "QuarkFS.SaveShare.lifecycle")
    private let io: SaveShareSocketLoop
    public let paths: SaveShareChannelPaths
    private let appVersion: @Sendable () -> String
    private let clearCredentials: @Sendable () -> Void
    private let identity: EngineProcessRecord
    private var running = false, prepared = false, ended = false

    public init(paths: AppPaths, processor: SaveShareProcessor,
                appVersion: @escaping @Sendable () -> String, limits: SaveShareLimits = .init()) throws {
        guard let record = EngineProcessRecord(runningProcess: getpid()) else { throw POSIXError(.ESRCH) }
        self.identity = record
        self.paths = SaveShareChannelPaths(paths)
        self.appVersion = appVersion
        self.clearCredentials = { processor.clearCredentialsOnDisable() }
        io = try SaveShareSocketLoop(limits: limits) { payload, session in
            await processor.respond(payload, session: session)
        }
    }

    private enum DirectoryUse { case liveChannel, recordOrCleanup }
    private func validateDirectories(_ use: DirectoryUse = .liveChannel) throws {
        for url in [paths.support, paths.runtime] {
            var s = stat()
            guard lstat(url.path, &s) == 0 else { throw SaveSocketPOSIX.failure() }
            guard s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid() else { throw POSIXError(.EPERM) }
            if use == .liveChannel && s.st_mode & 0o7777 != 0o700 { throw POSIXError(.EPERM) }
        }
    }
    // A diagnostic record contains no token. Never use this weaker check to start a session.
    private func publishStartFailureIfSafe(_ reason: String = "start_failed") {
        guard (try? validateDirectories(.recordOrCleanup)) != nil else { return }
        try? channel(false, reason: reason)
    }
    private func validateForLaunch(enabled: Bool) throws {
        do { try validateDirectories() }
        catch {
            if enabled { publishStartFailureIfSafe() }
            throw error
        }
    }
    private func info(_ path: URL) throws -> stat? {
        var s = stat()
        if lstat(path.path, &s) == 0 { return s }
        if errno == ENOENT { return nil }
        throw SaveSocketPOSIX.failure()
    }
    private func removeOwned(_ url: URL, type: mode_t) throws {
        guard let s = try info(url), s.st_uid == geteuid(), s.st_mode & S_IFMT == type,
              type != S_IFREG || s.st_nlink <= 1 else { return }
        guard unlink(url.path) == 0 || errno == ENOENT else { throw SaveSocketPOSIX.failure() }
    }
    private func cleanArtifacts() throws {
        try removeOwned(paths.socket, type: S_IFSOCK)
        try removeOwned(paths.credential, type: S_IFREG)
    }
    private func channel(_ enabled: Bool, reason: String? = nil) throws {
        let record = Channel(schemaVersion: 1, pid: identity.pid, startSeconds: identity.startSeconds,
                             startMicroseconds: identity.startMicroseconds, appVersion: appVersion(),
                             supportedProtocolVersions: [1], enabled: enabled, unavailableReason: reason,
                             socketName: enabled ? "save.sock" : nil,
                             credentialName: enabled ? "SaveShare-credential.json" : nil)
        // Recheck after the version callback, immediately before publishing.
        try validateDirectories(enabled || reason == "starting" ? .liveChannel : .recordOrCleanup)
        if let existing = try info(paths.channel) {
            guard existing.st_uid == geteuid(), existing.st_mode & S_IFMT == S_IFREG,
                  existing.st_nlink <= 1 else { throw POSIXError(.EPERM) }
        }
        try PrivateStateFile.publish(JSONEncoder().encode(record), to: paths.channel)
    }
    public func prepareForLaunch(enabled: Bool) throws {
        try serial.sync {
            guard !ended, !prepared else { return }
            try validateForLaunch(enabled: enabled)
            try cleanArtifacts()
            if enabled {
                try startLocked()
            } else {
                prepared = true; clearCredentials(); try channel(false)
            }
        }
    }
    public func start() throws {
        try serial.sync {
            guard !ended, !running else { return }
            if !prepared {
                try validateForLaunch(enabled: true)
                try cleanArtifacts()
            }
            try startLocked()
        }
    }
    private func startLocked() throws {
        try validateForLaunch(enabled: true)
        do { try channel(false, reason: "starting") }
        catch { publishStartFailureIfSafe(); throw error }
        try validateForLaunch(enabled: true)
        prepared = true
        var fd: Int32 = -1
        var reason = "start_failed"
        do {
            try removeOwned(paths.socket, type: S_IFSOCK)
            guard try info(paths.socket) == nil else { throw POSIXError(.EEXIST) }
            let path = paths.runtime.resolvingSymlinksInPath().appendingPathComponent("save.sock").path
            guard path.utf8.count <= 103 else {
                reason = "socket_path_too_long"
                throw POSIXError(.ENAMETOOLONG)
            }
            fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw SaveSocketPOSIX.failure() }
            try SaveSocketPOSIX.configure(fd)
            try SaveSocketPOSIX.bind(fd, path: path)
            guard chmod(path, 0o600) == 0 else { throw SaveSocketPOSIX.failure() }
            var bytes = [UInt8](repeating: 0, count: 32)
            let rc = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            guard rc == errSecSuccess else { throw POSIXError(.EIO) }
            let token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            try removeOwned(paths.credential, type: S_IFREG)
            guard try info(paths.credential) == nil else { throw POSIXError(.EEXIST) }
            let credential = Credential(schemaVersion: 1, pid: identity.pid, startSeconds: identity.startSeconds,
                                        startMicroseconds: identity.startMicroseconds, token: token)
            try PrivateStateFile.publish(JSONEncoder().encode(credential), to: paths.credential)
            guard listen(fd, 16) == 0 else { throw SaveSocketPOSIX.failure() }
            try channel(true)
            io.attach(fd: fd, session: SaveShareSession(token: token))
            fd = -1
            running = true
        } catch {
            if fd >= 0 { close(fd) }
            if (try? validateDirectories()) != nil {
                try? cleanArtifacts()
            }
            publishStartFailureIfSafe(reason)
            throw error
        }
    }

    public func stop(quitting: Bool) throws {
        try serial.sync {
            if ended { return }
            if quitting { ended = true }
            var firstError: Error?
            func withStopPaths(_ body: () throws -> Void) {
                do { try validateDirectories() }
                catch {
                    firstError = firstError ?? error
                    guard (try? validateDirectories(.recordOrCleanup)) != nil else { return }
                }
                do { try body() } catch { firstError = firstError ?? error }
            }
            withStopPaths {
                if quitting { try removeOwned(paths.channel, type: S_IFREG) } else { try channel(false) }
            }
            io.detach(quitting: quitting)
            clearCredentials()
            running = false
            withStopPaths { try cleanArtifacts() }
            if let firstError { throw firstError }
        }
    }
    deinit {
        // This is not an implicit app launch: don't create discovery for an unused instance.
        if prepared && !ended { try? stop(quitting: true) }
        io.finish()
    }
    private struct Channel: Encodable {
        let schemaVersion: Int, pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64
        let appVersion: String, supportedProtocolVersions: [Int], enabled: Bool
        let unavailableReason: String?, socketName: String?, credentialName: String?
    }
    private struct Credential: Encodable {
        let schemaVersion: Int, pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64, token: String
    }
}
