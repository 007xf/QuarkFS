import Darwin
import Foundation
import QuarkFSCore
import Security

/// The login that Quark renews while the app runs: how it gets out of the
/// engines' files and the save-share answers, and into the Keychain. All values are made up.
private func expect(_ ok: Bool, _ label: String) throws { if !ok { throw ProviderCheck(label) } }
private struct Skipped: Error { let reason: String }

/// A Keychain item that can refuse or take its time.
private final class Item: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?, status = errSecSuccess, gate: DispatchSemaphore?
    private var updates = [String](), saves = 0, running = 0, most = 0, isOnMain = false
    init(_ value: String? = "a=1; b=1; c=1") { self.value = value }
    func save(_ value: String) throws { lock.withLock { self.value = value; saves += 1 } }
    func updateExisting(_ new: String) throws {
        let (status, gate) = lock.withLock { () -> (OSStatus, DispatchSemaphore?) in
            updates.append(new); running += 1; most = max(most, running); isOnMain = isOnMain || Thread.isMainThread
            return (self.status, self.gate)
        }
        gate?.wait(); gate?.signal()
        try lock.withLock {
            running -= 1
            if value == nil { throw CredentialStoreError.unexpectedStatus(errSecItemNotFound) }
            guard status == errSecSuccess else { throw CredentialStoreError.unexpectedStatus(status) }
            value = new
        }
    }
    func contains() throws -> Bool { lock.withLock { value != nil } }
    func load() throws -> String? { lock.withLock { value } }
    func delete() throws { lock.withLock { value = nil } }
    var current: String? { lock.withLock { value } }
    var tried: [String] { lock.withLock { updates } }
    var isOrderly: Bool { lock.withLock { most <= 1 && saves == 0 && !isOnMain } }
    func answer(_ status: OSStatus) { lock.withLock { self.status = status } }
    /// Holds the updates from now on until the result is signalled.
    func hold() -> DispatchSemaphore { let gate = DispatchSemaphore(value: 0); lock.withLock { self.gate = gate }; return gate }
    func release(_ gate: DispatchSemaphore) { lock.withLock { self.gate = nil }; gate.signal() }
}

@MainActor private final class Rig {
    let folder: URL, item: Item, renewal: LoginRenewal
    var pushed = [String](), logged = 0, issues = [LoginSaveIssue?]()
    private var tails = [LoginRenewal.Engine: URL]()

    init(_ base: URL, _ item: Item = Item(), retry: Duration = .milliseconds(150), wait: Duration = .milliseconds(300), log: Duration = .seconds(60)) throws {
        folder = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        self.item = item
        var timing = LoginRenewal.Timing()
        (timing.retryDelay, timing.waitLimit, timing.logInterval) = (retry, wait, log)
        renewal = LoginRenewal(store: item, timing: timing)
        renewal.changed = { [weak self] in self?.pushed.append($0) }
        renewal.saved = { [weak self] in self?.logged += 1 }
        renewal.issueChanged = { [weak self] in self?.issues.append($0) }
        if let cookie = item.current { try renewal.load(cookie) }
    }
    func config(_ engine: LoginRenewal.Engine) -> URL { folder.appendingPathComponent(engine == .bridge ? "rclone.conf" : "rclone-mount.conf") }
    func log(_ engine: LoginRenewal.Engine) -> URL { folder.appendingPathComponent(engine == .bridge ? "bridge.log" : "mount.log") }
    func start(_ engines: LoginRenewal.Engine...) throws {
        for engine in engines { try renewal.start(engine, config: config(engine), tail: EngineLogTail(url: log(engine))) }
    }
    /// What the engine does when Quark renews its login. The time is in seconds after now.
    func engine(_ engine: LoginRenewal.Engine, has cookie: String, at time: Double = 1) throws {
        try RuntimeConfiguration.write(obscuredCookie: RcloneObscure.obscure(cookie), to: config(engine))
        let moment = Rig.start + time
        var times = [timespec(), timespec()]
        for i in 0...1 { times[i] = timespec(tv_sec: Int(moment), tv_nsec: Int((moment - floor(moment)) * 1e9)) }
        guard utimensat(AT_FDCWD, config(engine).path, &times, 0) == 0 else { throw POSIXError(.EIO) }
    }
    func engine(_ engine: LoginRenewal.Engine, says line: String) throws {
        let handle = try FileHandle(forWritingTo: { let url = log(engine); if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }; return url }())
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("2026/12/29 12:00:00 \(line)\n".utf8))
    }
    static let start = Date().timeIntervalSince1970
    static func nanoseconds(_ time: Double) -> Int64 { Int64((start + time) * 1e9) }
    var cookie: String? { renewal.cookie }
}

@MainActor private func soon(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<1_000 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}
private func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

@MainActor private func checkObscure(_ base: URL) async throws {
    // The vectors of rclone's own obscure_test.go.
    for (text, iv, obscured) in [("", "a", "YWFhYWFhYWFhYWFhYWFhYQ"), ("potato", "a", "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ"), ("potato", "b", "YmJiYmJiYmJiYmJiYmJiYp3gcEWbAw")] {
        let bytes = Data(String(repeating: iv, count: 16).utf8)
        try expect(try RcloneObscure.obscure(text, iv: bytes) == obscured && RcloneObscure.reveal(obscured) == text, "rclone's vector \(obscured)")
    }
    let long = "sid=AB==; q=\"x y\"; " + (0..<40).map { "name\($0)=value\($0)" }.joined(separator: "; ")
    let (one, two) = (try RcloneObscure.obscure(long), try RcloneObscure.obscure(long))
    try expect(try one != two && RcloneObscure.reveal(one) == long && RcloneObscure.reveal(two) == long, "each time with another start value")
    try expect(!one.contains(where: { "+/= \n".contains($0) }), "a value that fits into the configuration")
    for bad in ["", "abc", "YWFhYWFhYWFhYWFhYWFh", "YWFhYWFhYWFhYWFhYWFhYQ==", "YWFhYWFhYWFhYWFhYWFh+/", "登录", "YWFhYWFhYWFhYWFhYWFhYR"] {
        do { _ = try RcloneObscure.reveal(bad); try expect(false, "accepted: \(bad)") }
        catch let error as RcloneObscureError { try expect(bad.isEmpty || !"\(error) \(error.localizedDescription)".contains(bad), "the error repeats the value") }
    }
}

@MainActor private func checkRealEngine(_ base: URL) async throws {
    let engine = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/engine/rclone")
    guard FileManager.default.isExecutableFile(atPath: engine.path) else { throw Skipped(reason: "no engine to compare the login format with") }
    let text = "sid=made-up==; q=\"x y\"; " + String(repeating: "z", count: 90)
    let theirs = try ProcessRunner.run(executable: engine, arguments: ["obscure", "-"], input: Data((text + "\n").utf8))
    try expect(theirs.status == 0, "the engine obscures")
    try expect(try RcloneObscure.reveal(theirs.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) == text, "the app reads what the engine writes")
    // The text can begin with a hyphen.
    let ours = try ProcessRunner.run(executable: engine, arguments: ["reveal", "--", try RcloneObscure.obscure(text)])
    try expect(ours.status == 0 && ours.standardOutput == text + "\n", "the engine reads what the app writes")
    print("PASS: the real engine and the app read each other's login format")
}

@MainActor private func checkConfiguration(_ base: URL) async throws {
    let paths = AppPaths(baseDirectory: base.appendingPathComponent("Paths")), settings = AppSettings()
    try paths.prepare()
    func config(_ arguments: [String]) -> String? { arguments.firstIndex(of: "--config").map { arguments[$0 + 1] } }
    try expect(config(MountPlanBuilder.make(settings: settings, paths: paths).arguments) == paths.mountRuntimeConfig.path
               && config(InfusePlanBuilder.make(settings: settings, paths: paths)) == paths.runtimeConfig.path
               && paths.runtimeConfig.lastPathComponent == "rclone.conf" && paths.mountRuntimeConfig.lastPathComponent == "rclone-mount.conf", "each engine has its own file")

    let file = paths.mountRuntimeConfig
    try expect(RuntimeConfiguration.read(file) == nil, "nothing to read yet")
    try RuntimeConfiguration.write(obscuredCookie: "first", to: file)
    let first = RuntimeConfiguration.read(file)
    try expect(first?.obscuredCookie == "first" && first?.stamp == RuntimeConfiguration.stamp(of: file), "what the app wrote")
    try RuntimeConfiguration.write(obscuredCookie: "other", to: file)
    try expect(RuntimeConfiguration.stamp(of: file) != first?.stamp, "a new file of the same size is noticed")
    // As the engine writes it: other spacing, an empty line at the end, other sections.
    try Data("[other]\ncookie = no\n\n[quark]\ntype = quark\ncookie=second\nuser_agent = a; b=c\n\n".utf8).write(to: file)
    try expect(RuntimeConfiguration.read(file)?.obscuredCookie == "second", "what the engine wrote")
    for text in ["", "[quark]\n", "[quark]\ntype = quark\ncookie = cut", "[quark]\ntype = quark\ncookie = \n", "[other]\ncookie = no\n", "[quark]\ntype = quark\n[other]\ncookie = no\n"] {
        try Data(text.utf8).write(to: file)
        try expect(RuntimeConfiguration.read(file) == nil, "incomplete: \(text)")
    }
    let good = "[quark]\ntype = quark\ncookie = x\n"
    try Data((good + "#" + String(repeating: "x", count: 300_000) + "\n").utf8).write(to: file)
    try expect(RuntimeConfiguration.read(file) == nil, "too large")
    let target = base.appendingPathComponent("elsewhere.conf")
    try Data(good.utf8).write(to: target)
    try expect(RuntimeConfiguration.read(target)?.obscuredCookie == "x", "readable by itself")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    try expect(RuntimeConfiguration.read(file) == nil, "a link is not followed")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    try expect(RuntimeConfiguration.read(file) == nil, "not a file")
    try FileManager.default.removeItem(at: file)

    // What a killed engine leaves, and what is none of our business.
    let own = ["rclone.conf", "rclone.conf123456", "rclone.conf.old456789", ".rclone-left.tmp"]
    let mount = ["rclone-mount.conf", "rclone-mount.conf1", "rclone-mount.conf.old2"]
    let kept = ["rclone.conf.backup", "rclone.conf.old", "rclone.conf12.txt", "rclone.conf-other", "rclone.conf１", "rclone-mount.conf.oldx", "WebDAV-engine.json"]
    for name in own + mount + kept { try Data("x".utf8).write(to: paths.runtimeDirectory.appendingPathComponent(name)) }
    func left() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: paths.runtimeDirectory.path)) }
    RuntimeConfiguration.remove(at: paths.runtimeConfig)
    try expect(try left() == Set(mount + kept), "only its own files: \(try left())")
    RuntimeConfiguration.remove(at: paths.mountRuntimeConfig)
    try expect(try left() == Set(kept), "and then the others: \(try left())")
}

@MainActor private func checkEngines(_ base: URL) async throws {
    let rig = try Rig(base)
    try rig.start(.bridge, .mount)
    try expect(try RuntimeConfiguration.read(rig.config(.mount)).map { try RcloneObscure.reveal($0.obscuredCookie) } == "a=1; b=1; c=1", "an engine starts with the login")
    try rig.engine(.bridge, has: "a=2; b=1; c=1", at: 1)
    rig.renewal.poll(.bridge)
    try rig.engine(.mount, has: "a=1; b=2; c=1", at: 2)
    rig.renewal.poll(.mount)
    try expect(rig.cookie == "a=2; b=2; c=1", "neither undoes the other: \(rig.cookie ?? "")")
    try expect(rig.pushed == ["a=2", "b=2"], "only what changed is passed on: \(rig.pushed)")
    // The newer file is read first; the older one says nothing about that name any more.
    try rig.engine(.bridge, has: "a=2; b=3; c=1", at: 5)
    try rig.engine(.mount, has: "a=1; b=4; c=4", at: 4)
    rig.renewal.poll(.bridge); rig.renewal.poll(.mount)
    try expect(rig.cookie == "a=2; b=3; c=4", "an older file does not replace a newer value: \(rig.cookie ?? "")")
    // The refused value was seen, and does not come back with the next change.
    try rig.engine(.mount, has: "a=5; b=4; c=4", at: 6)
    rig.renewal.poll(.mount)
    try expect(rig.cookie == "a=5; b=3; c=4", "a refused value is not offered again: \(rig.cookie ?? "")")
    try rig.engine(.bridge, has: "a=; b=\"\"; d=1", at: 7)
    rig.renewal.poll(.bridge)
    try expect(rig.cookie == "a=5; b=3; c=4; d=1", "missing and empty values take nothing away: \(rig.cookie ?? "")")
    // A gap between the two renames of the engine, and a broken file.
    try FileManager.default.removeItem(at: rig.config(.bridge))
    rig.renewal.poll(.bridge)
    try Data("[quark]\ntype = quark\ncookie = not-obscured\n".utf8).write(to: rig.config(.bridge))
    rig.renewal.poll(.bridge)
    try expect(rig.cookie == "a=5; b=3; c=4; d=1", "unreadable for a moment")
    try rig.engine(.bridge, has: "a=; d=2", at: 8)
    rig.renewal.poll(.bridge)
    try expect(rig.cookie == "a=5; b=3; c=4; d=2", "and read the next time: \(rig.cookie ?? "")")
    try expect(await soon { rig.item.current == rig.cookie } && rig.item.isOrderly, "all of it is stored: \(rig.item.current ?? "")")

    // The next start works with all of it.
    try rig.engine(.bridge, has: "a=9; d=2", at: 9)
    rig.renewal.finish(.bridge)
    try expect(rig.cookie == "a=9; b=3; c=4; d=2" && !FileManager.default.fileExists(atPath: rig.config(.bridge).path)
               && FileManager.default.fileExists(atPath: rig.config(.mount).path), "the last renewal of an engine that has stopped: \(rig.cookie ?? "")")
    try rig.start(.bridge)
    try expect(try RuntimeConfiguration.read(rig.config(.bridge)).map { try RcloneObscure.reveal($0.obscuredCookie) } == rig.cookie, "a restarted engine gets the newest")

    // Killed in the middle of a save: before its two renames, between them, or after them. The next file may be cut off.
    for (current, next, isComplete, newest) in [("", "72", true, "a=3; b=1; c=1"), (".old71", "72", true, "a=3; b=1; c=1"),
                                                (".old71", "72", false, "a=2; b=1; c=1"), (".old71", "", true, "a=3; b=1; c=1")] {
        let killed = try Rig(base), config = killed.config(.bridge)
        func file(_ suffix: String) -> URL { URL(fileURLWithPath: config.path + suffix) }
        try killed.start(.bridge)
        try killed.engine(.bridge, has: "a=3; b=1; c=1", at: 2)
        try FileManager.default.moveItem(at: config, to: file("-next"))
        try killed.engine(.bridge, has: "a=2; b=1; c=1", at: 1)
        if !current.isEmpty { try FileManager.default.moveItem(at: config, to: file(current)) }
        try FileManager.default.moveItem(at: file("-next"), to: file(next))
        if !isComplete { try Data("[quark]\ntype = quark\ncookie = cut".utf8).write(to: file(next)) }
        killed.renewal.finish(.bridge)
        try expect(killed.cookie == newest, "the newest whole file counts: \(killed.cookie ?? "")")
        try expect(try FileManager.default.contentsOfDirectory(atPath: killed.folder.path).isEmpty, "and nothing is left")
    }

    // The same content with another start value is no change.
    try expect(await soon { rig.item.current == rig.cookie }, "stored")
    let writes = rig.item.tried.count, obscured = rig.renewal.obscured
    try rig.engine(.bridge, has: rig.cookie ?? "", at: 10)
    rig.renewal.poll(.bridge)
    await pause(50)
    try expect(rig.item.tried.count == writes && rig.renewal.obscured == obscured, "nothing changed, nothing is written")
}

@MainActor private func checkExpiry(_ base: URL) async throws {
    let rig = try Rig(base)
    try rig.start(.bridge, .mount)
    // Both in one round: the file may come from the answer that ended the login.
    try rig.engine(.bridge, says: "ERROR : x.mkv: quark HTTP error: http_status=401 status=401 code=31001")
    try rig.engine(.bridge, has: "a=bad; b=1; c=1")
    rig.renewal.finish(.bridge)
    try expect(rig.cookie == "a=1; b=1; c=1", "a login that has ended renews nothing: \(rig.cookie ?? "")")
    try expect(rig.renewal.isLoginExpired, "a login that has ended stays so when the engine has stopped")
    let tail = EngineLogTail(url: rig.log(.mount))
    try rig.renewal.start(.mount, config: rig.config(.mount), tail: tail)
    try expect(rig.renewal.isLoginExpired, "a start proves nothing")
    rig.renewal.works(.mount)
    try expect(!rig.renewal.isLoginExpired, "an engine that works with it does")
    try rig.engine(.mount, says: "ERROR : quark API error: status=401")
    _ = tail.readNewLines()
    try rig.engine(.mount, has: "a=bad; b=1; c=1")
    rig.renewal.poll(.mount)
    rig.renewal.works(.mount)
    try expect(rig.renewal.isLoginExpired && rig.cookie == "a=1; b=1; c=1", "while it runs too")
    rig.renewal.forget()
    try expect(!rig.renewal.isLoginExpired, "until the next sign-in")

    // Refused with an older login than the one here: that says nothing about this one.
    let two = try Rig(base)
    try two.start(.bridge, .mount)
    try two.engine(.bridge, has: "a=2; b=1; c=1", at: 1)
    two.renewal.poll(.bridge)
    try two.engine(.mount, says: "ERROR : quark API error: status=401")
    two.renewal.finish(.mount)
    try expect(!two.renewal.isLoginExpired, "the login here is newer than the refused one")
    try two.start(.mount)
    try two.engine(.mount, says: "ERROR : quark API error: status=401")
    two.renewal.finish(.mount)
    try expect(two.renewal.isLoginExpired, "refused as it is")
    two.renewal.poll(.bridge)
    try expect(two.renewal.isLoginExpired, "an engine without news changes nothing")
    try two.engine(.bridge, has: "a=3; b=1; c=1", at: 2)
    two.renewal.poll(.bridge)
    try expect(!two.renewal.isLoginExpired && two.cookie == "a=3; b=1; c=1", "a renewal does")

    // Quark has taken a name away before, which the app keeps, and the names have another order.
    let fewer = try Rig(base)
    try fewer.start(.bridge)
    try fewer.engine(.bridge, has: "b=1; a=1")
    fewer.renewal.poll(.bridge)
    try fewer.engine(.bridge, says: "ERROR : quark API error: status=401")
    fewer.renewal.finish(.bridge)
    try expect(fewer.renewal.isLoginExpired && fewer.cookie == "a=1; b=1; c=1", "it is still the login that was refused")

    // The content host says the same when only a link is too old.
    let link = try Rig(base), linkTail = EngineLogTail(url: link.log(.bridge))
    try link.renewal.start(.bridge, config: link.config(.bridge), tail: linkTail)
    try link.engine(.bridge, says: "ERROR : x.mkv: quark content http_status=401")
    _ = linkTail.readNewLines()
    try link.engine(.bridge, has: "a=2; b=1; c=1")
    link.renewal.poll(.bridge)
    try expect(!link.renewal.isLoginExpired && link.cookie == "a=2; b=1; c=1", "a refused link does not end the login: \(link.cookie ?? "")")
    try link.engine(.bridge, says: "ERROR : quark content http_status=401.mkv: quark HTTP error: http_status=401 status=401")
    _ = linkTail.readNewLines()
    try expect(link.renewal.isLoginExpired, "a file's name does not hide that it has ended")
}

@MainActor private func checkSpeed(_ base: URL) async throws {
    let stamp = "2026/12/29 12:00:00 "
    try expect(EngineReadSpeed.classify(stamp + "NOTICE: QuarkFS slow read: bps=123456") == .slow
               && EngineReadSpeed.classify(stamp + "NOTICE: QuarkFS read recovered: bps=400000") == .recovered, "the two lines of the engine")
    for line in ["ERROR : QuarkFS slow read: bps=1", "NOTICE: x.mkv: QuarkFS slow read: bps=1", "NOTICE: QuarkFS slow read: bps=1.mkv: failed", "NOTICE: QuarkFS slow read: bps=",
                 "NOTICE: QuarkFS slow read: bps=-1", "NOTICE: QuarkFS login renewed: names=a,b"] {
        try expect(EngineReadSpeed.classify(stamp + line) == nil, "another line: \(line)")
    }
    try expect(EngineReadSpeed.classify("NOTICE: QuarkFS slow read: bps=1") == nil && EngineIssue.classify(stamp + "NOTICE: QuarkFS slow read: bps=123456") == nil, "not an error either")
    let rig = try Rig(base), tails = [LoginRenewal.Engine.bridge, .mount].map { EngineLogTail(url: rig.log($0)) }
    try rig.renewal.start(.bridge, config: rig.config(.bridge), tail: tails[0])
    try rig.renewal.start(.mount, config: rig.config(.mount), tail: tails[1])
    func say(_ engine: LoginRenewal.Engine, _ isSlow: Bool) throws {
        try rig.engine(engine, says: "NOTICE: QuarkFS " + (isSlow ? "slow read: bps=1000" : "read recovered: bps=500000"))
        tails.forEach { _ = $0.readNewLines() }
    }
    for _ in 0..<2 {
        try say(.bridge, true); try say(.mount, true)
        try expect(rig.renewal.isReadingSlowly, "slow")
        try say(.bridge, false)
        try expect(rig.renewal.isReadingSlowly, "one of them still is")
        try say(.mount, false)
        try expect(!rig.renewal.isReadingSlowly, "as fast as before")
    }
    try say(.mount, true)
    rig.renewal.finish(.mount)
    try expect(!rig.renewal.isReadingSlowly, "nothing is slow after the stop")
}

@MainActor private func checkSaving(_ base: URL) async throws {
    try expect(LoginRenewal.Timing().retryDelay == .seconds(60) && LoginRenewal.Timing().waitLimit == .seconds(2) && LoginRenewal.Timing().logInterval == .seconds(60), "the times of the app")
    let rig = try Rig(base), gate = rig.item.hold()
    for value in 2...11 { rig.renewal.receive(["a=\(value); Path=/"], at: Rig.nanoseconds(Double(value)), held: "") }
    try expect(await soon { rig.item.tried.count == 1 } && rig.logged == 0, "one at a time, and nothing is claimed before it is stored")
    rig.item.release(gate)
    try expect(await soon { rig.item.current == "a=11; b=1; c=1" }, "the newest is stored: \(rig.item.current ?? "")")
    await pause(50)
    try expect(rig.item.tried == ["a=2; b=1; c=1", "a=11; b=1; c=1"] && rig.item.isOrderly, "and nothing between: \(rig.item.tried)")
    try expect(rig.logged == 1, "one line a minute: \(rig.logged)")
    let chatty = try Rig(base, log: .zero)
    for value in 2...3 {
        chatty.renewal.receive(["a=\(value)"], at: Rig.nanoseconds(Double(value)), held: "")
        try expect(await soon { chatty.logged == value - 1 }, "one line for each")
    }
    // Only the save-share entry had the login: it is the base then.
    let alone = try Rig(base, Item(nil))
    try alone.item.save("a=1; b=1")
    alone.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
    try expect(alone.cookie == nil, "nothing to renew")
    alone.renewal.receive(["a=2", "b=; Path=/", "c=1; Max-Age=0"], at: Rig.nanoseconds(1), held: "a=1; b=1")
    try expect(await soon { alone.item.current == "a=2; b=1" }, "without an engine: \(alone.item.current ?? "")")
}

@MainActor private func checkFailures(_ base: URL) async throws {
    let rig = try Rig(base)
    rig.item.answer(errSecIO)
    rig.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
    try expect(await soon { rig.issues == [.willRetry] } && rig.item.current == "a=1; b=1; c=1" && rig.cookie == "a=2; b=1; c=1", "the old value stays in the Keychain, the new one in the app")
    rig.renewal.receive(["a=3"], at: Rig.nanoseconds(2), held: "")
    try expect(rig.item.tried.count == 1, "a renewal does not bring the retry forward")
    try expect(await soon { rig.issues == [.willRetry, .needsAttention] }, "once more by itself: \(rig.issues)")
    await pause(400)
    try expect(rig.item.tried == ["a=2; b=1; c=1", "a=3; b=1; c=1"] && rig.logged == 0, "and only once: \(rig.item.tried.count)")
    try rig.start(.bridge)
    rig.renewal.finish(.bridge)
    try expect(await soon { rig.item.tried.count == 3 }, "again when an engine stops")
    await pause(50)
    await rig.renewal.settle()
    try expect(rig.item.tried.count == 4, "and on quit: \(rig.item.tried.count)")
    rig.item.answer(errSecSuccess)
    rig.renewal.retry(); rig.renewal.retry()
    try expect(await soon { rig.issues.last == .some(nil) } && rig.item.current == "a=3; b=1; c=1" && rig.item.tried.count == 5 && rig.logged == 1, "the user's own try works, a double click is one: \(rig.item.tried.count)")

    // A write is under way when the last renewal comes and the app quits. It fails.
    for (status, newest) in [(errSecIO, "a=3; b=1; c=1"), (errSecUserCanceled, "a=1; b=1; c=1")] {
        let rig = try Rig(base, wait: .seconds(10)), gate = rig.item.hold()
        rig.item.answer(status)
        rig.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
        try expect(await soon { rig.item.tried.count == 1 }, "a write has begun")
        rig.item.answer(errSecSuccess)
        rig.renewal.receive(["a=3"], at: Rig.nanoseconds(2), held: "")
        let release = Task { await pause(50); rig.item.release(gate) }
        await rig.renewal.settle()
        await release.value
        try expect(rig.item.current == newest, "the newest is tried before the end, unless macOS has refused: \(status), \(rig.item.tried)")
        try expect(rig.item.tried.count == (status == errSecIO ? 2 : 1), "once: \(rig.item.tried.count)")
    }

    for status in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired, errSecNoAccessForItem, errSecItemNotFound] {
        let rig = try Rig(base, retry: .milliseconds(30))
        rig.item.answer(status)
        if status == errSecItemNotFound { try rig.item.delete() }
        rig.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
        try expect(await soon { rig.issues == [.needsAttention] }, "\(status) needs the user: \(rig.issues)")
        rig.renewal.receive(["a=3"], at: Rig.nanoseconds(2), held: "")
        try rig.start(.bridge)
        rig.renewal.finish(.bridge)
        await rig.renewal.settle()
        await pause(80)
        try expect(rig.item.tried.count == 1, "macOS is not made to ask again after \(status): \(rig.item.tried.count)")
        if status == errSecItemNotFound { try expect(rig.item.current == nil && rig.item.isOrderly, "no item is made"); continue }
        rig.item.answer(errSecSuccess)
        rig.renewal.retry()
        try expect(await soon { rig.item.current == "a=3; b=1; c=1" } && rig.issues.last == .some(nil), "until the user tries again after \(status): \(rig.item.tried), \(rig.issues)")
    }
}

@MainActor private func checkAccounts(_ base: URL) async throws {
    // A write that macOS holds back: the wait ends, and the write may not be overtaken.
    let rig = try Rig(base), gate = rig.item.hold()
    try rig.start(.bridge)
    rig.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
    try expect(await soon { rig.item.tried.count == 1 }, "a write has begun")
    rig.renewal.pause()
    var clock = ContinuousClock.now
    try expect(await rig.renewal.writeEnded() == false && clock.duration(to: .now) < .seconds(1), "the wait has an end")
    rig.renewal.receive(["b=2"], at: Rig.nanoseconds(2), held: "")
    rig.item.release(gate)
    try expect(await rig.renewal.writeEnded(), "it has ended")
    await pause(50)
    try expect(rig.item.current == "a=2; b=1; c=1" && rig.item.tried.count == 1, "nothing is written during an account change")
    rig.renewal.resume()
    try expect(await soon { rig.item.current == "a=2; b=2; c=1" }, "a change that did not happen loses nothing")

    // Another account: nothing of the first one gets into it.
    try rig.start(.mount)
    try rig.engine(.mount, has: "a=old; b=2; c=1", at: 9)
    rig.item.answer(errSecIO)
    rig.renewal.receive(["c=2"], at: Rig.nanoseconds(3), held: "")
    try expect(await soon { rig.issues.last == .some(.willRetry) }, "a retry is due")
    rig.item.answer(errSecSuccess)
    rig.renewal.pause()
    try rig.item.save("a=new")
    rig.renewal.forget()
    try expect(rig.cookie == nil && rig.issues.last == .some(nil), "the first account is forgotten")
    try rig.renewal.load("a=new")
    rig.renewal.poll(.mount); rig.renewal.poll(.bridge); rig.renewal.finish(.mount)
    await pause(300)
    try expect(rig.item.current == "a=new" && rig.cookie == "a=new", "no file and no retry of it comes back: \(rig.item.current ?? "")")
    // The times of the first account do not hold back the second.
    rig.renewal.receive(["a=newer"], at: Rig.nanoseconds(0), held: "")
    try expect(await soon { rig.item.current == "a=newer" }, "the new one is renewed")

    // A quit waits for a stuck write, but not for ever.
    let stuck = try Rig(base), never = stuck.item.hold()
    stuck.renewal.receive(["a=2"], at: Rig.nanoseconds(1), held: "")
    clock = .now
    await stuck.renewal.settle()
    let waited = clock.duration(to: .now)
    try expect(waited >= .milliseconds(290) && waited < .seconds(1), "a quit has its limit: \(waited)")
    stuck.item.release(never)
}

/// What the provider renews during a read or a write, on its way to the app and back.
@MainActor private func checkSaveShare(_ base: URL) async throws {
    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var list = [(headers: [String], time: Int64, generation: UInt64)]()
        @Sendable func add(_ headers: [String], _ time: Int64, _ generation: UInt64) { lock.withLock { list.append((headers, time, generation)) } }
        var all: [(headers: [String], time: Int64, generation: UInt64)] { lock.withLock { list } }
    }
    let reports = Reports(), before = Rig.nanoseconds(0)
    for op in ["read", "folder", "save"] {
        let rig = try await WriteRig(base, limits: { $0.statusCache = 60 }, renewed: reports.add), first = reports.all.count, holder = rig.rig.holder
        rig.drive.instead { [drive = rig.drive] endpoint in
            var answer = drive.usual(endpoint)
            answer.setCookie = ["session=\(op); Path=/"]
            return answer
        }
        let reply = switch op {
        case "read": try await rig.rig.call("list_folders")
        case "folder": try await rig.createFolder()
        default: try await rig.save()
        }
        rig.drive.instead(nil)
        let new = Array(reports.all.dropFirst(first)), generation = new.first?.generation ?? 0
        try expect(reply.ok && new.count == rig.calls.count && new.allSatisfy { $0.headers == ["session=\(op); Path=/"] && $0.generation == generation && $0.time > before },
                   "\(op): each answer is reported: \(new.count) of \(rig.calls.count)")
        try expect(holder.held(generation) != nil && holder.held(generation &+ 1) == nil, "\(op): the report belongs to this sign-in")
        // What the app decided comes back, and nothing else changes.
        _ = try await rig.rig.call("status")
        let count = reports.all.count, calls = rig.calls.count
        holder.renew("session=app; more=1")
        try expect(holder.held(generation) == ProviderRig.cookie && reports.all.count == count, "\(op): the same sign-in, and no answer to the answer")
        let status = try await rig.rig.call("status")
        try expect(status.result["signedIn"] as? Bool == true && rig.calls.count == calls, "\(op): what is known of the space stays")
        _ = try await rig.rig.call("list_folders")
        try expect(rig.calls.count == calls + 1 && rig.cookies.last == "session=app; other=kept; more=1", "\(op): and so does the account")
    }
    // A write that is under way when the app renews the login goes on with its own.
    let busy = try await WriteRig(base)
    busy.drive.instead { [holder = busy.rig.holder] endpoint in
        if case .createFolder = endpoint { holder.renew("session=app") }
        return nil
    }
    try expect(try await busy.createFolder().ok && busy.cookies.allSatisfy { $0 == ProviderRig.cookie } && busy.cookies.count > 1, "a write is not disturbed: \(busy.cookies)")
    // One that the provider has taken away stays away.
    let gone = try ProviderRig(base) { endpoint in
        var answer = SaveShareDrive().usual(endpoint)
        answer.setCookie = ["session=; Max-Age=0", "other=; Max-Age=0"]
        return answer
    }
    _ = try await gone.call("status")
    let asked = gone.stub.cookies.count
    gone.holder.renew("session=app")
    try expect(try await gone.call("status").result["signedIn"] as? Bool == false && gone.stub.cookies.count == asked, "taken away by the provider")
    // Nothing brings a login back that the entry does not have.
    let holder = SaveShareCookieHolder(renewed: reports.add), count = reports.all.count
    holder.renew("a=1")
    holder.merge(["a=2"], generation: 0)
    try expect(holder.held(0) == nil && reports.all.count == count, "not loaded")
    holder.install("a=1")
    holder.merge(["a=1; Max-Age=0"], generation: 1)
    holder.renew("a=2")
    try expect(holder.held(1) == "a=1" && reports.all.count == count + 1, "what the app gave, as it was")
    holder.install("b=1")
    holder.merge(["b=2"], generation: 1); holder.report(["b=2"], generation: 1)
    try expect(holder.held(2) == "b=1" && reports.all.count == count + 1, "a late answer of the earlier sign-in is not reported")
}

@MainActor func runLoginRenewalChecks() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("QuarkFS-Login-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }
    let groups: [(String, @MainActor (URL) async throws -> Void)] = [
        ("obscure", checkObscure), ("real engine", checkRealEngine), ("configuration", checkConfiguration), ("engines", checkEngines), ("expiry", checkExpiry), ("speed", checkSpeed),
        ("saving", checkSaving), ("failures", checkFailures), ("accounts", checkAccounts), ("save share", checkSaveShare)
    ]
    var failed = [String]()
    for (name, check) in groups {
        do { try await check(base); print("PASS: login renewal / \(name)") }
        catch let skipped as Skipped { print("SKIP: login renewal / \(name): \(skipped.reason)") }
        catch { failed.append("login renewal / \(name): \(error)") }
    }
    guard failed.isEmpty else { throw ProviderCheck(failed.joined(separator: "\n")) }
}
