import Darwin
import Foundation
import QuarkFSCore

func runSaveShareSocketChecks() throws {
    let fm = FileManager.default
    // Darwin's ordinary per-user temp directory can itself exceed the Unix socket path limit.
    let base = URL(fileURLWithPath: "/tmp/qss-" + String(UUID().uuidString.prefix(15)), isDirectory: true)
    try ssRequire(mkdir(base.path, 0o700) == 0, "private temporary root")
    defer { try? fm.removeItem(at: base) }
    let ap = AppPaths(baseDirectory: base), paths = SaveShareChannelPaths(ap)
    try ssRequire(mkdir(paths.runtime.path, 0o700) == 0, "private runtime directory")
    let mock = SaveSocketStub(), holder = SaveShareCookieHolder()
    var limits = SaveShareLimits()
    // Multi-client setup, fsync, and restart must not consume a deliberately short frame deadline.
    // Independent fixtures below exercise the short idle/frame limits.
    limits.idleTimeout = 8; limits.frameTimeout = 8; limits.writeTimeout = 0.30
    limits.readRate = 2000
    let fixed = limits
    func makeOwner(_ app: AppPaths = ap) throws -> SaveShareChannelOwner {
        let files = SaveShareTestFiles(SaveShareChannelPaths(app).support, fixed)
        let processor = SaveShareProcessor(holder: holder, provider: SaveShareProviderClient(offline: { try await mock.response($0) }),
                                           saltFile: files.salt, journal: files.journal, records: files.records, credentialPresent: { true },
                                           webDAVRunning: { false }, refreshWebDAV: { false }, appVersion: { mock.version() }, limits: fixed)
        return try SaveShareChannelOwner(paths: app, processor: processor, appVersion: { "fixture" }, limits: fixed)
    }
    func token() throws -> String {
        guard let secret = try ssFile(paths.credential)["token"] as? String else { throw SaveChannelTestError("missing fixture credential") }
        return secret
    }
    func mode(_ file: URL) -> mode_t? {
        var s = stat()
        guard lstat(file.path, &s) == 0 else { return nil }
        return s.st_mode
    }
    func clean() -> Bool { mode(paths.socket) == nil && mode(paths.credential) == nil }
    func fds() -> Int { (try? fm.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
    func round(_ data: Data) throws -> [String: Any] {
        let peer = try SaveSmokeSocket(paths.socket)
        defer { peer.finish() }
        return try peer.round(data)
    }
    var groups: [String] = []
    let stale = try SaveSmokeSocket(paths.socket, bindOnly: true)
    stale.finish()
    try Data("old-fixture".utf8).write(to: paths.credential)
    let owner = try makeOwner()
    defer { mock.release(); try? owner.stop(quitting: true) }
    try owner.prepareForLaunch(enabled: false)
    let off = try ssFile(paths.channel)
    try ssRequire(clean() && off["enabled"] as? Bool == false && off["unavailableReason"] == nil && off["credentialName"] == nil && off["socketName"] == nil, "launch cleanup off")
    try owner.start()
    holder.install("private-fixture-cookie=v")
    let first = try token(), on = try ssFile(paths.channel), credential = try ssFile(paths.credential)
    try ssRequire(mode(base).map { $0 & 0o777 } == 0o700 && mode(paths.runtime).map { $0 & 0o777 } == 0o700 &&
                  mode(paths.channel).map { $0 & 0o777 } == 0o600 && mode(paths.credential).map { $0 & 0o777 } == 0o600 &&
                  mode(paths.socket).map { $0 & (S_IFMT | 0o777) } == (S_IFSOCK | 0o600), "runtime and file modes")
    let rec = EngineProcessRecord(runningProcess: getpid())
    try ssRequire(on["enabled"] as? Bool == true && on["socketName"] as? String == "save.sock" &&
                  on["credentialName"] as? String == "SaveShare-credential.json" && on["supportedProtocolVersions"] as? [Int] == [1] &&
                  on["pid"] as? Int32 == getpid() && (on["startSeconds"] as? NSNumber)?.uint64Value == rec?.startSeconds &&
                  (credential["startMicroseconds"] as? NSNumber)?.uint64Value == rec?.startMicroseconds &&
                  first.count == 43 && first.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" },
                  "ready discovery and credential identity")
    try owner.start()
    try ssRequire(try token() == first, "double start keeps token")
    groups.append("discovery, permissions, stale cleanup, idempotent start")
    let status = try ssRequest(first), folder = try ssRequest(first, id: "f", op: "list_folders")
    do {
        let peer = try SaveSmokeSocket(paths.socket); defer { peer.finish() }
        let a = try peer.round(status, chunk: 1), b = try peer.round(folder, chunk: 1)
        try ssRequire(a["ok"] as? Bool == true && (a["result"] as? [String: Any])?["signedIn"] as? Bool == true, "status round trip")
        let entries = (b["result"] as? [String: Any])?["folders"] as? [[String: Any]]
        try ssRequire(b["requestId"] as? String == "f" && entries?.first?["name"] as? String == "电影", "list round trip")
        for data in [Data([255,254]), Data("{".utf8)] {
            try ssRequire(ssKind(try peer.round(data)) == "invalid_request", "bad UTF-8 or JSON")
        }
        let changedEnd = String(first.dropLast()) + (first.last == "A" ? "B" : "A")
        for invalid in ["wrong", changedEnd, String(first.dropLast()), first + "A"] {
            try ssRequire(ssKind(try peer.round(ssRequest(invalid))) == "unauthorized", "T7 incorrect token refused")
        }
        try ssRequire(ssKind(try peer.round(ssRequest(first, version: 7))) == "version_not_supported", "wrong version")
    }
    groups.append("two operations, reusable connection, split frame, validation")
    for invalid: UInt32 in [0,65_537] {
        let peer = try SaveSmokeSocket(paths.socket)
        var n = invalid.bigEndian
        try peer.write(withUnsafeBytes(of: &n) { Data($0) })
        let reply = try peer.receive()
        try ssRequire(ssKind(reply) == "invalid_request" && reply["requestId"] as? String == "" && peer.isEOF(), "invalid frame half-close")
        peer.finish()
    }
    groups.append("frame size")
    do {
        let four = try (0..<4).map { _ in try SaveSmokeSocket(paths.socket) }
        defer { for p in four { p.finish() } }
        for p in four { try ssRequire(try p.round(status)["ok"] as? Bool == true, "valid client slot") }
        let fifth = try SaveSmokeSocket(paths.socket)
        let e = try fifth.receive()
        try ssRequire(ssKind(e) == "busy" && e["requestId"] as? String == "" && fifth.isEOF(), "fifth connection")
        fifth.finish()
        // A local close alone doesn't prove the server has received EOF; retire each established slot.
        for p in four {
            try ssRequire(shutdown(p.fd, SHUT_WR) == 0 && p.isEOF(), "server retired each of the four previously occupied slots")
            p.finish()
        }
    }
    groups.append("four connection slots")
    do {
        mock.hold(); defer { mock.release() }
        let a = try SaveSmokeSocket(paths.socket), b = try SaveSmokeSocket(paths.socket)
        defer { a.finish(); b.finish() }
        try a.write(ssFrame(folder)); try b.write(ssFrame(folder))
        try ssRequire(ssUntil { mock.parked == 2 }, "two pending fixture reads (arrived: \(mock.parked))")
        let third = try round(status)
        try ssRequire(ssKind(third) == "busy" && third["requestId"] as? String == "s", "third read not queued")
        mock.release()
        try ssRequire(try a.receive()["ok"] as? Bool == true, "first executing client completed")
        try ssRequire(try b.receive()["ok"] as? Bool == true, "second executing client survived idle timeout")
    }
    groups.append("read slots")
    try runSaveShareR1Transport(base: base, groups: &groups)
    // Prime low-level frameworks before taking the baseline, then verify real round trips, not just connect().
    _ = try round(status)
    usleep(100_000)
    let before = fds()
    for n in 0..<200 {
        let peer = try SaveSmokeSocket(paths.socket)
        switch n % 5 {
        case 0: break
        case 1: try peer.write(Data([0,0]))
        case 2: try peer.write(Data([0,0,0,12,123]))
        case 3: try peer.write(ssFrame(status))
        default: try ssRequire(try peer.round(status)["ok"] as? Bool == true, "descriptor churn round trip")
        }
        peer.finish()
        // Encountered busy replies are a legitimate limit, not a leak; keep this workload sequential.
        if n % 5 != 4 { usleep(1_500) }
    }
    try ssRequire(before > 0 && ssUntil { fds() == before }, "descriptor count after 200 clients")
    groups.append("200 connect/close and no leaked descriptors")
    do {
        let slow = try SaveSmokeSocket(paths.socket)
        var receiveBuffer: Int32 = 1024
        _ = setsockopt(slow.fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, 4)
        let seen = mock.largeCount
        mock.big(true); try slow.write(ssFrame(status))
        try ssRequire(ssUntil { mock.largeCount > seen }, "non-reader fixture reached large answer")
        mock.big(false)
        try ssRequire(try round(status)["ok"] as? Bool == true, "non-reader must not block another client")
        usleep(400_000)
        // Drain only the prefix already queued in the kernel; it must end before a full frame is available.
        var buffer = [UInt8](repeating: 0, count: 16_384), total = 0
        while true {
            let n = Darwin.read(slow.fd, &buffer, buffer.count)
            if n > 0 { total += n; continue }
            if n < 0 && errno == EINTR { continue }
            try ssRequire(n == 0 || errno == ECONNRESET, "slow writer deadline")
            break
        }
        try ssRequire(total < 1_500_000, "non-reader should not have buffered the entire response")
        slow.finish()
    }
    groups.append("non-reader, bounded response write, fair accept")
    do {
        let partial = try SaveSmokeSocket(paths.socket), active = try SaveSmokeSocket(paths.socket)
        let silent = try SaveSmokeSocket(paths.socket)
        let nonreader = try SaveSmokeSocket(paths.socket)
        defer { partial.finish(); active.finish(); silent.finish(); nonreader.finish(); mock.big(false); mock.release() }
        let frame = ssFrame(status)
        try partial.write(Data(frame.prefix(5))); mock.hold(); try active.write(ssFrame(folder))
        try ssRequire(ssUntil { mock.parked == 1 }, "partial + active before switch off")
        let beforeLarge = mock.largeCount
        mock.big(true); try nonreader.write(ssFrame(status))
        try ssRequire(ssUntil { mock.largeCount > beforeLarge }, "non-reader queued before switch-off")
        mock.big(false)
        let when = ContinuousClock.now
        try owner.stop(quitting: false)
        try ssRequire(when.duration(to: .now) < .seconds(1) && clean(), "switch off never waits for clients")
        try ssRequire(try ssFile(paths.channel)["enabled"] as? Bool == false, "switch off record")
        try owner.start()
        let replacement = try token()
        try ssRequire(replacement != first, "toggle rotates token")
        try partial.write(Data(frame.dropFirst(5)))
        let p = try partial.receive(), a = try active.receive()
        try ssRequire(ssKind(p) == "entry_disabled" && p["requestId"] as? String == "s", "old partial session")
        try ssRequire(ssKind(a) == "entry_disabled" && a["requestId"] as? String == "f", "old executing session")
        try ssRequire(partial.isEOF() && active.isEOF() && silent.isEOF(), "disabled session closed")
        let fresh = try round(ssRequest(replacement)), freshResult = fresh["result"] as? [String: Any]
        try ssRequire(freshResult?["credentialUnavailable"] as? Bool == true && freshResult?["accountId"] == nil, "switch-off drops cookie and cached identity")
        mock.release()
    }
    groups.append("stop + immediate restart preserves old session state")
    do {
        let p = try SaveSmokeSocket(paths.socket), q = try SaveSmokeSocket(paths.socket)
        defer { p.finish(); q.finish(); mock.big(false) }
        let seen = mock.largeCount
        mock.big(true); try q.write(ssFrame(ssRequest(token())))
        try p.write(Data([0,0]))
        try ssRequire(ssUntil { mock.largeCount > seen }, "quit while a large answer is pending")
        let when = ContinuousClock.now
        try owner.stop(quitting: true)
        try ssRequire(when.duration(to: .now) < .seconds(1) && clean() && mode(paths.channel) == nil && p.isEOF(), "quit closes pending clients")
        try owner.start(); try owner.stop(quitting: false)
        try ssRequire(mode(paths.channel) == nil, "quit is terminal for owner")
    }
    groups.append("quit closes pending clients and cannot republish")
    do {
        let standby = try makeOwner(); try standby.prepareForLaunch(enabled: false); try standby.stop(quitting: true)
        try ssRequire(clean() && mode(paths.channel) == nil, "quit when never started")
        let stopped = try makeOwner(); try stopped.prepareForLaunch(enabled: true)
        try stopped.stop(quitting: false); try stopped.stop(quitting: false); try stopped.stop(quitting: true)
        try ssRequire(clean() && mode(paths.channel) == nil, "quit after repeated off")
    }
    groups.append("clean quit from disabled and stopped states")
    do {
        try Data("owner-file".utf8).write(to: paths.socket)
        let failed = try makeOwner()
        var refused = false
        do { try failed.prepareForLaunch(enabled: true) } catch { refused = true }
        try ssRequire(refused && (try? ssFile(paths.channel)["unavailableReason"] as? String) == "start_failed", "socket collision record")
        try failed.stop(quitting: false)
        try ssRequire(try Data(contentsOf: paths.socket) == Data("owner-file".utf8), "foreign regular file retained")
        try failed.stop(quitting: true)
        try ssRequire(mode(paths.channel) == nil && mode(paths.socket) != nil, "clean quit after failure")
        try fm.removeItem(at: paths.socket)
        try ssRequire(mkdir(paths.credential.path, 0o700) == 0, "credential collision fixture")
        let afterBind = try makeOwner()
        refused = false
        do { try afterBind.prepareForLaunch(enabled: true) } catch { refused = true }
        try ssRequire(refused && mode(paths.socket) == nil && mode(paths.credential).map { $0 & S_IFMT } == S_IFDIR &&
                      (try? ssFile(paths.channel)["unavailableReason"] as? String) == "start_failed", "post-bind cleanup preserves foreign credential")
        try afterBind.stop(quitting: true); try fm.removeItem(at: paths.credential)
    }
    groups.append("failure before/after bind retains foreign entries")
    do {
        let long = base.appendingPathComponent(String(repeating: "q", count: 98))
        let foreign = AppPaths(baseDirectory: long), longPaths = SaveShareChannelPaths(foreign)
        try ssRequire(mkdir(long.path, 0o700) == 0 && mkdir(longPaths.runtime.path, 0o700) == 0, "long path fixture")
        let longOwner = try makeOwner(foreign)
        var refused = false
        do { try longOwner.prepareForLaunch(enabled: true) } catch { refused = true }
        try ssRequire(refused && (try? ssFile(longPaths.channel)["unavailableReason"] as? String) == "socket_path_too_long" &&
                      mode(longPaths.socket) == nil && mode(longPaths.credential) == nil, "no alternate transport on long path")
        try longOwner.stop(quitting: true)
    }
    groups.append("long path fails closed")
    do {
        let racing = try makeOwner()
        try racing.prepareForLaunch(enabled: false)
        final class Faults: @unchecked Sendable {
            let lock = NSLock(); var count = 0
            func mark() { lock.withLock { count += 1 } }
        }
        let faults = Faults()
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            do { if i.isMultiple(of: 2) { try racing.start() } else { try racing.stop(quitting: false) } }
            catch { faults.mark() }
        }
        try racing.stop(quitting: false)
        try ssRequire(faults.count == 0 && clean() && (try? ssFile(paths.channel)["enabled"] as? Bool) == false, "serialized start/stop")
        try racing.stop(quitting: true)
    }
    groups.append("concurrent lifecycle")
    try runSaveShareR1Lifecycle(base: base, groups: &groups)
    try runSaveShareR1Redaction(base: base, groups: &groups)
    try runSaveShareSignalCheck()
    groups.append("PID identity and owned child SIGHUP")
    let settings = AppSettings(mountPath: base.appendingPathComponent("Mount").path)
    for args in [MountPlanBuilder.make(settings: settings, paths: ap).arguments, InfusePlanBuilder.make(settings: settings, paths: ap)] {
        try ssRequire(!args.contains { $0 == "--rc" || $0.hasPrefix("--rc=") }, "engine plan must not enable an RC server")
    }
    groups.append("both engine plans keep RC disabled")
    print("PASS: \(groups.count) save-share socket/lifecycle/signal scenario groups (including 200 peer lifetimes)")
}

private func runSaveShareSignalCheck() throws {
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    // The child installs its own handler and explicitly announces readiness before either signal test.
    child.arguments = ["-I", "-B", "-c", "import os,signal; signal.signal(signal.SIGHUP,lambda *_:os.write(1,b'H')); os.write(1,b'R'); os.read(0,1)"]
    child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
    try child.run()
    defer {
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.terminate() }
        child.waitUntilExit()
    }
    func next(_ byte: UInt8, within milliseconds: Int32, phase: String) throws {
        var p = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        try ssRequire(poll(&p, 1, milliseconds) == 1 && (try? output.fileHandleForReading.read(upToCount: 1)) == Data([byte]), phase)
    }
    // Python startup, unlike signal delivery to an already-ready child, can stall on a busy build host.
    try next(82, within: 10_000, phase: "signal child startup handshake")
    guard let record = EngineProcessRecord(runningProcess: child.processIdentifier) else { throw SaveChannelTestError("missing child start record") }
    let wrong = try JSONSerialization.data(withJSONObject: ["pid": record.pid, "startSeconds": record.startSeconds+1, "startMicroseconds": record.startMicroseconds])
    let stale = try JSONDecoder().decode(EngineProcessRecord.self, from: wrong)
    try ssRequire(!SaveShareDirectoryRefresh.send(to: stale), "reject wrong process start time")
    try ssRequire(SaveShareDirectoryRefresh.send(to: record), "signal owned ready child")
    try next(72, within: 1_400, phase: "signal child delivery handshake")
}
