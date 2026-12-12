import Darwin
import Foundation

/// Identifies an engine this app started. macOS does not stop child processes
/// when their parent crashes or is force-quit, so the next launch uses the
/// record to stop a leftover engine that still serves the drive and holds the
/// port. A process ID alone could have been reused; the start time cannot.
public struct EngineProcessRecord: Codable, Equatable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64
    public let cacheProfile: CacheProfile?

    /// Discovery hints only, never proof of listener ownership or service readiness.
    public let listenerPort: Int?
    public let version: String?
    /// Advice for one player's active file reads, not a measured upstream capacity.
    /// An absent or unrecognized hint must never authorize additional streams.
    public let maxConcurrentStreams: Int?

    public init?(runningProcess pid: Int32, cacheProfile: CacheProfile? = nil,
                 listenerPort: Int? = nil, version: String? = nil) {
        guard let info = Self.bsdInfo(pid) else { return nil }
        self.pid = pid
        startSeconds = info.pbi_start_tvsec
        startMicroseconds = info.pbi_start_tvusec
        self.cacheProfile = cacheProfile
        self.listenerPort = listenerPort
        self.version = version
        maxConcurrentStreams = listenerPort.map { (1024...65535).contains($0) } == true ? 1 : nil
    }

    private enum CodingKeys: String, CodingKey {
        case pid, startSeconds, startMicroseconds, cacheProfile, listenerPort, version, maxConcurrentStreams
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        startSeconds = try c.decode(UInt64.self, forKey: .startSeconds)
        startMicroseconds = try c.decode(UInt64.self, forKey: .startMicroseconds)
        cacheProfile = try c.decodeIfPresent(CacheProfile.self, forKey: .cacheProfile)
        // A future/unknown display or scheduling hint cannot invalidate the process
        // identity required for orphan recovery. None of these fields grant trust.
        listenerPort = (try? c.decode(Int.self, forKey: .listenerPort)).flatMap {
            (1024...65535).contains($0) ? $0 : nil
        }
        version = try? c.decode(String.self, forKey: .version)
        maxConcurrentStreams = listenerPort != nil && (try? c.decode(Int.self, forKey: .maxConcurrentStreams)) == 1 ? 1 : nil
    }

    public func save(to url: URL) throws {
        try PrivateStateFile.publish(JSONEncoder().encode(self), to: url)
    }

    public static func load(from url: URL) -> EngineProcessRecord? {
        guard let data = try? PrivateStateFile.read(url) else { return nil }
        return try? JSONDecoder().decode(EngineProcessRecord.self, from: data)
    }

    /// A record is one file. Never recursively remove an unexpected directory.
    public static func remove(at url: URL) { _ = unlink(url.path) }

    /// Stops the recorded engine only when it is still the recorded process,
    /// its app is gone (launchd adopted it) and its arguments contain
    /// `requiredArgument`, such as this app's runtime config path. Returns true
    /// when a leftover engine was stopped. An engine still owned by a running
    /// app is never touched.
    public static func stopOrphan(recordAt url: URL, requiredArgument: String) async -> Bool {
        let result = await load(from: url)?.stopIfOrphan(requiredArgument: requiredArgument) ?? .inactive
        if result != .stillRunning { remove(at: url) }
        return result == .stopped
    }

    public enum OrphanStopResult: Equatable, Sendable {
        case inactive, stopped, stillRunning
    }

    /// Leaves the record in place so app recovery can finish cleanup after
    /// the engine has exited, including across another interrupted recovery.
    public func stopIfOrphan(requiredArgument: String) async -> OrphanStopResult {
        // Once cleanup begins, cancellation must not collapse the timed TERM grace
        // period into a tight loop that immediately sends KILL.
        await Task.detached { await self.stopOrphanToCompletion(requiredArgument: requiredArgument) }.value
    }

    private func stopOrphanToCompletion(requiredArgument: String) async -> OrphanStopResult {
        guard let info = Self.bsdInfo(pid), matches(info), info.pbi_status != UInt32(SZOMB) else {
            return .inactive
        }
        guard info.pbi_ppid == 1 else { return .stillRunning }
        guard let arguments = Self.arguments(of: pid) else { return isAlive ? .stillRunning : .inactive }
        guard arguments.contains(requiredArgument) else { return .inactive }
        kill(pid, SIGTERM)
        for attempt in 0..<80 {
            if !isAlive { return .stopped }
            if attempt == 60 { kill(pid, SIGKILL) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isAlive ? .stillRunning : .stopped
    }

    /// Inspect only this recorded process, not the system's process list. A bound port,
    /// an unrelated listener or a child that has not finished starting is not readiness.
    /// The WebDAV service is configured to bind exactly IPv4 127.0.0.1, never a wildcard.
    public func ownsLoopbackListener(port: Int) -> Bool {
        guard (1024...65535).contains(port), isAlive else { return false }
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard needed > 0, needed <= 8 * 1024 * 1024 else { return false }
        var descriptors = Array(repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let used = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard used > 0, Int(used) % stride == 0, Int(used) / stride <= descriptors.count else { return false }
        for fd in descriptors.prefix(Int(used) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { continue }
            let info = socket.psi
            guard info.soi_family == AF_INET, info.soi_kind == SOCKINFO_TCP,
                  info.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let endpoint = info.soi_proto.pri_tcp.tcpsi_ini
            if UInt16(truncatingIfNeeded: endpoint.insi_lport) == UInt16(port).bigEndian,
               endpoint.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") {
                return isAlive
            }
        }
        return false
    }

    var isAlive: Bool {
        guard let info = Self.bsdInfo(pid), matches(info) else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }

    func matches(_ info: proc_bsdinfo) -> Bool {
        info.pbi_start_tvsec == startSeconds && info.pbi_start_tvusec == startMicroseconds
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    /// The process's arguments, readable only for the current user's processes.
    static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        // Skip the executable path and its padding.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < Int(count), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }
}
