import Darwin
import Foundation
import QuarkFSCore

private func r1Stat(_ u: URL) -> stat? {
    var s = stat()
    return lstat(u.path, &s) == 0 ? s : nil
}
private func modeRefused(_ why: String, _ work: () throws -> Void) throws {
    do { try work() } catch let e as POSIXError {
        try ssRequire(e.code == .EPERM, why + ": original directory error"); return
    }
    throw SaveChannelTestError(why + ": operation unexpectedly succeeded")
}
private func startFailed(_ p: SaveShareChannelPaths) throws -> Bool {
    let record = try ssFile(p.channel)
    return record["enabled"] as? Bool == false && record["unavailableReason"] as? String == "start_failed"
        && record["credentialName"] == nil && record["socketName"] == nil
}

func runSaveShareR1Lifecycle(base: URL, groups: inout [String]) throws {
    do {
        let f = try SaveShareR1Fixture(base, "r1retry")
        defer { _ = chmod(f.paths.runtime.path, 0o700); try? f.owner.stop(quitting: true) }
        _ = try f.start()
        try f.owner.stop(quitting: false)
        try ssRequire(chmod(f.paths.runtime.path, 0o750) == 0, "S1 retry fixture permissions")
        try modeRefused("S1 restart") { try f.owner.start() }
        try ssRequire(try startFailed(f.paths), "S1 restart publishes start_failed")
        try ssRequire(r1Stat(f.paths.socket) == nil && r1Stat(f.paths.credential) == nil, "S1 failed restart created no endpoints")
        try ssRequire(chmod(f.paths.runtime.path, 0o700) == 0, "S1 restore fixture")
        try f.owner.start()
        try ssRequire(try ssFile(f.paths.channel)["enabled"] as? Bool == true, "S1 later start remains possible")
    }
    for freshStart in [false, true] {
        let f = try SaveShareR1Fixture(base, freshStart ? "r1newstart" : "r1launch")
        defer { _ = chmod(f.paths.runtime.path, 0o700); try? f.owner.stop(quitting: true) }
        let fixture = Data("old-local-fixture".utf8)
        try fixture.write(to: f.paths.credential)
        let original = try r1Stat(f.paths.credential).unwrapFixture("S1 old file baseline")
        try ssRequire(chmod(f.paths.runtime.path, 0o750) == 0, "S1 launch fixture permissions")
        try modeRefused("S1 fresh") {
            if freshStart { try f.owner.start() } else { try f.owner.prepareForLaunch(enabled: true) }
        }
        let after = try r1Stat(f.paths.credential).unwrapFixture("S1 retained file")
        let bytes = try Data(contentsOf: f.paths.credential)
        try ssRequire(try startFailed(f.paths) && after.st_ino == original.st_ino && bytes == fixture &&
                      r1Stat(f.paths.socket) == nil, "S1 failed preflight retained old file, published only safe record")
        try ssRequire(chmod(f.paths.runtime.path, 0o700) == 0, "S1 old-file fixture restore")
        try f.owner.prepareForLaunch(enabled: false)
        let off = try ssFile(f.paths.channel)
        try ssRequire(r1Stat(f.paths.credential) == nil && off["enabled"] as? Bool == false && off["unavailableReason"] == nil,
                      "S1 failure left owner unprepared; disabled launch cleans and has no reason")
    }
    do {
        let f = try SaveShareR1Fixture(base, "r1link")
        let referent = f.root.appendingPathComponent("sample-directory")
        try FileManager.default.moveItem(at: f.paths.runtime, to: referent)
        try FileManager.default.createSymbolicLink(atPath: f.paths.runtime.path, withDestinationPath: referent.path)
        try modeRefused("S1 non-directory runtime") { try f.owner.prepareForLaunch(enabled: true) }
        let contents = try FileManager.default.contentsOfDirectory(atPath: referent.path)
        try ssRequire(contents.isEmpty, "S1 symlink directory was not written through")
    }
    do {
        let f = try SaveShareR1Fixture(base, "r2offlaunch")
        defer { _ = chmod(f.paths.runtime.path, 0o700); try? f.owner.stop(quitting: true) }
        try ssRequire(chmod(f.paths.runtime.path, 0o750) == 0, "S1 disabled-launch fixture permissions")
        try modeRefused("S1 disabled launch") { try f.owner.prepareForLaunch(enabled: false) }
        try ssRequire(r1Stat(f.paths.channel) == nil && errno == ENOENT, "S1 refused disabled launch publishes no channel")
    }
    groups.append("S1 refusal keeps old entries, safe diagnostic, no symlink traversal")
    for quit in [false, true] {
        let f = try SaveShareR1Fixture(base, quit ? "r1stopquit" : "r1stopoff")
        defer { _ = chmod(f.paths.runtime.path, 0o700); try? f.owner.stop(quitting: true) }
        _ = try f.start()
        try ssRequire(chmod(f.paths.runtime.path, 0o755) == 0, "S2 fixture permissions")
        try modeRefused("S2 stop") { try f.owner.stop(quitting: quit) }
        try ssRequire(r1Stat(f.paths.socket) == nil && r1Stat(f.paths.credential) == nil, "S2 owned socket and credential removed")
        if quit { try ssRequire(r1Stat(f.paths.channel) == nil, "S2 quit removed channel record") }
        else {
            let off = try ssFile(f.paths.channel)
            try ssRequire(off["enabled"] as? Bool == false && off["unavailableReason"] == nil &&
                          off["socketName"] == nil && off["credentialName"] == nil, "S2 switch off publishes plain disabled")
        }
    }
    groups.append("S2 invalid mode still cleans owned artifacts on switch-off and quit")
    do {
        let f = try SaveShareR1Fixture(base, "r1hardlink")
        let alias = f.root.appendingPathComponent("other-owner-entry")
        let sample = Data("two ordinary hard links".utf8)
        try sample.write(to: alias)
        try ssRequire(link(alias.path, f.paths.credential.path) == 0, "T11 create synthetic hard-linked fixture")
        try f.owner.prepareForLaunch(enabled: false)
        try f.owner.stop(quitting: true)
        let original = try r1Stat(alias).unwrapFixture("T11 retained original")
        let kept = try r1Stat(f.paths.credential).unwrapFixture("T11 retained credential entry")
        try ssRequire(kept.st_ino == original.st_ino && kept.st_nlink == 2 && (try? Data(contentsOf: alias)) == sample,
                      "T11 hard-linked file survives cleanup")
    }
    do {
        let gate = R1StartGate()
        let root = base.appendingPathComponent("r1serial", isDirectory: true)
        let record = SaveShareChannelPaths(AppPaths(baseDirectory: root)).channel
        let f = try SaveShareR1Fixture(base, "r1serial", appVersion: { gate.version(record) })
        defer { gate.allowEnable.signal(); try? f.owner.stop(quitting: true) }
        DispatchQueue.global().async {
            do { try f.owner.prepareForLaunch(enabled: true) } catch { gate.fault() }
            gate.startDone.signal()
        }
        try ssRequire(gate.inEnable.wait(timeout: .now() + 8) == .success, "T11 start reached pre-enable callback")
        DispatchQueue.global().async {
            gate.stopIssued.signal()
            do { try f.owner.stop(quitting: false) } catch { gate.fault() }
            gate.stopDone.signal()
        }
        try ssRequire(gate.stopIssued.wait(timeout: .now() + 8) == .success, "T11 one concurrent stop issued")
        try ssRequire(gate.stopDone.wait(timeout: .now() + 0.5) == .timedOut, "T11 stop waits for the blocked start")
        gate.allowEnable.signal()
        try ssRequire(gate.startDone.wait(timeout: .now() + 8) == .success &&
                      gate.stopDone.wait(timeout: .now() + 8) == .success && gate.checked, "T11 starting record and one serialized stop")
        let off = try ssFile(f.paths.channel)
        try ssRequire(off["enabled"] as? Bool == false && off["unavailableReason"] == nil &&
                      r1Stat(f.paths.socket) == nil && r1Stat(f.paths.credential) == nil, "T11 single stop wins; no second stop needed")
    }
    groups.append("T11 hard-link guard, observable starting state, one stop wins race")
}
private extension Optional {
    func unwrapFixture(_ label: String) throws -> Wrapped {
        guard let value = self else { throw SaveChannelTestError(label) }
        return value
    }
}

private final class R1StartGate: @unchecked Sendable {
    let inEnable = DispatchSemaphore(value: 0), allowEnable = DispatchSemaphore(value: 0)
    let startDone = DispatchSemaphore(value: 0), stopIssued = DispatchSemaphore(value: 0), stopDone = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var calls = 0, faults = 0, observed = false
    var checked: Bool { lock.withLock { observed && faults == 0 } }
    func fault() { lock.withLock { faults += 1 } }
    func version(_ file: URL) -> String {
        let inspect = lock.withLock { calls += 1; return calls == 2 }
        if inspect {
            let r = try? ssFile(file)
            let valid = r?["enabled"] as? Bool == false && r?["unavailableReason"] as? String == "starting" &&
                r?["credentialName"] == nil && r?["socketName"] == nil
            lock.withLock { observed = valid }
            inEnable.signal()
            if allowEnable.wait(timeout: .now() + 15) == .timedOut { fault() }
        }
        return "fixture"
    }
}
