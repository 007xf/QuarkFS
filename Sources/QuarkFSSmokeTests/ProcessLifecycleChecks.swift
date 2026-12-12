import Darwin
import Foundation
import QuarkFSCore

private func verify(_ value: Bool, _ message: String) throws {
    if !value { throw NSError(domain: "QuarkFS.RuntimeChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

private func identityOf(_ pid: Int32) throws -> EngineProcessRecord {
    guard let identity = EngineProcessRecord(runningProcess: pid) else {
        throw NSError(domain: "QuarkFS.RuntimeChecks", code: 2, userInfo: [NSLocalizedDescriptionKey: "Fixture process identity unavailable"])
    }
    return identity
}

// The spawning shell can exit before launchd adopts sleep or before KERN_PROCARGS2
// is readable. Wait for this particular test precondition; never relax the
// production rule that an unidentifiable/owned process must not be stopped.
private func readyOrphanedSleep() async throws -> Int32 {
    let result = try ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "/bin/sleep 41 </dev/null >/dev/null 2>&1 & echo $!"], environment: ["PATH": "/bin:/usr/bin"])
    guard let pid = Int32(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else {
        throw CocoaError(.executableLoad)
    }
    let spawned = EngineProcessRecord(runningProcess: pid)
    var handedOff = false
    defer {
        if !handedOff, let spawned, EngineProcessRecord(runningProcess: pid) == spawned { _ = kill(pid, SIGTERM) }
    }
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while clock.now < deadline {
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes && info.pbi_ppid == 1 {
            // Inspect this known local fixture only. Parse NUL-separated fields;
            // require argc=2 and the two real arguments, not an environment match.
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var n = 0
            if sysctl(&mib, 3, nil, &n, nil, 0) == 0, (5...65536).contains(n) {
                var buffer = [UInt8](repeating: 0, count: n)
                if sysctl(&mib, 3, &buffer, &n, nil, 0) == 0, n >= 5,
                   buffer.withUnsafeBytes({ $0.loadUnaligned(as: Int32.self) }) == 2 {
                    let fields = buffer[4..<n].split(separator: 0, maxSplits: 3, omittingEmptySubsequences: true)
                    if fields.count >= 3, fields[1].elementsEqual("/bin/sleep".utf8), fields[2].elementsEqual("41".utf8) {
                        handedOff = true
                        return pid
                    }
                }
            }
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw NSError(domain: "QuarkFS.RuntimeChecks", code: 3,
                  userInfo: [NSLocalizedDescriptionKey: "launchd did not adopt a queryable sleep fixture before timeout"])
}

private func waitForExit(_ pid: Int32) async -> Bool {
    for _ in 0..<40 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
    return kill(pid, 0) != 0
}

func runOrphanRecoveryChecks(recordURL: URL) async throws {
    let orphan = try await readyOrphanedSleep()
    let identity = try identityOf(orphan)
    defer { if let current = EngineProcessRecord(runningProcess: orphan), current == identity { _ = kill(orphan, SIGKILL) } }
    try verify(orphan > 0, "测试用遗留进程必须启动")
    try identity.save(to: recordURL)
    let stoppedForeign = await EngineProcessRecord.stopOrphan(recordAt: recordURL, requiredArgument: "/other/rclone.conf")
    try verify(!stoppedForeign && kill(orphan, 0) == 0, "参数不属于本应用的进程不能被停止")
    try verify(!FileManager.default.fileExists(atPath: recordURL.path), "不匹配的进程记录必须删除")
    let staleRecord = identity
    try Data(String(decoding: try JSONEncoder().encode(staleRecord), as: UTF8.self)
        .replacingOccurrences(of: "\"startSeconds\":\(staleRecord.startSeconds)", with: "\"startSeconds\":\(staleRecord.startSeconds - 1)").utf8)
        .write(to: recordURL)
    let stoppedReused = await EngineProcessRecord.stopOrphan(recordAt: recordURL, requiredArgument: "41")
    try verify(!stoppedReused && kill(orphan, 0) == 0, "进程号被复用时不能停止新进程")
    let ownChild = Process()
    ownChild.executableURL = URL(fileURLWithPath: "/bin/sleep")
    ownChild.arguments = ["42"]
    try ownChild.run()
    defer { ownChild.terminate() }
    try identityOf(ownChild.processIdentifier).save(to: recordURL)
    let stoppedOwned = await EngineProcessRecord.stopOrphan(recordAt: recordURL, requiredArgument: "42")
    try verify(!stoppedOwned && ownChild.isRunning && FileManager.default.fileExists(atPath: recordURL.path),
          "仍属于运行中应用的引擎不能被停止")
    try identity.save(to: recordURL)
    let stoppedOrphan = await EngineProcessRecord.stopOrphan(recordAt: recordURL, requiredArgument: "41")
    let orphanExited = await waitForExit(orphan)
    try verify(stoppedOrphan && orphanExited, "本应用遗留的引擎必须被停止")
    try verify(!FileManager.default.fileExists(atPath: recordURL.path), "停止遗留引擎后必须删除记录")
    let stoppedMissing = await EngineProcessRecord.stopOrphan(recordAt: recordURL, requiredArgument: "41")
    try verify(!stoppedMissing, "没有记录时不能停止任何进程")
}

// A synthetic subprocess, not the filesystem/cloud engine. Both streams are
// written round-robin so a caller must keep draining if either one is over budget.
func writePipeFixture(_ out: String, _ err: String) throws {
    guard var o = Int(out), var e = Int(err), (0...5*1024*1024).contains(o), (0...5*1024*1024).contains(e) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let block = Data(repeating: 0x41, count: 64 * 1024)
    while o > 0 || e > 0 {
        if o > 0 { let k = min(block.count, o); FileHandle.standardOutput.write(block.prefix(k)); o -= k }
        if e > 0 { let k = min(block.count, e); FileHandle.standardError.write(block.prefix(k)); e -= k }
    }
}

func runBoundedPipeChecks() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let limit = 4 * 1024 * 1024
    for (out, err) in [(0,0), (65537,3), (limit,limit), (limit+1,8193), (4097,limit+1), (limit+1,limit+1)] {
        let over = out > limit || err > limit
        do {
            let r = try ProcessRunner.run(executable: executable, arguments: ["--test-write-pipes", String(out), String(err)], timeout: 10)
            try verify(!over && r.status == 0 && r.standardOutput.utf8.count == out && r.standardError.utf8.count == err
                       && r.standardOutput.utf8.allSatisfy { $0 == 65 } && r.standardError.utf8.allSatisfy { $0 == 65 },
                       "pipe boundaries and complete output bytes")
        } catch ProcessRunnerError.outputTooLarge {
            try verify(over, "below-budget output must not be reported too large")
        }
    }
}

func runIsolatedProcessChecks() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QuarkFS-process-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try runBoundedPipeChecks()
    try await runOrphanRecoveryChecks(recordURL: folder.appendingPathComponent("record.json"))
    print("PASS: six output boundaries, complete normal data, independent budgets and genuine orphan/owned process lifecycle")
}
