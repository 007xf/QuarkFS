import Darwin
import Foundation
import QuarkFSCore

/// Each deadline and lifecycle case uses a short, independent, owner-only directory.
struct SaveShareR1Fixture {
    let root: URL
    let paths: SaveShareChannelPaths
    let holder: SaveShareCookieHolder
    let stub: SaveSocketStub
    let owner: SaveShareChannelOwner
    static let syntheticCookie = "R1SyntheticCookie=never-from-an-account"

    init(_ base: URL, _ name: String, limits: SaveShareLimits = .init(),
         appVersion: @escaping @Sendable () -> String = { "fixture" },
         provider: SaveShareProviderClient.Offline? = nil) throws {
        let root = base.appendingPathComponent(name, isDirectory: true)
        let app = AppPaths(baseDirectory: root), paths = SaveShareChannelPaths(app)
        try ssRequire(mkdir(root.path, 0o700) == 0 && mkdir(paths.runtime.path, 0o700) == 0, "isolated R1 directories")
        let stub = SaveSocketStub(), holder = SaveShareCookieHolder()
        let read: SaveShareProviderClient.Offline
        if let provider { read = provider } else { read = { try await stub.response($0) } }
        let files = SaveShareTestFiles(paths.support, limits)
        let processor = SaveShareProcessor(holder: holder, provider: .init(offline: read), saltFile: files.salt, journal: files.journal, records: files.records,
                                           credentialPresent: { true }, webDAVRunning: { false }, refreshWebDAV: { false }, appVersion: { "fixture" },
                                           limits: limits)
        self.root = root; self.paths = paths; self.stub = stub; self.holder = holder
        self.owner = try SaveShareChannelOwner(paths: app, processor: processor, appVersion: appVersion, limits: limits)
    }
    func start() throws -> String {
        try owner.prepareForLaunch(enabled: true)
        holder.install(Self.syntheticCookie)
        guard let v = try ssFile(paths.credential)["token"] as? String else { throw SaveChannelTestError("fixture credential absent") }
        return v
    }
    func peer() throws -> SaveSmokeSocket { try SaveSmokeSocket(paths.socket) }
}

func runSaveShareR1Transport(base: URL, groups: inout [String]) throws {
    var long = SaveShareLimits()
    long.idleTimeout = 8; long.frameTimeout = 8; long.writeTimeout = 8
    do {
        let f = try SaveShareR1Fixture(base, "r1quit", limits: long)
        defer { f.stub.release(); try? f.owner.stop(quitting: true) }
        let t = try f.start(), status = try ssRequest(t)
        let partial = try f.peer(), active = try f.peer()
        defer { partial.finish(); active.finish() }
        try ssRequire(try partial.round(status)["ok"] as? Bool == true, "T2 accepted frame peer")
        try partial.write(Data(ssFrame(status).prefix(5)))
        f.stub.hold()
        try active.write(ssFrame(try ssRequest(t, id: "held", op: "list_folders")))
        try ssRequire(ssUntil { f.stub.parked == 1 }, "T2 list reached the held fixture")
        try f.owner.stop(quitting: true)
        let deadline = DispatchTime.now() + .milliseconds(200)
        try ssRequire(partial.cleanEOF(by: deadline) && active.cleanEOF(by: deadline), "T2 both peers got EOF, no bytes, within 200 ms")
    }
    groups.append("T2 quit: half frame and held read receive immediate clean EOF")
    do {
        var limits = long; limits.idleTimeout = 1.5; limits.frameTimeout = 0.3
        let f = try SaveShareR1Fixture(base, "r1frame", limits: limits)
        defer { try? f.owner.stop(quitting: true) }
        let t = try f.start(), status = try ssRequest(t)
        // Warm any account/salt I/O before either short clock starts.
        do { let warm = try f.peer(); defer { warm.finish() }; _ = try warm.round(status) }
        let partial = try f.peer(), idle = try f.peer()
        defer { partial.finish(); idle.finish() }
        let deadline = DispatchTime.now() + .milliseconds(950)
        try partial.write(Data(ssFrame(status).prefix(5)))
        try ssRequire(partial.cleanEOF(by: deadline), "T3 incomplete frame expires before one second")
        try ssRequire(try idle.round(status)["ok"] as? Bool == true, "T3 parallel idle client remains usable")
    }
    do {
        var limits = long; limits.idleTimeout = 0.3; limits.frameTimeout = 1.2
        let f = try SaveShareR1Fixture(base, "r1idle", limits: limits)
        defer { f.stub.release(); try? f.owner.stop(quitting: true) }
        let t = try f.start(), status = try ssRequest(t), frame = ssFrame(status)
        let delayed = try f.peer()
        defer { delayed.finish() }
        // Reset this same accepted peer's idle clock before measuring; an unrelated
        // connection does not establish when this peer became ready.
        _ = try delayed.round(status)
        let t0 = DispatchTime.now().uptimeNanoseconds
        func at(_ ms: UInt64) {
            let end = t0 + ms * 1_000_000
            // Background macOS timer coalescing can otherwise delay a 200-ms sleep
            // beyond this test's 300-ms idle limit. Yield against a monotonic bound.
            while DispatchTime.now().uptimeNanoseconds < end { _ = sched_yield() }
        }
        at(200)
        let a = (DispatchTime.now().uptimeNanoseconds-t0)/1_000_000
        try ssRequire(a < 300, "T3 fixture missed first-byte deadline at \(a) ms")
        try delayed.write(Data(frame.prefix(5)))
        at(700)
        let b = (DispatchTime.now().uptimeNanoseconds-t0)/1_000_000
        try ssRequire(b < 1200, "T3 fixture missed final-byte deadline at \(b) ms")
        try delayed.write(Data(frame.dropFirst(5)))
        try ssRequire(try delayed.receive()["ok"] as? Bool == true, "T3 started frame uses frame, not idle, deadline")
        let unused = try f.peer(); defer { unused.finish() }
        try ssRequire(unused.cleanEOF(by: .now() + .milliseconds(950)), "T3 entirely idle peer expires")
        let active = try f.peer(); defer { active.finish() }
        f.stub.hold(); try active.write(ssFrame(try ssRequest(t, op: "list_folders")))
        try ssRequire(ssUntil { f.stub.parked == 1 }, "T3 list arrived before measuring active wait")
        usleep(450_000); f.stub.release()
        try ssRequire(try active.receive()["ok"] as? Bool == true, "T3 processing is exempt from the short idle deadline")
    }
    groups.append("T3 independent idle and frame clocks, running operation exempt")
    do {
        let f = try SaveShareR1Fixture(base, "r1off", limits: long)
        defer { try? f.owner.stop(quitting: true) }
        let t = try f.start(), status = try ssRequest(t, id: "switch"), frame = ssFrame(status)
        let partial = try f.peer(), idle = try f.peer()
        defer { partial.finish(); idle.finish() }
        _ = try partial.round(status)
        try partial.write(Data(frame.prefix(5)))
        // The response on the other peer also establishes that it is accepted and now idle.
        _ = try idle.round(status)
        try f.owner.stop(quitting: false)
        try ssRequire(idle.cleanEOF(by: .now() + .milliseconds(200)), "T4 idle peer closed immediately on disable")
        usleep(500_000); try partial.write(Data(frame.dropFirst(5)))
        let reply = try partial.receive()
        try ssRequire(ssKind(reply) == "entry_disabled" && reply["requestId"] as? String == "switch" && partial.isEOF(),
                      "T10 half frame completed after 500 ms in its stopped session")
    }
    groups.append("T4/T10 switch-off closes idle now and answers delayed frame")
    do {
        var limits = long; limits.maxResponseBytes = 128
        let f = try SaveShareR1Fixture(base, "r1cap", limits: limits)
        defer { try? f.owner.stop(quitting: true) }
        let t = try f.start(), peer = try f.peer(); defer { peer.finish() }
        let r = try peer.round(ssRequest(t, id: "cap_id"))
        try ssRequire(ssKind(r) == "unknown_cause" && r["requestId"] as? String == "cap_id", "response cap retains request ID")
    }
    do {
        var limits = long; limits.maxResponseBytes = 1
        let f = try SaveShareR1Fixture(base, "r2capid", limits: limits)
        defer { try? f.owner.stop(quitting: true) }
        let t = try f.start(), peer = try f.peer(); defer { peer.finish() }
        var duplicate = try ssRequest(t, id: "cap_id")
        try ssRequire(duplicate.popLast() == 0x7d, "fixture request ends with an object delimiter")
        duplicate.append(contentsOf: #","requestId":"cap_id"}"#.utf8)
        let r = try peer.round(duplicate)
        try ssRequire(r["ok"] as? Bool == false && ssKind(r) == "unknown_cause" && r["requestId"] as? String == "",
                      "bounded socket error never echoes an ambiguous request ID")
    }
    groups.append("bounded socket errors retain a unique request ID and omit an ambiguous one")
}
