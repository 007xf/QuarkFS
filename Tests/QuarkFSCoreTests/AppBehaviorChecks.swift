import AppKit
import Combine
import Darwin
import Foundation
import QuarkFSCore

private final class StubUpdateTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var response: UpdateChecker.HTTPResponse
    private var failOffline = false

    init(tag: String = "v1.1.3", body: String = "stub notes") {
        let json = """
        {"tag_name":"\(tag)","html_url":"https://github.com/007xf/QuarkFS/releases/tag/\(tag)","published_at":"2026-11-24T10:00:00Z","body":"\(body)"}
        """
        self.response = UpdateChecker.HTTPResponse(statusCode: 200, data: Data(json.utf8))
    }

    var callCount: Int { lock.withLock { count } }

    func setFailOffline(_ flag: Bool) {
        lock.withLock { failOffline = flag }
    }

    func setRelease(tag: String, body: String = "stub notes") {
        let json = """
        {"tag_name":"\(tag)","html_url":"https://github.com/007xf/QuarkFS/releases/tag/\(tag)","published_at":"2026-11-24T10:00:00Z","body":"\(body)"}
        """
        lock.withLock {
            failOffline = false
            response = UpdateChecker.HTTPResponse(statusCode: 200, data: Data(json.utf8))
        }
    }

    func makeTransport() -> UpdateChecker.Transport {
        { [self] _, _ in
            try self.lock.withLock {
                self.count += 1
                if self.failOffline { throw UpdateChecker.Failure.offline }
                return self.response
            }
        }
    }
}

private final class TestCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String? = "test-only-cookie"
    private var reads = 0, updates = 0, status = errSecSuccess, gate: DispatchSemaphore?
    init(_ value: String = "test-only-cookie") { self.value = value }
    func save(_ value: String) throws { lock.lock(); defer { lock.unlock() }; self.value = value }
    func updateExisting(_ value: String) throws {
        let (status, gate) = lock.withLock { () -> (OSStatus, DispatchSemaphore?) in updates += 1; return (self.status, self.gate) }
        gate?.wait()
        gate?.signal()
        try lock.withLock {
            guard status == errSecSuccess, self.value != nil else {
                throw CredentialStoreError.unexpectedStatus(self.value == nil ? errSecItemNotFound : status)
            }
            self.value = value
        }
    }
    /// How the Keychain answers a renewal from now on.
    func answer(_ status: OSStatus) { lock.withLock { self.status = status } }
    /// Holds the updates from now on, like a question of macOS, until the result is signalled.
    func hold() -> DispatchSemaphore { let gate = DispatchSemaphore(value: 0); lock.withLock { self.gate = gate }; return gate }
    func release(_ gate: DispatchSemaphore) { lock.withLock { self.gate = nil }; gate.signal() }
    var updateCount: Int { lock.withLock { updates } }
    func contains() throws -> Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func load() throws -> String? { lock.lock(); defer { lock.unlock() }; reads += 1; return value }
    func delete() throws { lock.lock(); defer { lock.unlock() }; value = nil }
    var loadCount: Int { lock.lock(); defer { lock.unlock() }; return reads }
    var current: String? { lock.lock(); defer { lock.unlock() }; return value }
}

/// Replaces /sbin/mount and /sbin/umount with scripts backed by a table file in
/// a test support directory, so busy or unreadable mounts can be exercised
/// without macFUSE. EngineFixture.py simulates cmount against the same table.
private struct FakeSystem {
    let table: URL
    let busyMarker: URL
    let unreadableMarker: URL
    let services: SystemServices

    init(supportDirectory: URL) throws {
        table = supportDirectory.appendingPathComponent("fake-mount-table")
        busyMarker = supportDirectory.appendingPathComponent("fake-umount-busy")
        unreadableMarker = supportDirectory.appendingPathComponent("fake-mount-unreadable")
        let mountTool = supportDirectory.appendingPathComponent("fake-mount")
        let unmountTool = supportDirectory.appendingPathComponent("fake-umount")
        try """
        #!/bin/zsh
        [[ -e '\(unreadableMarker.path)' ]] && { print -u2 'mount: cannot read the mount table'; exit 1 }
        print -r -- 'fixture on / (apfs, local)'
        [[ -f '\(table.path)' ]] && cat '\(table.path)'
        exit 0
        """.write(to: mountTool, atomically: true, encoding: .utf8)
        try """
        #!/bin/zsh
        [[ -e '\(busyMarker.path)' ]] && { print -u2 "umount($1): Resource busy -- try 'diskutil unmount'"; exit 1 }
        [[ -f '\(table.path)' ]] || exit 1
        grep -vF " on ${1// /\\040} (" '\(table.path)' > '\(table.path).new'
        mv '\(table.path).new' '\(table.path)'
        exit 0
        """.write(to: unmountTool, atomically: true, encoding: .utf8)
        for tool in [mountTool, unmountTool] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        services = SystemServices(mountTable: mountTool, unmount: unmountTool, macFUSEStatus: { (true, true) })
        try Data().write(to: table)
    }

    func addQuarkMount(at path: String) throws {
        let line = "quark{fixture}: on \(path.replacingOccurrences(of: " ", with: "\\040")) (macfuse, nodev, nosuid, read-only)\n"
        let handle = try FileHandle(forWritingTo: table)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }

    func set(_ marker: URL, _ enabled: Bool) throws {
        if enabled { try Data().write(to: marker) } else { try? FileManager.default.removeItem(at: marker) }
    }
}

/// Synchronous and deliberately non-cooperative, like a slow system tool.
private final class MountReads: @unchecked Sendable {
    private let lock = NSLock()
    private let steps: [(MountPresence, TimeInterval)]
    private var timeouts: [TimeInterval] = []
    private var active = 0
    private var unsafe = false
    init(_ steps: [(MountPresence, TimeInterval)]) { self.steps = steps }
    var count: Int { lock.withLock { timeouts.count } }
    var serializedOffMain: Bool { lock.withLock { !unsafe } }
    var lastTimeout: TimeInterval { lock.withLock { timeouts.last ?? 0 } }
    func read(_ path: String, _ timeout: TimeInterval) -> MountPresence {
        let (presence, delay) = lock.withLock { () -> (MountPresence, TimeInterval) in
            active += 1
            timeouts.append(timeout)
            unsafe = unsafe || active > 1 || Thread.isMainThread || !path.hasPrefix("/")
            return timeouts.count <= steps.count ? steps[timeouts.count - 1] : (.none, 0)
        }
        defer { lock.withLock { active -= 1 } }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        return presence
    }
}

/// Keep a real file read in flight until the test changes its generation.
private actor DiagnosticReadGate {
    private var didEnter = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    var entered: Bool { didEnter }
    func read(_ tail: EngineLogTail) async -> [EngineIssue] {
        didEnter = true
        if !released { await withCheckedContinuation { waiter = $0 } }
        return tail.readNewLines().compactMap(EngineIssue.classify)
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

@main
struct AppBehaviorChecks {
    @MainActor static func checkDiagnosticGeneration(root: URL, suite: String) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(credentialStore: TestCredentials(), defaults: defaults,
                             paths: AppPaths(baseDirectory: root.appendingPathComponent("Support")),
                             updateTransport: StubUpdateTransport().makeTransport())
        for scenario in ["replaced", "cancelled", "current"] {
            let file = root.appendingPathComponent("engine-\(scenario).log")
            try Data().write(to: file)
            let tail = EngineLogTail(url: file)
            try Data("INFO : demo.mp4: too many errors\nINFO : demo.mp4: too many errors\n".utf8).write(to: file)
            let gate = DiagnosticReadGate()
            var current = true
            let task = model.monitorEngineLog(tail, source: scenario, interval: .milliseconds(1),
                                               read: { await gate.read($0) }, isCurrent: { current })
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while !(await gate.entered), clock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            let entered = await gate.entered
            if !entered { task.cancel(); await gate.release() }
            try require(entered, "diagnostic read entered before the state change")
            if scenario == "replaced" { current = false }
            if scenario == "cancelled" { task.cancel() }
            await gate.release()
            if scenario == "current" {
                let delivered = await waitUntil { model.logs.contains { $0.contains("current：") } }
                task.cancel(); await task.value
                try require(delivered && model.logs.count == 1 && model.readIssue?.contains("demo.mp4") == true,
                            "current generation publishes the genuine file diagnostic once")
            } else {
                await task.value
                try require(model.logs.isEmpty && model.readIssue == nil,
                            "discard \(scenario) log reads finishing after the generation changed")
            }
        }
        let file = root.appendingPathComponent("multiple.log")
        try Data().write(to: file)
        let monitor = model.monitorEngineLog(EngineLogTail(url: file), source: "multiple", interval: .milliseconds(1),
            read: { _ in [.downloadSizeLimit(file: "one.mp4"), .repeatedReadFailures(file: "one.mp4"),
                         .repeatedReadFailures(file: "two.mp4")] }, isCurrent: { true })
        let secondFileReported = await waitUntil { model.readIssue?.contains("two.mp4") == true }
        monitor.cancel()
        await monitor.value
        try require(secondFileReported, "the cause for one file must not hide another file's failure")
        for cause in [EngineIssue.accessDenied(file: "denied.mp4"), .rateLimited(file: "denied.mp4")] {
            let check = model.monitorEngineLog(EngineLogTail(url: file), source: "provider", interval: .milliseconds(1),
                read: { _ in [cause, .repeatedReadFailures(file: "denied.mp4")] }, isCurrent: { true })
            let causePreserved = await waitUntil { model.readIssue == cause.message }
            check.cancel()
            await check.value
            try require(causePreserved, "a generic error for the same file must not hide the provider response")
        }
        var publications = 0
        let subscription = model.$logs.dropFirst().sink { _ in publications += 1 }
        model.appendEngineOutput((0..<512).map { "line-\($0)" }.joined(separator: "\n"))
        let bodies = model.logs.map { String($0.dropFirst(10)) }
        try require(bodies == (392..<512).map { "line-\($0)" }, "last 120 timestamped lines stay ordered")
        try require(publications == 1, "one burst publishes the retained log once")
        model.appendEngineOutput("\n\r\n")
        try require(publications == 1, "empty input does not publish")
        model.appendEngineOutput("  keep indentation  \r\nnext")
        let tail = model.logs.suffix(2)
        try require(tail.map { String($0.dropFirst(10)) } == ["  keep indentation  ", "next"] &&
                    tail.allSatisfy { $0.dropFirst(2).first == ":" && $0.dropFirst(5).first == ":" &&
                                     $0.dropFirst(8).prefix(2) == "  " },
                    "local HH:mm:ss stamp and whitespace are preserved for small bursts")
        withExtendedLifetime(subscription) {}
        print("PASS: stale/cancelled reads discarded; current duplicate delivered once; timestamped burst published once and bounded at 120")
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--crash-after-bootstrap" {
            try await crashAfterBootstrap(support: URL(fileURLWithPath: CommandLine.arguments[2]),
                                          port: Int(CommandLine.arguments[3])!, suite: CommandLine.arguments[4])
            return
        }
        var setup = PreflightState()
        try require(!setup.needsSetup, "unresolved initial checks do not flash the setup card")
        setup.hasCompletedCheck = true
        try require(setup.needsSetup, "completed checks show missing setup requirements")
        setup.engine = EngineInspection(path: "fixture", isQuarkCapable: true, mountCommand: "cmount", version: nil, problem: nil)
        setup.macFUSEReady = true
        setup.hasCredential = true
        try require(!setup.needsSetup && !setup.ready, "healthy setup stays hidden even when the mount directory needs attention")
        setup.hasCredential = false
        try require(setup.needsSetup, "logout restores the setup card")
        setup.hasCredential = true
        setup.macFUSEReady = false
        try require(setup.needsSetup, "a missing macFUSE extension restores the setup card")
        setup.macFUSEReady = true
        setup.engine = EngineInspection(path: "fixture", isQuarkCapable: true, mountCommand: "nfsmount", version: nil, problem: nil)
        try require(setup.needsSetup, "an engine without cmount is not considered fully configured")

        // Use valid, isolated test mount targets even for an external checkout.
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuarkFS-AppBehavior-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "QuarkFS.Tests.\(UUID().uuidString)"
        let mode = CommandLine.arguments.dropFirst()
        if mode.elementsEqual(["--mount-deadline"]) {
            do { try await checkMountTransactions(root: root, suite: suite + ".deadline", realtime: true) }
            catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            return
        }
        if mode.isEmpty || mode.elementsEqual(["--mount-only"]) {
            do {
                try await checkMountResponsiveness(root: root, suite: suite + ".mount")
                try await checkMountTransactions(root: root, suite: suite + ".transactions")
            } catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            if !mode.isEmpty { return }
        }
        if mode.isEmpty || mode.elementsEqual(["--save-share-only"]) {
            do { try await checkSaveShare() }
            catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            if !mode.isEmpty { return }
        }
        if mode.elementsEqual(["--login-only"]) {
            do {
                try await checkLoginRenewal(root: root, suite: suite)
                try await checkLoginDuringOtherWork(root: root, suite: suite)
                print("PASS: login handoff, cancellation before commit and sheet dismissal after commit")
            } catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            return
        }
        if mode.elementsEqual(["--diagnostics-metrics"]) {
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(credentialStore: TestCredentials(), defaults: defaults,
                                 paths: AppPaths(baseDirectory: root), updateTransport: StubUpdateTransport().makeTransport())
            let payload = (0..<512).map { "sample-\($0)" }.joined(separator: "\n")
            model.appendEngineOutput("warmup")
            var publications = 0
            let sub = model.$logs.dropFirst().sink { _ in publications += 1 }
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<8 { model.appendEngineOutput(payload) }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            withExtendedLifetime(sub) {}
            try require(model.logs.count == 120 && model.logs.last?.hasSuffix("sample-511") == true, "benchmark output verified")
            print("{\"elapsed_ms\":\(ms),\"publications\":\(publications)}")
            return
        }
        if mode.isEmpty || mode.elementsEqual(["--diagnostics-only"]) {
            do { try await checkDiagnosticGeneration(root: root, suite: suite) }
            catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            if !mode.isEmpty { return }
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--interop-only"]) {
            do { try await checkInteropRecordPublication(root: root, suite: suite) }
            catch {
                FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--lifecycle-only"]) {
            do {
                try await checkLifecycle(root: root, suite: suite)
                try await checkCancelledQuit(root: root, suite: suite)
                print("PASS: existing lifecycle / busy and unreadable quit preserve the bridge")
                try await checkUnmountOutcomes(root: root, suite: suite)
                print("PASS: existing lifecycle / delayed termination and cancelled mount")
            } catch { FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8)); exit(1) }
            return
        }
        try await checkRecordedBridgeRecovery(root: root, suite: suite)
        print("PASS: relaunch honors recorded and legacy cache profiles and preserves a live recorded bridge")
        try await checkStoppedBridgeProfileChange(root: root, suite: suite)
        print("PASS: switching a stopped balanced or performance bridge to zero-residual clears only the WebDAV cache")
        try await checkRecordedCleanupFailure(root: root, suite: suite)
        print("PASS: a recorded WebDAV cache cleanup failure leaves quit available and is retried across relaunch")
        try checkMenuBarGlyph()
        if CommandLine.arguments.dropFirst().elementsEqual(["--socket-free"]) {
            print("PASS: socket-free application behavior checks")
            return
        }

        try await checkLifecycle(root: root, suite: suite)
        try await checkInteropRecordPublication(root: root, suite: suite)
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("Support"))
        let defaults = UserDefaults(suiteName: suite)!
        let credentials = TestCredentials()
        let stubUpdates = StubUpdateTransport(tag: "v1.1.3")
        let model = AppModel(
            credentialStore: credentials,
            defaults: defaults,
            paths: paths,
            runningVersion: "1.1.3",
            openURL: { _ in },
            updateTransport: stubUpdates.makeTransport()
        )
        model.settings.mountPath = root.appendingPathComponent("Mount").path
        model.settings.infusePort = try freePort()
        model.settings.openFinderAfterMount = false
        model.settings.autoCleanup = false
        defer { defaults.removePersistentDomain(forName: suite) }

        do {
            try paths.prepare()
            let bootLeftover = paths.runtimeDirectory.appendingPathComponent(".rclone-boot-leftover.tmp")
            try Data("leftover-secret".utf8).write(to: bootLeftover)
            await model.bootstrap()
            try require(!FileManager.default.fileExists(atPath: bootLeftover.path),
                        "bootstrap removes leftover .rclone-*.tmp files from a prior crash")
            try require(model.infuseBridgeRunning && !model.isBusy, "bootstrap checks an actual HTTP response")
            try require(credentials.loadCount == 1, "credentials read once")
            try require(await anonymousConnection(port: model.settings.infusePort) != .ready,
                        "the bridge rejects requests without the WebDAV password (other users, sandboxed apps, DNS rebinding)")
            let bridgeCredentials = try model.webDAVCredentials()
            let bridgeAuthorization = bridgeCredentials.authorization
            try require(await connection(port: model.settings.infusePort, authorization: bridgeAuthorization) == .ready,
                        "the bridge accepts the generated WebDAV credentials")
            let wrongPassword = WebDAVCredentials(username: bridgeCredentials.username, password: String(repeating: "x", count: 32))
            try require(await connection(port: model.settings.infusePort, authorization: wrongPassword.authorization) != .ready,
                        "the bridge rejects a wrong WebDAV password")
            let connectionText = try model.infuseConnectionText()
            try require(connectionText.contains("用户名：\(bridgeCredentials.username)") && connectionText.contains("密码：\(bridgeCredentials.password)"),
                        "copied connection details include the WebDAV credentials")
            try require(!(ProcessInfo.processInfo.environment["RCLONE_PASS"] ?? "").contains(bridgeCredentials.password),
                        "the WebDAV password is passed only to the engine, not to the app's own environment")
            try require(try permissions(of: paths.webDAVCredentials) == 0o600, "WebDAV credentials are readable only by the user")
            let clipboard = NSPasteboard(name: NSPasteboard.Name("QuarkFS.Tests.\(UUID().uuidString)"))
            defer { clipboard.releaseGlobally() }
            model.copyInfuseConnection(to: clipboard)
            let clipboardTypes = clipboard.types ?? []
            try require(clipboard.string(forType: .string) == connectionText, "copy connection info puts the connection text on the pasteboard")
            try require(clipboardTypes.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                        && clipboardTypes.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")),
                        "the copied WebDAV password is marked concealed and transient so clipboard managers skip it")

            // A service refusal is surfaced without retrying as another client.
            _ = await get(port: model.settings.infusePort, path: "/Movies/QuarkFS-size-limit.mkv", authorization: bridgeAuthorization)
            try require(await waitUntil { model.logs.contains { $0.contains("23018") && $0.contains("QuarkFS-size-limit.mkv") } },
                        "an engine read refused by Quark (code 23018) is reported in the activity log")
            try require(model.readIssue?.contains("23018") == true && model.infuseBridgeRunning,
                        "the refused read is shown in the window and menu while the bridge keeps serving")
            try require(model.logs.filter { $0.contains("23018") }.count == 1, "repeated engine errors for one file are reported once")
            _ = await get(port: model.settings.infusePort, path: "/many-size-limits-then-expired", authorization: bridgeAuthorization)
            try require(await waitUntil { model.readIssue?.contains("登录已失效") == true && model.infuseBridgeDetail.contains("登录已失效") },
                        "an expired session is still reported after 20 other engine issues have been shown")
            let configLines = try runtimeConfigLines(paths)
            try require(configLines.first == "[quark]" && configLines.contains("type = quark")
                        && configLines.contains { $0.hasPrefix("cookie = ") }
                        && runtimeCookie(paths.runtimeConfig) == "test-only-cookie",
                        "runtime config names the quark remote and carries the obscured Keychain cookie")
            try require(try permissions(of: paths.runtimeConfig) == 0o600, "runtime config is readable only by the user")
            try require(configLines.contains("user_agent = \(RuntimeConfiguration.quarkClientUserAgent)"),
                        "WebDAV uses the 1.2.2 file request profile")
            try require(configLines.count == 4, "runtime config contains only the remote type, cookie and user agent")
            try require(model.preflight.hasCompletedCheck, "the first live preflight resolves setup visibility")
            let webDAVSample = paths.infuseCacheDirectory.appendingPathComponent("sample")
            let cacheData = Data("cache".utf8)
            try cacheData.write(to: webDAVSample)
            let oldPort = model.settings.infusePort
            let newPort = try freePort()
            await model.applyInfusePort(String(newPort))
            try require(model.infuseBridgeRunning && model.settings.infusePort == newPort, "port change restarts the bridge")
            try require(await connection(port: newPort, authorization: bridgeAuthorization) == .ready, "new port accepts WebDAV")
            try require(await connection(port: oldPort, authorization: bridgeAuthorization) != .ready, "old port is closed")
            try require(credentials.loadCount == 1, "restart reuses the credential")
            try require(!FileManager.default.fileExists(atPath: webDAVSample.path), "restart removes the previous zero-residual bridge's cache")

            let conflict = AppModel(credentialStore: TestCredentials(), defaults: UserDefaults(suiteName: suite + ".conflict")!,
                                    paths: AppPaths(baseDirectory: root.appendingPathComponent("ConflictSupport")),
                                    runningVersion: "1.1.3", openURL: { _ in }, updateTransport: StubUpdateTransport().makeTransport())
            conflict.settings.mountPath = originalSafeMount(root)
            conflict.settings.infusePort = newPort
            await conflict.bootstrap()
            let conflictPassed = !conflict.infuseBridgeRunning && !conflict.infuseBridgeActive
            _ = await conflict.shutdownNow()
            UserDefaults.standard.removePersistentDomain(forName: suite + ".conflict")
            try require(conflictPassed, "occupied WebDAV port cannot be mistaken for our running bridge")
            try require(model.infuseBridgeRunning, "port conflict must not stop the existing bridge")

            // The engine starts but its directory check fails (an expired
            // session answering 403, or a non-DAV response).
            for mode in ["403", "html"] {
                let failingPaths = AppPaths(baseDirectory: root.appendingPathComponent("FailingSupport-\(mode)"))
                try failingPaths.prepare()
                try Data(mode.utf8).write(to: failingPaths.supportDirectory.appendingPathComponent("webdav-failure-mode"))
                let failingSuite = suite + ".failing-\(mode)"
                let failing = AppModel(credentialStore: TestCredentials(), defaults: UserDefaults(suiteName: failingSuite)!,
                                       paths: failingPaths, runningVersion: "1.1.3", openURL: { _ in },
                                       updateTransport: StubUpdateTransport().makeTransport())
                failing.settings.mountPath = root.appendingPathComponent("FailingMount").path
                failing.settings.infusePort = try freePort()
                await failing.bootstrap()
                let reported = !failing.infuseBridgeRunning && !failing.infuseBridgeActive
                    && failing.infuseBridgeDetail.contains("检查") && !failing.infuseBridgeDetail.contains("已就绪")
                let listenerClosed = WebDAVHealth.isPortAvailable(failing.settings.infusePort)
                let startCount = try? String(contentsOf: failingPaths.supportDirectory.appendingPathComponent("webdav-start-count"), encoding: .utf8)
                let stopState = try? String(contentsOf: failingPaths.supportDirectory.appendingPathComponent("webdav-stop-observation"), encoding: .utf8)
                let cacheEmpty = try directoryIsEmpty(failingPaths.infuseCacheDirectory)
                _ = await failing.shutdownNow()
                UserDefaults.standard.removePersistentDomain(forName: failingSuite)
                try require(reported && listenerClosed && startCount == "1",
                            "a bridge whose directory check fails (\(mode)) is stopped and reported, never shown as ready")
                try require(stopState == "cache-present" && cacheEmpty,
                            "a bridge whose directory check fails (\(mode)) leaves its zero-residual cache empty after stopping")
            }

            // Another local service already listens on the requested port.
            let listener = try listeningSocket()
            await model.applyInfusePort(String(listener.port))
            let keptRunning = model.infuseBridgeRunning && model.settings.infusePort == newPort
            let keptServing = await connection(port: newPort, authorization: bridgeAuthorization) == .ready
            let savedPort = defaults.data(forKey: "QuarkFS.settings.v1")
                .flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }?.infusePort
            close(listener.descriptor)
            try require(keptRunning && keptServing && savedPort == newPort,
                        "an occupied port is rejected before the working bridge is stopped, and is not saved")
            try require(model.infuseBridgeDetail.contains(String(listener.port)), "the rejected port is explained")
            // A free port on which the engine still fails to serve.
            let refusedPort = try freePort()
            let refusedMarker = paths.supportDirectory.appendingPathComponent("webdav-failure-port")
            try Data(String(refusedPort).utf8).write(to: refusedMarker)
            await model.applyInfusePort(String(refusedPort))
            try FileManager.default.removeItem(at: refusedMarker)
            let rolledBackServing = await connection(port: newPort, authorization: bridgeAuthorization) == .ready
            try require(model.infuseBridgeRunning && model.settings.infusePort == newPort && rolledBackServing,
                        "a port change whose restart fails is rolled back to the working port")
            try require(model.logs.contains { $0.contains("已恢复端口 \(newPort)") }, "the rollback is explained")

            let mountSample = paths.mountCacheDirectory.appendingPathComponent("keep-me")
            try cacheData.write(to: mountSample)
            let nestedCache = paths.infuseCacheDirectory.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nestedCache, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: nestedCache.appendingPathComponent("outside"),
                                                       withDestinationURL: paths.mountCacheDirectory)
            let stopObservation = paths.supportDirectory.appendingPathComponent("webdav-stop-observation")
            try FileManager.default.removeItem(at: stopObservation)
            let unexpectedExitCount = model.logs.filter { $0.contains("连接已停止（代码") }.count
            await model.disconnectInfuseBridge()
            try require(!model.infuseBridgeActive && !model.infuseBridgeRunning, "stop updates state")
            try require(try directoryIsEmpty(paths.infuseCacheDirectory), "stop empties the zero-residual bridge cache with auto-cleanup disabled")
            try require((try? Data(contentsOf: mountSample)) == cacheData, "stop leaves the target of a nested WebDAV cache symlink intact")
            try require((try? String(contentsOf: stopObservation, encoding: .utf8)) == "cache-present",
                        "the zero-residual bridge stops before its cache is deleted")
            try require(model.logs.filter { $0.contains("连接已停止（代码") }.count == unexpectedExitCount,
                        "the deliberate stop is not reported as an unexpected bridge exit")
            try require(await connection(port: newPort, authorization: bridgeAuthorization) != .ready, "stop closes the listener")
            await model.bootstrap()
            try require(!model.infuseBridgeActive, "reopening the window does not undo an explicit stop")
            await model.restartInfuseBridge()
            try require(model.infuseBridgeRunning, "stopped bridge can restart")
            let fixtureCacheFile = paths.infuseCacheDirectory.appendingPathComponent("fixture-open-file")
            try require(FileManager.default.fileExists(atPath: fixtureCacheFile.path), "the running bridge has written to the WebDAV cache")
            guard let pid = model.infuseBridgeProcessIdentifier else {
                throw NSError(domain: "QuarkFS.BehaviorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "the running bridge needs a process identifier"])
            }
            try require(kill(pid, SIGKILL) == 0, "the test kills the running bridge")
            try require(await waitUntil {
                !model.infuseBridgeActive && model.logs.filter { $0.contains("连接已停止（代码") }.count > unexpectedExitCount
            }, "an unexpected bridge exit is reported")
            try require(try directoryIsEmpty(paths.infuseCacheDirectory), "an unexpected bridge exit empties its zero-residual cache")
            await model.restartInfuseBridge()
            try require(model.infuseBridgeRunning, "the bridge restarts after an unexpected exit")

            if ProcessInfo.processInfo.environment["QUARKFS_TEST_REAL_ENGINE_PATH"] != nil {
                let source = paths.supportDirectory.appendingPathComponent("FixtureRemote")
                try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                let sentinel = Data("local-only-mount-regression".utf8)
                try sentinel.write(to: source.appendingPathComponent("Sentinel.txt"))
                await model.mount()
                await model.mount() // Repeated clicks must not create another engine.
                try require(await waitUntil { model.status == .mounted }, "real local mount becomes ready, including bounded EBUSY retry")
                let mountedFile = URL(fileURLWithPath: model.settings.mountPath).appendingPathComponent("Sentinel.txt")
                try require(try Data(contentsOf: mountedFile) == sentinel, "the mounted local source is readable")
                let expectedAttempts = ProcessInfo.processInfo.environment["QUARKFS_TEST_BUSY_FIRST"] == "1" ? "2" : "1"
                let counter = paths.supportDirectory.appendingPathComponent("mount-attempt-count")
                try require(try String(contentsOf: counter) == expectedAttempts, "duplicate mount click is ignored and EBUSY retries only once")
                model.unmount()
                await model.mount() // Block remount until normal unmount and exit finish.
                try require(await waitUntil { model.status == .notMounted && !model.isBusy }, "unmount waits for the actual mount and owned engine to stop")
                try require(try String(contentsOf: counter) == expectedAttempts, "remount during unmount is blocked")
                await model.mount()
                try require(await waitUntil { model.status == .mounted }, "mount can restart after the previous engine has exited")
                model.unmount()
                try require(await waitUntil { model.status == .notMounted && !model.isBusy }, "second mount cleans up normally")
                let busyPaths = AppPaths(baseDirectory: root.appendingPathComponent("BusySupport"))
                try busyPaths.prepare()
                try Data("busy-always".utf8).write(to: busyPaths.supportDirectory.appendingPathComponent("mount-failure-mode"))
                let busySuite = suite + ".busy"
                let busyDefaults = UserDefaults(suiteName: busySuite)!
                defer { busyDefaults.removePersistentDomain(forName: busySuite) }
                let busyModel = AppModel(credentialStore: TestCredentials(), defaults: busyDefaults, paths: busyPaths,
                                         runningVersion: "1.1.3", openURL: { _ in },
                                         updateTransport: StubUpdateTransport().makeTransport())
                busyModel.settings.mountPath = root.appendingPathComponent("BusyMount").path
                busyModel.settings.openFinderAfterMount = false
                for cycle in 1...3 {
                    await busyModel.mount()
                    try require(await waitUntil {
                        if case .failed(let detail) = busyModel.status {
                            return detail.contains("macFUSE") && !busyModel.mountOperationInProgress
                        }
                        return false
                    }, "immediate stderr EBUSY retains its precise diagnosis after exit")
                    let attempts = try String(contentsOf: busyPaths.supportDirectory.appendingPathComponent("mount-attempt-count"))
                    try require(attempts == String(cycle * 2), "a persistent EBUSY retries at most once per user request")
                }
                try require(await busyModel.shutdownNow(), "persistent failure leaves no mount or owned process")
                print("PASS: real local macFUSE mount/read/unmount/remount, repeated-click exclusion and bounded EBUSY recovery across six immediate failures")
            }

            let originalMount = model.settings.mountPath
            await model.applyMountPath(paths.supportDirectory.path)
            try require(model.settings.mountPath == originalMount, "application data cannot become the mount directory")
            await model.applyInfusePort("70000")
            try require(model.settings.infusePort == newPort, "invalid port is rejected")
            try cacheData.write(to: webDAVSample)
            try FileManager.default.removeItem(at: stopObservation)
            let bridgeBeforeCleanup = model.infuseBridgeProcessIdentifier
            await model.clearCache()
            try require(model.infuseBridgeRunning, "cache cleanup restarts the bridge")
            try require(!FileManager.default.fileExists(atPath: paths.infuseCacheDirectory.appendingPathComponent("sample").path), "cache data is removed after stopping the process")
            try require((try? String(contentsOf: stopObservation, encoding: .utf8)) == "cache-present",
                        "the serving bridge is stopped before its cache is deleted")
            try require(bridgeBeforeCleanup != nil && model.infuseBridgeProcessIdentifier != nil
                        && model.infuseBridgeProcessIdentifier != bridgeBeforeCleanup,
                        "cache cleanup replaces the bridge process instead of keeping the old one")

            try cacheData.write(to: webDAVSample)
            model.settings.profile = .balanced
            await model.persistSettings()
            try require(model.infuseBridgeRunning && !FileManager.default.fileExists(atPath: webDAVSample.path),
                        "switching profiles cleans the cache of the outgoing zero-residual bridge")
            for profile in [CacheProfile.balanced, .performance] {
                model.settings.profile = profile
                if !model.infuseBridgeRunning { await model.restartInfuseBridge() }
                try require(model.infuseBridgeRunning && EngineProcessRecord.load(from: paths.webDAVEngineRecord)?.cacheProfile == profile,
                            "the \(profile.rawValue) bridge is serving")
                try cacheData.write(to: webDAVSample)
                await model.disconnectInfuseBridge()
                try require(!model.infuseBridgeActive && (try? Data(contentsOf: webDAVSample)) == cacheData,
                            "stop preserves the \(profile.rawValue) bridge cache")
            }
            model.settings.profile = .zeroResidual
            await model.persistSettings()
            try require(!model.infuseBridgeActive && (try directoryIsEmpty(paths.infuseCacheDirectory)),
                        "the zero-residual profile clears the manually stopped bridge's cache before it is restarted")
            await model.restartInfuseBridge()
            try require(model.infuseBridgeRunning && EngineProcessRecord.load(from: paths.webDAVEngineRecord)?.cacheProfile == .zeroResidual,
                        "the zero-residual bridge is serving again")

            try await checkCancelledQuit(root: root, suite: suite)
            try await checkLoginRenewal(root: root, suite: suite)
            try await checkLoginDuringOtherWork(root: root, suite: suite)
            try await checkUnmountOutcomes(root: root, suite: suite)
            try await checkRelaunchAfterCrash(root: root, suite: suite)
            try await checkRelaunchAfterCrash(root: root, suite: suite, loggedOut: true)
            try await checkRunningBridgeCleanupFailure(root: root, suite: suite)
            try await checkUpdateLifecycle(root: root, suite: suite)

            let forgetLeftover = paths.runtimeDirectory.appendingPathComponent(".rclone-forget-leftover.tmp")
            try Data("leftover-secret".utf8).write(to: forgetLeftover)
            try cacheData.write(to: webDAVSample)
            await model.forgetCredential()
            try require(!model.infuseBridgeActive && !model.preflight.hasCredential, "logout stops the bridge")
            try require(try directoryIsEmpty(paths.infuseCacheDirectory), "logout empties the zero-residual bridge cache")
            try require(model.preflight.needsSetup, "logout refreshes the visible setup requirement")
            try require(!FileManager.default.fileExists(atPath: paths.runtimeConfig.path), "logout removes runtime credentials")
            try require(!FileManager.default.fileExists(atPath: forgetLeftover.path),
                        "logout removes leftover .rclone-*.tmp files alongside rclone.conf")
            model.cookieInput = "replacement-test-only-cookie"
            await model.saveCookie()
            try require(model.infuseBridgeRunning && credentials.loadCount == 2, "new login invalidates cached credentials")
            try require(runtimeCookie(paths.runtimeConfig) == "replacement-test-only-cookie",
                        "the runtime config uses the cookie of the new login")
            model.cookieInput = "second-test-only-cookie"
            await model.saveCookie() // A login without logging out first.
            try require(model.infuseBridgeRunning && credentials.loadCount == 3,
                        "a login while still logged in re-reads the new credential instead of the cached one")
            try require(runtimeCookie(paths.runtimeConfig) == "second-test-only-cookie",
                        "a login while still logged in writes the new cookie to the runtime config")
            let quitLeftover = paths.runtimeDirectory.appendingPathComponent(".rclone-quit-leftover.tmp")
            try Data("leftover-secret".utf8).write(to: quitLeftover)
            try cacheData.write(to: webDAVSample)
            try cacheData.write(to: mountSample)
            try FileManager.default.removeItem(at: stopObservation)
            // Keep the zero-residual process running under settings that skip whole-cache cleanup on quit.
            model.settings.profile = .balanced
            try require(await model.shutdownNow(), "application can shut down cleanly")
            try require(await connection(port: newPort, authorization: bridgeAuthorization) != .ready, "quit leaves no listener")
            try require((try? String(contentsOf: stopObservation, encoding: .utf8)) == "cache-present",
                        "quit stops the running bridge while its cache is still present")
            try require((try? Data(contentsOf: mountSample)) == cacheData,
                        "quit leaves the mount cache intact with the whole-cache policy disabled")
            try require(try directoryIsEmpty(paths.infuseCacheDirectory), "stopping the zero-residual bridge on quit empties its cache")
            try require(!FileManager.default.fileExists(atPath: paths.runtimeConfig.path), "quit removes runtime credentials")
            try require(!FileManager.default.fileExists(atPath: quitLeftover.path),
                        "quit removes leftover .rclone-*.tmp files alongside rclone.conf")
            try require(UpdateChecker.liveTransportConstructionCount == 0 && UpdateChecker.liveTransportCallCount == 0,
                        "no live update transport may be constructed or called during application behavior checks")
            print("PASS: application startup, readiness, WebDAV authentication, runtime config, read-error reporting, port change and rollback, stop/restart, crash recovery, window reopening, profile-specific cache cleanup and symlink containment, cancelled quit, login during other work, unmount outcomes, update checks, logout/login and shutdown")
        } catch {
            _ = await model.shutdownNow()
            throw error
        }
    }

    /// A quit that cannot unmount is cancelled; the WebDAV bridge must keep
    /// serving rather than being stopped before the mount was checked.
    @MainActor static func checkCancelledQuit(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("FakeSystemSupport"))
        try paths.prepare()
        let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
        let defaultsSuite = suite + ".fake-system"
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let model = AppModel(credentialStore: TestCredentials(), defaults: UserDefaults(suiteName: defaultsSuite)!,
                             paths: paths, system: fake.services, runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("FakeMount").path
        model.settings.infusePort = try freePort()
        model.settings.openFinderAfterMount = false
        do {
            await model.bootstrap()
            try require(model.infuseBridgeRunning, "fake-system model starts its bridge")
            let authorization = try model.webDAVCredentials().authorization
            let port = model.settings.infusePort

            // A local player keeps the mounted volume busy.
            try fake.addQuarkMount(at: model.settings.mountPath)
            try fake.set(fake.busyMarker, true)
            await model.refreshPreflight()
            try require(model.hasActiveMount, "the fake Quark mount is adopted")
            let busyQuit = await model.shutdownNow()
            let servingAfterBusyQuit = await connection(port: port, authorization: authorization) == .ready
            try require(!busyQuit && model.infuseBridgeRunning && servingAfterBusyQuit,
                        "a quit cancelled by a busy mount leaves the WebDAV bridge serving")

            // The mount table cannot be read.
            try fake.set(fake.unreadableMarker, true)
            let unreadableQuit = await model.shutdownNow()
            let servingAfterUnreadableQuit = await connection(port: port, authorization: authorization) == .ready
            try require(!unreadableQuit && model.infuseBridgeRunning && servingAfterUnreadableQuit,
                        "a quit cancelled by an unreadable mount table leaves the WebDAV bridge serving")

            try fake.set(fake.unreadableMarker, false)
            try fake.set(fake.busyMarker, false)
            await model.refreshPreflight()
            try require(await model.shutdownNow(), "the quit succeeds once the mount is released")
            try require(WebDAVHealth.isPortAvailable(port) && !model.infuseBridgeRunning, "the completed quit stops the bridge")
            try require(!FileManager.default.fileExists(atPath: paths.runtimeConfig.path), "the completed quit removes runtime credentials")
        } catch {
            try? fake.set(fake.unreadableMarker, false)
            try? fake.set(fake.busyMarker, false)
            try? Data().write(to: fake.table)
            _ = await model.shutdownNow()
            throw error
        }
    }

    /// A scan confirmed on the phone while another operation runs must not be
    /// dropped silently with the login sheet left waiting.
    @MainActor static func checkLoginDuringOtherWork(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("LoginRaceSupport"))
        try paths.prepare()
        let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
        let credentials = TestCredentials()
        let defaultsSuite = suite + ".login-race"
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let model = AppModel(credentialStore: credentials, defaults: UserDefaults(suiteName: defaultsSuite)!,
                             paths: paths, system: fake.services, runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("LoginRaceMount").path
        model.settings.infusePort = try freePort()
        do {
            await model.bootstrap()
            try require(model.infuseBridgeRunning, "login-race model starts its bridge")

            // The mount table is briefly unreadable when the scan completes.
            try fake.set(fake.unreadableMarker, true)
            await model.refreshPreflight()
            model.showingLogin = true
            let acceptedWhileUnknown = await model.saveCookieFromQR("unsaved-test-only-cookie")
            var explained = false
            if case .failed(let detail) = model.status { explained = detail.contains("登录") }
            try require(!acceptedWhileUnknown && explained && credentials.current == "test-only-cookie",
                        "a login that cannot be saved now is reported instead of being dropped silently")
            try fake.set(fake.unreadableMarker, false)
            await model.refreshPreflight()

            // Cache cleanup is still running when the scan completes.
            try Data().write(to: paths.supportDirectory.appendingPathComponent("webdav-slow-stop"))
            let cleanup = Task { await model.clearCache() }
            try require(await waitUntil { model.isBusy }, "cache cleanup is in progress")
            let acceptedAfterWaiting = await model.saveCookieFromQR("qr-test-only-cookie")
            await cleanup.value
            try FileManager.default.removeItem(at: paths.supportDirectory.appendingPathComponent("webdav-slow-stop"))
            try require(acceptedAfterWaiting && credentials.current == "qr-test-only-cookie" && !model.showingLogin,
                        "a login completed during cache cleanup is saved once the cleanup finishes")
            try require(model.infuseBridgeRunning, "the bridge runs with the new login")
            // saveCredential dismisses the sheet after committing. Simulate
            // QRLoginView.onDisappear cancelling its task at precisely this point.
            model.showingLogin = true
            let committed = Task { await model.saveCookieFromQR("sheet-dismiss-test-only-cookie") }
            try require(await waitUntil { !model.showingLogin }, "successful credential save dismisses the sheet")
            committed.cancel()
            let saved = await committed.value
            try require(saved && credentials.current == "sheet-dismiss-test-only-cookie" && model.infuseBridgeRunning,
                        "dismissal after commit must not cancel the new bridge")

            // A dismissed sheet cancels its QR task. A cancellation before
            // commit must not replace the account, even after cleanup.
            let busy = Task { await model.clearCache() }
            try require(await waitUntil { model.isBusy }, "second cache cleanup starts")
            let cancelled = Task { await model.saveCookieFromQR("never-commit-fixture") }
            cancelled.cancel()
            let acceptedWhenCancelled = await cancelled.value
            await busy.value
            try require(!acceptedWhenCancelled && credentials.current == "sheet-dismiss-test-only-cookie" && model.infuseBridgeRunning,
                        "a cancelled login must not modify credentials or the live bridge")

            try require(await model.shutdownNow(), "login-race model shuts down")
        } catch {
            try? fake.set(fake.unreadableMarker, false)
            _ = await model.shutdownNow()
            throw error
        }
    }

    /// An app whose engines renew the login, as `EngineFixture.py` plays it.
    @MainActor private final class RenewalRig {
        let paths: AppPaths, credentials: TestCredentials, fake: FakeSystem, model: AppModel, root: URL
        private let suite: String
        init(_ root: URL, _ suite: String, _ name: String, _ cookie: String = "a=1; b=1; c=1", retry: Duration = .seconds(60)) throws {
            self.root = root.appendingPathComponent("Renewal-" + name)
            self.suite = suite + ".renewal-" + name
            paths = AppPaths(baseDirectory: self.root.appendingPathComponent("Support"))
            try paths.prepare()
            fake = try FakeSystem(supportDirectory: paths.supportDirectory)
            credentials = TestCredentials(cookie)
            var services = fake.services
            services.loginTiming.retryDelay = retry
            model = AppModel(credentialStore: credentials, defaults: UserDefaults(suiteName: self.suite)!, paths: paths, system: services,
                             runningVersion: "1.1.3", openURL: { _ in }, updateTransport: StubUpdateTransport().makeTransport())
            model.settings.mountPath = self.root.appendingPathComponent("Mount").path
            model.settings.infusePort = try freePort()
            model.settings.openFinderAfterMount = false
            model.settings.automaticUpdateCheck = false
        }
        func file(_ name: String) -> URL { paths.supportDirectory.appendingPathComponent(name) }
        func tell(_ marker: String, _ text: String) throws { try Data(text.utf8).write(to: file(marker), options: .atomic) }
        func renew(_ marker: String, _ cookie: String) throws { try tell(marker, try RcloneObscure.obscure(cookie)) }
        func mount() async throws {
            await model.mount()
            try require(await waitUntil { model.status == .mounted }, "the simulated mount is ready: \(model.status)")
        }
        var mountPID: String? { try? String(contentsOf: file("fake-mount-started"), encoding: .utf8) }
        /// What is left of the engines' configurations.
        var configurations: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: paths.runtimeDirectory.path)) ?? []).filter { $0.contains("rclone") }
        }
        /// All text that the app or its engines have left, and what the window shows.
        func traces() throws -> String {
            var text = model.logs.joined(separator: "\n") + "\(model.status)" + model.infuseBridgeDetail + (model.readIssue ?? "")
            for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
            where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                text += url.lastPathComponent + String(decoding: try Data(contentsOf: url), as: UTF8.self)
            }
            return text
        }
        func end() async {
            try? Data().write(to: fake.table)
            _ = await model.shutdownNow()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    @MainActor static func checkLoginRenewal(root: URL, suite: String) async throws {
        func with(_ rig: RenewalRig, _ body: (RenewalRig) async throws -> Void) async throws {
            do { try await body(rig) } catch { await rig.end(); throw error }
            await rig.end()
        }
        func seconds(_ body: () async throws -> Void) async rethrows -> Double {
            let start = ContinuousClock.now
            try await body()
            return start.duration(to: .now) / .seconds(1)
        }

        // From both engines into the Keychain, and into the next engine.
        try await with(RenewalRig(root, suite, "engines", "a=secret-1; b=secret-1; c=secret-1")) { rig in
            let model = rig.model, credentials = rig.credentials, paths = rig.paths
            await model.bootstrap()
            try await rig.mount()
            try require(runtimeCookie(paths.runtimeConfig) == "a=secret-1; b=secret-1; c=secret-1" && runtimeCookie(paths.mountRuntimeConfig) == runtimeCookie(paths.runtimeConfig),
                        "each engine has a configuration of its own")
            let bridge = model.infuseBridgeProcessIdentifier, mount = rig.mountPID
            try rig.renew("webdav-renew", "a=secret-2; b=secret-1; c=secret-1")
            try require(await waitUntil { credentials.current == "a=secret-2; b=secret-1; c=secret-1" }, "a renewal of WebDAV is stored")
            try rig.renew("mount-renew", "a=secret-1; b=secret-2; c=secret-1")
            try require(await waitUntil { credentials.current == "a=secret-2; b=secret-2; c=secret-1" }, "a renewal of the disk does not undo it")
            try rig.renew("webdav-renew", "a=secret-3; b=secret-1; c=secret-1")
            try require(await waitUntil { credentials.current == "a=secret-3; b=secret-2; c=secret-1" }, "nor the other way round")
            try require(bridge != nil && model.infuseBridgeProcessIdentifier == bridge && rig.mountPID == mount && model.status == .mounted
                        && (try String(contentsOf: rig.file("webdav-start-count"), encoding: .utf8)) == "1", "both engines run on")
            try require(model.logs.filter { $0.contains("登录信息已更新并保存") }.count == 1, "the run log says it once a minute")

            try rig.renew("webdav-renew-on-stop", "a=secret-3; b=secret-1; c=secret-4")
            await model.disconnectInfuseBridge()
            try require(await waitUntil { credentials.current == "a=secret-3; b=secret-2; c=secret-4" }, "the last renewal before the stop is read")
            try require(rig.configurations == [paths.mountRuntimeConfig.lastPathComponent], "the stopped engine leaves nothing, the other one keeps its file: \(rig.configurations)")
            await model.restartInfuseBridge()
            try require(model.infuseBridgeRunning && runtimeCookie(paths.runtimeConfig) == "a=secret-3; b=secret-2; c=secret-4", "the next engine starts with all of it")

            // Refused: both engines live on, with their files.
            try fake(rig, busy: true)
            try require(await model.shutdownNow() == false && rig.configurations.count == 2, "a refused quit clears nothing: \(rig.configurations)")
            try fake(rig, busy: false)
            try rig.renew("webdav-renew", "a=secret-5; b=secret-2; c=secret-4")
            try require(await waitUntil { credentials.current == "a=secret-5; b=secret-2; c=secret-4" }, "and renewals still arrive")
            await model.refreshPreflight()

            // Killed right after a renewal, long before the next look at the file.
            try RuntimeConfiguration.write(obscuredCookie: RcloneObscure.obscure("a=secret-5; b=secret-6; c=secret-4"), to: paths.runtimeConfig)
            guard let pid = model.infuseBridgeProcessIdentifier else { throw POSIXError(.ESRCH) }
            kill(pid, SIGKILL)
            try require(await waitUntil { !model.infuseBridgeActive && credentials.current == "a=secret-5; b=secret-6; c=secret-4" }, "an engine that has crashed is read too")
            try rig.renew("mount-renew-on-stop", "a=secret-7; b=secret-2; c=secret-1")
            model.unmount()
            try require(await waitUntil { model.status == .notMounted && credentials.current == "a=secret-7; b=secret-6; c=secret-4" }, "so is the disk after unmounting: \(model.status)")
            try require(rig.configurations.isEmpty, "\(rig.configurations)")

            await model.restartInfuseBridge()
            try await rig.mount()
            try rig.renew("webdav-renew-on-stop", "a=secret-7; b=secret-8; c=secret-4")
            try rig.renew("mount-renew-on-stop", "a=secret-7; b=secret-6; c=secret-8")
            try require(await model.shutdownNow() && credentials.current == "a=secret-7; b=secret-8; c=secret-8", "a quit waits for the last of both")
            try require(rig.configurations.isEmpty, "a quit leaves no configuration: \(rig.configurations)")
            try require(try rig.traces().contains("engine-arguments") && !rig.traces().contains("secret-"), "no login in the run log, the engines' arguments or a file")
            let obscured = try rig.traces().components(separatedBy: CharacterSet(charactersIn: " \n\"=")).contains { (try? RcloneObscure.reveal($0))?.contains("secret-") == true }
            try require(!obscured, "nor in the engine's form")
        }
        print("PASS: login renewals of both engines reach the Keychain and the next engine, also the last ones before a stop, a crash and a quit")

        // An engine that fails at once leaves no login, and neither do killed ones of an earlier run.
        try await with(RenewalRig(root, suite, "leftovers")) { rig in
            for name in ["rclone.conf", "rclone.conf12", "rclone.conf.old3", "rclone-mount.conf", "rclone-mount.conf4", "rclone-mount.conf.old5"] {
                try Data("left".utf8).write(to: rig.paths.runtimeDirectory.appendingPathComponent(name))
            }
            await rig.model.bootstrap()
            try require(rig.configurations == ["rclone.conf"] && runtimeCookie(rig.paths.runtimeConfig) != nil, "the launch clears both: \(rig.configurations)")
            try Data().write(to: rig.fake.table.deletingLastPathComponent().appendingPathComponent("fake-mount-busy"))
            await rig.model.mount()
            try require(await waitUntil { if case .failed = rig.model.status { return !rig.model.mountOperationInProgress && !rig.model.isBusy }; return false }, "the mount fails")
            try require(rig.configurations == ["rclone.conf"], "a failed mount clears its own only: \(rig.configurations)")
        }

        // A Keychain that does not take it.
        try await with(RenewalRig(root, suite, "failures", retry: .milliseconds(500))) { rig in
            let model = rig.model, credentials = rig.credentials
            await model.bootstrap()
            credentials.answer(errSecIO)
            try rig.renew("webdav-renew", "a=2; b=1; c=1")
            try require(await waitUntil { model.loginSaveIssue == .willRetry }, "the window knows")
            try require(await waitUntil { model.loginSaveIssue == .needsAttention }, "after the second try too")
            try await Task.sleep(for: .milliseconds(1200))
            try require(credentials.updateCount == 2 && credentials.current == "a=1; b=1; c=1" && !model.logs.contains { $0.contains("已更新并保存") }, "one retry, and the old login stays: \(credentials.updateCount)")
            credentials.answer(errSecSuccess)
            model.retryLoginSave()
            try require(await waitUntil { model.loginSaveIssue == nil && credentials.current == "a=2; b=1; c=1" }, "the user can try again")
            credentials.answer(errSecUserCanceled)
            try rig.renew("webdav-renew", "a=3; b=1; c=1")
            try require(await waitUntil { model.loginSaveIssue == .needsAttention }, "refused")
            try rig.renew("webdav-renew", "a=4; b=1; c=1")
            try await Task.sleep(for: .milliseconds(1800))
            await model.restartInfuseBridge()
            try require(credentials.updateCount == 4 && runtimeCookie(rig.paths.runtimeConfig) == "a=4; b=1; c=1", "nobody is asked again, and the engine still gets the newest: \(credentials.updateCount)")
            try require(await model.saveCookieFromQR("a=5"), "a new sign-in")
            try require(model.loginSaveIssue == nil && credentials.current == "a=5" && runtimeCookie(rig.paths.runtimeConfig) == "a=5", "settles it")
        }
        print("PASS: a renewal that cannot be stored is kept, tried once more, and not again after a refusal")

        // macOS holds a write: an account change gives up in time, and is not overtaken.
        try await with(RenewalRig(root, suite, "accounts")) { rig in
            let model = rig.model, credentials = rig.credentials
            await model.bootstrap()
            let gate = credentials.hold()
            try rig.renew("webdav-renew", "a=2; b=1; c=1")
            try require(await waitUntil { credentials.updateCount == 1 }, "a write is held")
            let bridge = model.infuseBridgeProcessIdentifier
            var isSaved = true
            let signIn = await seconds { isSaved = await model.saveCookieFromQR("a=new") }
            try require(!isSaved && signIn < 8 && model.status == .failed("钥匙串正在等待确认，请先处理系统弹窗再试"), "the sign-in says so in time: \(signIn), \(model.status)")
            try require(credentials.current == "a=1; b=1; c=1" && model.infuseBridgeRunning && !model.isBusy, "and everything is as before")
            let signOut = await seconds { await model.forgetCredential() }
            try require(signOut < 8 && credentials.current == "a=1; b=1; c=1" && model.infuseBridgeRunning && model.status == .failed("钥匙串正在等待确认，请先处理系统弹窗再试"), "so does signing out: \(signOut)")
            try require(bridge != nil && model.infuseBridgeProcessIdentifier == bridge && (try String(contentsOf: rig.file("webdav-start-count"), encoding: .utf8)) == "1", "and playback goes on")
            credentials.release(gate)
            try require(await waitUntil { credentials.current == "a=2; b=1; c=1" }, "the held write ends")
            try require(await model.saveCookieFromQR("a=new"), "now it works")
            try await Task.sleep(for: .milliseconds(1500))
            try require(credentials.current == "a=new" && runtimeCookie(rig.paths.runtimeConfig) == "a=new", "nothing of the old account comes later")

            // The engine renews the old account while it is being replaced.
            try rig.renew("webdav-renew-on-stop", "a=late; d=late")
            try require(await model.saveCookieFromQR("a=third"), "signed in again")
            try rig.renew("webdav-renew", "a=fourth")
            try require(await waitUntil { credentials.current == "a=fourth" }, "only the new account is renewed: \(credentials.current ?? "")")
            try rig.renew("webdav-renew-on-stop", "a=late; d=late")
            await model.forgetCredential()
            try RuntimeConfiguration.write(obscuredCookie: RcloneObscure.obscure("a=later"), to: rig.paths.runtimeConfig)
            try await Task.sleep(for: .milliseconds(1500))
            try require(credentials.current == nil && !model.infuseBridgeActive, "after signing out nothing brings the login back")
        }
        try await with(RenewalRig(root, suite, "slow-quit")) { rig in
            await rig.model.bootstrap()
            let gate = rig.credentials.hold()
            try rig.renew("webdav-renew-on-stop", "a=2; b=1; c=1")
            let answer = Task {
                _ = await waitUntil { rig.credentials.updateCount == 1 }
                try? await Task.sleep(for: .milliseconds(700))
                rig.credentials.release(gate)
            }
            let hasQuit = await rig.model.shutdownNow()
            try require(hasQuit && rig.credentials.current == "a=2; b=1; c=1", "a quit waits for a write that takes a moment: \(rig.credentials.current ?? "")")
            await answer.value
        }
        try await with(RenewalRig(root, suite, "stuck-quit")) { rig in
            await rig.model.bootstrap()
            let gate = rig.credentials.hold()
            try rig.renew("webdav-renew-on-stop", "a=2; b=1; c=1")
            var hasQuit = false
            let quit = await seconds { hasQuit = await rig.model.shutdownNow() }
            rig.credentials.release(gate)
            try require(hasQuit && quit < 8 && rig.credentials.updateCount == 1 && rig.configurations.isEmpty, "a quit does not wait for macOS for ever: \(quit)")
        }
        print("PASS: sign-in, sign-out and quit are bounded while the Keychain waits, and an old account never comes back")

        // What the window can say about a login that has ended, and about slow reads.
        try await with(RenewalRig(root, suite, "state")) { rig in
            let model = rig.model
            await model.bootstrap()
            try await rig.mount()
            try rig.tell("webdav-says", "NOTICE: QuarkFS slow read: bps=120000")
            try require(await waitUntil { model.isReadingSlowly } && model.readIssue == nil, "reads are slow, which is no failure")
            try rig.tell("mount-says", "NOTICE: QuarkFS slow read: bps=130000")
            try await Task.sleep(for: .milliseconds(1500))
            try rig.tell("webdav-says", "NOTICE: QuarkFS read recovered: bps=900000")
            try await Task.sleep(for: .milliseconds(1500))
            try require(model.isReadingSlowly, "the other engine still is")
            model.unmount()
            try require(await waitUntil { model.status == .notMounted && !model.isReadingSlowly }, "not after it has stopped")
            try rig.tell("webdav-says", "NOTICE: QuarkFS slow read: bps=120000")
            try require(await waitUntil { model.isReadingSlowly }, "slow again")

            try rig.tell("webdav-says", "ERROR : x.mkv: quark content http_status=401")
            try await Task.sleep(for: .milliseconds(1500))
            try require(!model.isLoginExpired && model.readIssue == nil && model.infuseBridgeDetail.hasPrefix("已就绪"), "the login is good, although a link was refused: \(model.readIssue ?? ""), \(model.infuseBridgeDetail)")
            try rig.tell("webdav-says", "ERROR : x.mkv: quark HTTP error: http_status=401 status=401")
            try require(await waitUntil { model.isLoginExpired } && model.readIssue == "夸克登录已失效，请在“组件与账号”中重新扫码", "until an engine says otherwise: \(model.readIssue ?? "")")
            try rig.renew("webdav-renew", "a=bad; b=1; c=1")
            try await Task.sleep(for: .milliseconds(1500))
            try require(rig.credentials.current == "a=1; b=1; c=1", "its renewals are worth nothing")
            model.showingLogin = true
            try require(await model.saveCookieFromQR("a=new") && !model.showingLogin && !model.isLoginExpired && !model.isReadingSlowly && model.infuseBridgeRunning, "scanning again, without signing out, settles both")
            try rig.tell("webdav-says", "ERROR : x.mkv: quark HTTP error: http_status=401 status=401")
            try require(await waitUntil { model.isLoginExpired }, "ended again")
            await model.disconnectInfuseBridge()
            try require(model.isLoginExpired, "also when no engine runs")
            try await rig.mount()
            try await Task.sleep(for: .milliseconds(1500))
            try require(model.isLoginExpired, "a disk that appears proves nothing")
            model.unmount()
            try require(await waitUntil { model.status == .notMounted } && model.isLoginExpired, "nor does its end")
            await model.restartInfuseBridge()
            try require(model.infuseBridgeRunning && !model.isLoginExpired, "until one has listed the drive")
        }
        print("PASS: an expired login stays until the next sign-in or an engine that has listed the drive, slow reads go with their engine")
    }

    @MainActor private static func fake(_ rig: RenewalRig, busy: Bool) throws { try rig.fake.set(rig.fake.busyMarker, busy) }

    /// The engine's termination can be processed after unmount() has already
    /// finished, for example while macFUSE helpers still hold its output open.
    /// A deliberate unmount or cancel must still end as 未挂载.
    @MainActor static func checkUnmountOutcomes(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("UnmountSupport"))
        try paths.prepare()
        let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
        let neverReady = paths.supportDirectory.appendingPathComponent("fake-mount-never-ready")
        try Data().write(to: paths.supportDirectory.appendingPathComponent("fake-mount-pipe-holder"))
        let defaultsSuite = suite + ".unmount"
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let model = AppModel(credentialStore: TestCredentials(), defaults: UserDefaults(suiteName: defaultsSuite)!,
                             paths: paths, system: fake.services, runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("UnmountMount").path
        model.settings.infusePort = try freePort()
        model.settings.openFinderAfterMount = false
        do {
            await model.bootstrap()
            try require(model.preflight.ready, "fake-system model is ready to mount")

            // Cancel a mount that has not appeared yet.
            try Data().write(to: neverReady)
            let started = paths.supportDirectory.appendingPathComponent("fake-mount-started")
            await model.mount()
            try require(await waitUntil { model.status == .mounting && FileManager.default.fileExists(atPath: started.path) },
                        "the simulated mount starts")
            model.unmount()
            try require(await waitUntil { !model.isBusy && model.status != .unmounting }, "the cancel finishes")
            try await Task.sleep(for: .milliseconds(2500))
            try require(model.status == .notMounted && !model.mountOperationInProgress,
                        "cancelling a starting mount ends as not mounted, not as an engine failure")

            // A normal mount and unmount.
            try FileManager.default.removeItem(at: neverReady)
            await model.mount()
            try require(await waitUntil { model.status == .mounted }, "the simulated mount becomes ready")
            try require(try runtimeConfigLines(paths, mount: true).contains("user_agent = \(RuntimeConfiguration.quarkClientUserAgent)"),
                        "Finder uses the same 1.2.2 file request profile as WebDAV")
            model.unmount()
            try require(await waitUntil { !model.isBusy && model.status != .unmounting }, "the unmount finishes")
            try await Task.sleep(for: .milliseconds(2500))
            try require(model.status == .notMounted && !model.hasActiveMount,
                        "a completed unmount ends as not mounted")
            try require(await model.shutdownNow(), "unmount model shuts down")
        } catch {
            try? Data().write(to: fake.table)
            _ = await model.shutdownNow()
            throw error
        }
    }

    /// Use a child process to model exited and still-owned records without listeners.
    @MainActor static func checkRecordedBridgeRecovery(root: URL, suite: String) async throws {
        let cases: [(name: String, recorded: CacheProfile?, current: CacheProfile, running: Bool, clears: Bool)] = [
            ("recorded-zero", .zeroResidual, .balanced, false, true),
            ("legacy-zero", nil, .zeroResidual, false, true),
            ("legacy-balanced", nil, .balanced, false, false),
            ("recorded-balanced", .balanced, .zeroResidual, false, false),
            ("recorded-performance", .performance, .zeroResidual, false, false),
            ("still-running", .zeroResidual, .zeroResidual, true, false)
        ]
        for scenario in cases {
            let paths = AppPaths(baseDirectory: root.appendingPathComponent("RecordedBridge-\(scenario.name)"))
            try paths.prepare()
            let sample = paths.infuseCacheDirectory.appendingPathComponent("leftover")
            let sampleData = Data("recorded cache".utf8)
            try sampleData.write(to: sample)

            let engine = Process()
            engine.executableURL = URL(fileURLWithPath: "/bin/sleep")
            engine.arguments = ["30"]
            try engine.run()
            defer {
                if engine.isRunning { engine.terminate() }
                engine.waitUntilExit()
            }
            guard let record = EngineProcessRecord(runningProcess: engine.processIdentifier, cacheProfile: scenario.recorded) else {
                throw NSError(domain: "QuarkFS.BehaviorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "the fixture needs a process record"])
            }
            try record.save(to: paths.webDAVEngineRecord)
            if scenario.recorded == nil {
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.webDAVEngineRecord)) as? [String: Any]
                try require(json != nil && json?["cacheProfile"] == nil, "the legacy process record omits cacheProfile")
            }
            if !scenario.running {
                engine.terminate()
                engine.waitUntilExit()
            }

            let credentials = TestCredentials()
            if !scenario.running { try credentials.delete() }
            let defaultsSuite = suite + "." + scenario.name
            let defaults = UserDefaults(suiteName: defaultsSuite)!
            defer { defaults.removePersistentDomain(forName: defaultsSuite) }
            let model = cacheCheckModel(root: root, paths: paths, defaults: defaults, credentials: credentials,
                                        profile: scenario.current)
            await model.bootstrap()
            try require(!model.infuseBridgeActive && model.infuseBridgeProcessIdentifier == nil,
                        "recovery of \(scenario.name) does not start a new bridge")
            if scenario.clears {
                try require(try directoryIsEmpty(paths.infuseCacheDirectory), "recovery of \(scenario.name) clears the recorded cache")
            } else {
                try require((try? Data(contentsOf: sample)) == sampleData, "recovery of \(scenario.name) keeps the recorded cache")
            }
            if scenario.running {
                try require(model.preflight.hasCredential && model.preflight.engine.isQuarkCapable,
                            "the still-running case could otherwise start the bridge")
                let startCount = paths.supportDirectory.appendingPathComponent("webdav-start-count")
                try require(engine.isRunning && EngineProcessRecord.load(from: paths.webDAVEngineRecord) == record
                            && !FileManager.default.fileExists(atPath: startCount.path)
                            && model.infuseBridgeDetail.contains("尚未停止"),
                            "recovery preserves the live recorded engine and reports why a replacement did not start")
            } else {
                try require(!FileManager.default.fileExists(atPath: paths.webDAVEngineRecord.path),
                            "recovery removes the exited process record for \(scenario.name)")
            }
        }
    }

    @MainActor static func checkStoppedBridgeProfileChange(root: URL, suite: String) async throws {
        for profile in [CacheProfile.balanced, .performance] {
            let paths = AppPaths(baseDirectory: root.appendingPathComponent("StoppedBridge-\(profile.rawValue)"))
            let defaultsSuite = suite + ".stopped-" + profile.rawValue
            let defaults = UserDefaults(suiteName: defaultsSuite)!
            defer { defaults.removePersistentDomain(forName: defaultsSuite) }
            let credentials = TestCredentials()
            try credentials.delete()
            let model = cacheCheckModel(root: root, paths: paths, defaults: defaults, credentials: credentials, profile: profile)
            await model.bootstrap()
            await model.persistSettings()
            let cacheData = Data("retained cache".utf8)
            let mountSample = paths.mountCacheDirectory.appendingPathComponent("sample")
            try cacheData.write(to: mountSample)
            try cacheData.write(to: paths.infuseCacheDirectory.appendingPathComponent("sample"))
            try require(!model.infuseBridgeActive, "the \(profile.rawValue) bridge is stopped before changing profile")
            model.settings.profile = .zeroResidual
            await model.persistSettings()
            try require(!model.infuseBridgeActive && (try directoryIsEmpty(paths.infuseCacheDirectory)),
                        "switching the stopped \(profile.rawValue) bridge to zero-residual empties its cache without starting it")
            try require((try? Data(contentsOf: mountSample)) == cacheData, "the profile change leaves mount cache intact")
        }
    }

    /// Entirely local. Each case has its own support directory, account-free engine, synthetic
    /// mount table, update transport and ephemeral port; never touch the installed service.
    @MainActor private static func checkLifecycle(root: URL, suite: String) async throws {
        var failures: [String] = []
        for scenario in ["cold listener", "released despite nonzero exit", "unavailable unmount tool", "rotated diagnostics", "exact busy code", "cancelled graceful stop", "listener identity", "conditional engine discovery"] {
            let paths = AppPaths(baseDirectory: root.appendingPathComponent("lifecycle-" + scenario))
            try paths.prepare()
            let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
            let suiteName = suite + "." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let model = AppModel(credentialStore: TestCredentials(), defaults: defaults, paths: paths,
                                 system: fake.services, runningVersion: "1.2.2", openURL: { _ in },
                                 updateTransport: StubUpdateTransport().makeTransport())
            model.settings.mountPath = root.appendingPathComponent("mount-" + scenario).path
            model.settings.profile = .balanced
            model.settings.autoCleanup = false
            model.settings.automaticUpdateCheck = false
            let port = try freePort()
            model.settings.infusePort = port
            do {
                switch scenario {
                case "cold listener":
                    try Data().write(to: paths.supportDirectory.appendingPathComponent("fixture-delayed-bind"))
                    await model.bootstrap()
                    try require(model.infuseBridgeRunning && model.infuseBridgeProcessIdentifier != nil,
                                "3.2-second cold bind must not be reported as a failed startup")
                    try require(await model.shutdownNow() && WebDAVHealth.isPortAvailable(port),
                                "delayed engine stops and releases its own port")
                case "released despite nonzero exit", "unavailable unmount tool":
                    // Use the synthetic mount without bootstrapping an engine.
                    try fake.addQuarkMount(at: model.settings.mountPath)
                    await model.refreshPreflight()
                    if scenario == "released despite nonzero exit" {
                        try "#!/bin/zsh\n: > '\(fake.table.path)'\nexit 1\n".write(to: fake.services.unmount, atomically: false, encoding: .utf8)
                        try require(await model.shutdownNow(), "a verified released volume may quit despite a racing nonzero umount result")
                    } else {
                        try FileManager.default.removeItem(at: fake.services.unmount)
                        try require(!(await model.shutdownNow()), "an unavailable unmount tool must not authorize cleanup or exit")
                        guard case .failed(let detail) = model.status else {
                            throw NSError(domain: "QuarkFS.Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing unmount tool gives no recovery status"])
                        }
                        try require(model.hasActiveMount && detail.contains("卸载") && model.logs.last?.contains("卸载") == true,
                                    "the still-mounted volume is preserved and a failed command has a visible diagnostic")
                    }
                case "rotated diagnostics":
                    let log = paths.logFile
                    let old = "old generation\n"
                    try Data(old.utf8).write(to: log)
                    let diagnostics = MountAttemptDiagnostics(logFile: log)
                    try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
                    try Data("mount_macfuse: resource busy\n".utf8).write(to: log)
                    try require(MountAttemptDiagnostics.isBusyFailure(output: diagnostics.text),
                                "the first complete line of a longer replacement log belongs to this mount attempt")
                case "listener identity":
                    let sock = try listeningSocket(listenForConnections: false)
                    var open = true
                    defer { if open { close(sock.descriptor) } }
                    let record = try requireRecord(getpid())
                    try require(!record.ownsLoopbackListener(port: sock.port), "bound without LISTEN is not ready")
                    try require(listen(sock.descriptor, 4) == 0 && record.ownsLoopbackListener(port: sock.port),
                                "the owner of the exact loopback listener is recognized")
                    let child = Process()
                    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
                    child.arguments = ["20"]
                    try child.run()
                    defer { if child.isRunning { child.terminate() } }
                    let childRecord = try requireRecord(child.processIdentifier)
                    let childClaimsPort = childRecord.ownsLoopbackListener(port: sock.port)
                    _ = await ProcessRunner.stop(child)
                    try require(!childClaimsPort, "another live recorded PID is not the owner")
                    var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
                    legacy["startMicroseconds"] = record.startMicroseconds ^ 1
                    let stale = try JSONDecoder().decode(EngineProcessRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
                    try require(!stale.ownsLoopbackListener(port: sock.port), "a PID match with the wrong start time is not the owner")
                    close(sock.descriptor)
                    open = false
                    try require(!record.ownsLoopbackListener(port: sock.port), "closed socket is not a listener")
                case "conditional engine discovery":
                    let tool = paths.supportDirectory.appendingPathComponent("discovery-tool")
                    let calls = paths.supportDirectory.appendingPathComponent("discovery-calls")
                    let fallback = paths.supportDirectory.appendingPathComponent("need-fallback")
                    let script = """
                    #!/bin/sh
                    printf '%s\\n' "$*" >> '\(calls.path)'
                    case "$*" in
                      version) echo fixture-version;;
                      'help backends') echo quark;;
                      'cmount --help') test ! -f '\(fallback.path)';;
                      'nfsmount --help') exit 0;;
                      *) exit 1;;
                    esac
                    """
                    try script.write(to: tool, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
                    let normal = EngineLocator.inspect(tool)
                    let probes = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
                    try require(normal.mountCommand == "cmount" && probes.count == 3 && !probes.contains("nfsmount --help"),
                                "do not run an unused fallback after discovering cmount (3 subprocesses instead of 4)")
                    try Data().write(to: calls)
                    try Data().write(to: fallback)
                    let alternate = EngineLocator.inspect(tool)
                    let alternateCalls = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
                    try require(alternate.mountCommand == "nfsmount" && alternateCalls.last == "nfsmount --help" && alternateCalls.count == 4,
                                "when cmount is absent, the existing nfsmount fallback is still inspected")
                case "cancelled graceful stop":
                    let started = paths.supportDirectory.appendingPathComponent("child-started")
                    let finished = paths.supportDirectory.appendingPathComponent("child-cleaned")
                    let script = #"""
                    import signal, sys, time
                    from pathlib import Path
                    def stop(*_):
                        time.sleep(0.35)
                        Path(sys.argv[2]).touch()
                        sys.exit(0)
                    signal.signal(signal.SIGTERM, stop)
                    Path(sys.argv[1]).touch()
                    while True: time.sleep(0.05)
                    """#
                    let child = Process()
                    child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    child.arguments = ["-c", script, started.path, finished.path]
                    try child.run()
                    defer { if child.isRunning { child.terminate() } }
                    try require(await waitUntil { FileManager.default.fileExists(atPath: started.path) }, "fixture process started")
                    let stopped = await Task {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return await ProcessRunner.stop(child)
                    }.value
                    try require(stopped && FileManager.default.fileExists(atPath: finished.path),
                                "caller cancellation must not skip the child’s graceful cleanup period or force SIGKILL early")
                default:
                    try require(!MountAttemptDiagnostics.isBusyFailure(output: "mount_macfuse: error 160") &&
                                !MountAttemptDiagnostics.isBusyFailure(output: "mount_macfuse: error: 168"),
                                "only errno 16, not unrelated longer error numbers, schedules a busy retry")
                    try require(MountAttemptDiagnostics.isBusyFailure(output: "mount_macfuse: error: 16 (busy)"),
                                "the genuine errno 16 still schedules a busy retry")
                }
                print("PASS: lifecycle / \(scenario)")
            } catch {
                failures.append("\(scenario): \(error.localizedDescription)")
                print("FAIL: lifecycle / \(scenario): \(error.localizedDescription)")
            }
            try? Data().write(to: fake.table)
            _ = await model.shutdownNow()
        }
        try require(failures.isEmpty, failures.joined(separator: "; "))
    }

    @MainActor private static func checkInteropRecordPublication(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("PlayerState"))
        try paths.prepare()
        let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
        let defaultsName = suite + ".record-publication"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let port = try freePort()
        let model = AppModel(credentialStore: TestCredentials(), defaults: defaults, paths: paths,
                             system: fake.services, runningVersion: "1.2.2", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.infusePort = port
        model.settings.mountPath = root.appendingPathComponent("SyntheticMount").path
        model.settings.profile = .balanced
        model.settings.autoCleanup = false
        model.settings.automaticUpdateCheck = false
        let marker = paths.webDAVEngineRecord.appendingPathComponent("fixture-only.txt")
        try FileManager.default.createDirectory(at: paths.webDAVEngineRecord, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: marker)
        do {
            await model.bootstrap()
            try require(!model.infuseBridgeActive && !model.infuseBridgeRunning && model.infuseBridgeProcessIdentifier == nil,
                        "unpublished record stops the child instead of announcing readiness")
            try require(model.infuseBridgeDetail.contains("进程记录") && WebDAVHealth.isPortAvailable(port),
                        "UI explains the record failure and releases the fixture port")
            try require((try? Data(contentsOf: marker)) == Data("keep".utf8), "stop/recovery never recursively deletes an unexpected directory")
            try FileManager.default.removeItem(at: paths.webDAVEngineRecord) // This test's private fixture directory.
            await model.restartInfuseBridge()
            let record = EngineProcessRecord.load(from: paths.webDAVEngineRecord)
            let hints = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.webDAVEngineRecord)) as? [String: Any]
            try require(model.infuseBridgeRunning && record?.pid == model.infuseBridgeProcessIdentifier && hints?["listenerPort"] as? Int == port && hints?["version"] as? String == "1.2.2"
                        && hints?["maxConcurrentStreams"] as? Int == 1 && hints?["supportsRangeKeepAlive"] == nil,
                        "retry publishes the real child, bound port, version and conservative advisory stream limit")
            try require(await model.shutdownNow() && !FileManager.default.fileExists(atPath: paths.webDAVEngineRecord.path)
                        && WebDAVHealth.isPortAvailable(port), "orderly stop retires the published record and listener")
        } catch {
            _ = await model.shutdownNow()
            throw error
        }
        print("PASS: player record write failure, non-destructive cleanup, restart, metadata and shutdown (5 checks)")
    }


    @MainActor private static func cacheCheckModel(root: URL, paths: AppPaths, defaults: UserDefaults,
                                                   credentials: TestCredentials, profile: CacheProfile = .zeroResidual,
                                                   port: Int = 49152) -> AppModel {
        let model = AppModel(credentialStore: credentials, defaults: defaults, paths: paths,
                             runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("BridgeCacheCheckMount").path
        model.settings.infusePort = port
        model.settings.profile = profile
        model.settings.autoCleanup = false
        model.settings.automaticUpdateCheck = false
        return model
    }

    @MainActor static func checkRecordedCleanupFailure(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("RecordedCleanupFailure"))
        try paths.prepare()
        let lockedCache = paths.infuseCacheDirectory.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: lockedCache, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedCache.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedCache.path) }

        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: "/bin/sleep")
        engine.arguments = ["30"]
        try engine.run()
        defer {
            if engine.isRunning { engine.terminate() }
            engine.waitUntilExit()
        }
        guard let record = EngineProcessRecord(runningProcess: engine.processIdentifier, cacheProfile: .zeroResidual) else {
            throw NSError(domain: "QuarkFS.BehaviorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "the cleanup failure fixture needs a process record"])
        }
        try record.save(to: paths.webDAVEngineRecord)
        engine.terminate()
        engine.waitUntilExit()

        let credentials = TestCredentials()
        try credentials.delete()
        let defaultsSuite = suite + ".recorded-cleanup-failure"
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let failureMessage = "无法清理本机连接缓存"
        let first = cacheCheckModel(root: root, paths: paths, defaults: UserDefaults(suiteName: defaultsSuite)!,
                                    credentials: credentials, profile: .balanced)
        await first.bootstrap()
        try require(first.bridgeCacheCleanupIssue != nil && first.logs.filter { $0.contains(failureMessage) }.count == 1,
                    "a recorded cache cleanup failure is visible and logged once")
        try require(await first.shutdownNow(), "quit proceeds with a pending WebDAV cache cleanup")

        let second = cacheCheckModel(root: root, paths: paths, defaults: UserDefaults(suiteName: defaultsSuite)!,
                                     credentials: credentials, profile: .balanced)
        await second.bootstrap()
        try require(second.bridgeCacheCleanupIssue != nil && second.logs.filter { $0.contains(failureMessage) }.count == 1,
                    "relaunch retries the pending cache cleanup once and shows its failure")
        try require(FileManager.default.fileExists(atPath: lockedCache.path), "failed cleanup leaves the inaccessible cache in place")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedCache.path)
        await second.restartInfuseBridge()
        try require(!second.infuseBridgeActive && second.bridgeCacheCleanupIssue == nil,
                    "successful retry clears the warning while the logged-out bridge stays stopped")
        try require(try directoryIsEmpty(paths.infuseCacheDirectory), "successful retry removes the remaining cache")
    }

    @MainActor static func checkRunningBridgeCleanupFailure(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("RunningCleanupFailure"))
        let defaultsSuite = suite + ".running-cleanup-failure"
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let port = try freePort()
        let credentials = TestCredentials()
        let first = cacheCheckModel(root: root, paths: paths, defaults: UserDefaults(suiteName: defaultsSuite)!,
                                    credentials: credentials, port: port)
        let lockedCache = paths.infuseCacheDirectory.appendingPathComponent("locked")
        let failureMessage = "无法清理本机连接缓存"
        do {
            await first.bootstrap()
            try require(first.infuseBridgeRunning, "the bridge serves before testing a cleanup failure on quit")
            try FileManager.default.createDirectory(at: lockedCache, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedCache.path)
            // Leave the original zero-residual engine running and suppress whole-cache cleanup.
            first.settings.profile = .balanced
            try require(await first.shutdownNow(), "quit still succeeds if stopping the active bridge cannot empty its cache")
            try require(!first.infuseBridgeActive && WebDAVHealth.isPortAvailable(port), "quit closes the active bridge's listener")
            try require(first.bridgeCacheCleanupIssue != nil && first.logs.filter { $0.contains(failureMessage) }.count == 1,
                        "quit exposes the deletion failure once")
            try require(!first.logs.contains { $0.contains("连接已停止（代码") },
                        "quit after failed cleanup does not report a deliberate stop as an unexpected exit")
        } catch {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedCache.path)
            _ = await first.shutdownNow()
            throw error
        }

        let second = cacheCheckModel(root: root, paths: paths, defaults: UserDefaults(suiteName: defaultsSuite)!,
                                     credentials: credentials, port: port)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedCache.path) }
        do {
            await second.bootstrap()
            try require(second.bridgeCacheCleanupIssue != nil && second.logs.filter { $0.contains(failureMessage) }.count == 1,
                        "the next launch retries the failed cleanup once and keeps its warning visible")
            try require(second.logs.filter { $0.contains("本机连接缓存重试清理失败，已启动连接") && $0.contains("60 秒") }.count == 1,
                        "the log records the fallback to the engine's 60-second maximum idle time")
            let authorization = try second.webDAVCredentials().authorization
            let health = await connection(port: port, authorization: authorization)
            try require(second.infuseBridgeRunning && health == .ready,
                        "the bridge serves authenticated requests after a failed cleanup retry")
            try require(FileManager.default.fileExists(atPath: lockedCache.path), "the inaccessible cache is still present")

            await second.forgetCredential()
            try require(credentials.current == nil && !second.preflight.hasCredential && !second.infuseBridgeActive,
                        "sign-out stops the bridge and deletes the credential despite failed cleanup")
            try require(WebDAVHealth.isPortAvailable(port) && !FileManager.default.fileExists(atPath: paths.runtimeConfig.path),
                        "sign-out closes the listener and removes runtime credentials after failed cleanup")
            try require(second.bridgeCacheCleanupIssue != nil && second.logs.filter { $0.contains(failureMessage) }.count == 2,
                        "sign-out exposes its own cleanup failure once")
            try require(!second.logs.contains { $0.contains("连接已停止（代码") },
                        "sign-out after failed cleanup does not report a deliberate stop as an unexpected exit")
        } catch {
            _ = await second.shutdownNow()
            throw error
        }
        print("PASS: quit and sign-out proceed after WebDAV cleanup fails, and the next start retries once and serves despite another failure")
    }

    /// Runs in a child process: start the bridge, then die like a crash or a
    /// force quit, leaving the WebDAV engine running without its app.
    @MainActor static func crashAfterBootstrap(support: URL, port: Int, suite: String) async throws {
        try require((1024...65535).contains(port) && port != 8686, "the crash helper must use a fixture port")
        let paths = AppPaths(baseDirectory: support)
        let model = AppModel(credentialStore: TestCredentials(), defaults: UserDefaults(suiteName: suite)!,
                             paths: paths, runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = support.deletingLastPathComponent().appendingPathComponent("CrashMount").path
        model.settings.infusePort = port
        await model.bootstrap()
        guard model.infuseBridgeRunning, let pid = model.infuseBridgeProcessIdentifier else { exit(3) }
        try Data("leftover cache".utf8).write(to: paths.infuseCacheDirectory.appendingPathComponent("crash-cache-sample"))
        try Data(String(pid).utf8).write(to: support.appendingPathComponent("crash-helper-engine"))
        kill(getpid(), SIGKILL)
    }

    /// After a crash the engine keeps serving the port; the next launch must
    /// stop that leftover engine instead of reporting the port as occupied.
    @MainActor static func checkRelaunchAfterCrash(root: URL, suite: String, loggedOut: Bool = false) async throws {
        let support = root.appendingPathComponent(loggedOut ? "LoggedOutCrashSupport" : "CrashSupport")
        let port = try freePort()
        let defaultsSuite = suite + (loggedOut ? ".crash-logged-out" : ".crash")
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        helper.arguments = ["--crash-after-bootstrap", support.path, String(port), defaultsSuite]
        try helper.run()
        helper.waitUntilExit()
        let recorded = try? String(contentsOf: support.appendingPathComponent("crash-helper-engine"), encoding: .utf8)
        guard let leftover = recorded.flatMap({ Int32($0) }) else {
            throw NSError(domain: "QuarkFS.BehaviorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "crash helper did not start its bridge"])
        }
        defer { kill(leftover, SIGKILL) } // Never leave the fixture behind, even when a check fails.
        try require(helper.terminationReason == .uncaughtSignal && kill(leftover, 0) == 0,
                    "the crashed app left its WebDAV engine running")

        let relaunchCredentials = TestCredentials()
        if loggedOut { try relaunchCredentials.delete() }
        let paths = AppPaths(baseDirectory: support)
        let cacheSample = paths.infuseCacheDirectory.appendingPathComponent("crash-cache-sample")
        try require(FileManager.default.fileExists(atPath: cacheSample.path), "the fixture left cache data behind when it crashed")
        let model = AppModel(credentialStore: relaunchCredentials, defaults: UserDefaults(suiteName: defaultsSuite)!,
                             paths: paths, runningVersion: "1.1.3", openURL: { _ in },
                             updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("CrashMount").path
        model.settings.infusePort = port
        model.settings.autoCleanup = false
        if loggedOut { model.settings.profile = .balanced }
        await model.bootstrap()
        if loggedOut {
            // The leftover engine still holds the old cookie in memory; a
            // relaunch without a login must stop it, not leave it serving.
            let stopped = await waitUntil { kill(leftover, 0) != 0 }
            let startCount = try? String(contentsOf: support.appendingPathComponent("webdav-start-count"), encoding: .utf8)
            let notStarted = !model.infuseBridgeActive && startCount == "1"
            let cacheEmpty = try directoryIsEmpty(paths.infuseCacheDirectory)
            _ = await model.shutdownNow()
            try require(stopped, "a relaunch while logged out still stops the leftover engine of the crashed app")
            try require(notStarted, "a relaunch while logged out does not start a new bridge")
            try require(cacheEmpty, "a relaunch while logged out cleans the crashed bridge's zero-residual cache under a different current profile")
            return
        }
        let recovered = model.infuseBridgeRunning && model.infuseBridgeProcessIdentifier != leftover
            && model.logs.contains { $0.contains("遗留") }
        let leftoverStopped = await waitUntil { kill(leftover, 0) != 0 }
        let cacheAtReplacementStart = try? String(contentsOf: support.appendingPathComponent("webdav-crash-cache-at-start"), encoding: .utf8)
        _ = await model.shutdownNow()
        try require(recovered, "a relaunch after a crash recovers the port held by the app's own leftover engine")
        try require(leftoverStopped, "the leftover engine is stopped, not left serving beside the new one")
        try require(cacheAtReplacementStart == "cache-missing", "a relaunch after a crash cleans the previous zero-residual bridge's cache before the replacement starts")
    }

    /// Menu-bar glyph mapping covers every MountStatus case plus read issues,
    /// builds accurate VoiceOver labels, caches 22x22 pt template images, keeps
    /// cut-outs transparent beside solid ink, and differentiates all four states.
    @MainActor static func checkMenuBarGlyph() throws {
        let allStatuses: [(MountStatus, MenuBarGlyphState, String, String)] = [
            (.notMounted, .idle, "QuarkFS · 未挂载", "QuarkFS · 未挂载 · 需要处理"),
            (.mounting, .busy, "QuarkFS · 正在挂载", "QuarkFS · 正在挂载 · 需要处理"),
            (.unmounting, .busy, "QuarkFS · 正在卸载", "QuarkFS · 正在卸载 · 需要处理"),
            (.mounted, .mounted, "QuarkFS · 已挂载", "QuarkFS · 已挂载 · 需要处理"),
            (.failed("err"), .attention, "QuarkFS · 需要处理", "QuarkFS · 需要处理")
        ]
        for (status, expectedState, normalLabel, readIssueLabel) in allStatuses {
            try require(MenuBarGlyphState.from(status: status, hasReadIssue: false) == expectedState,
                        "status \(status) maps to \(expectedState)")
            try require(MenuBarGlyphState.from(status: status, hasReadIssue: true) == .attention,
                        "status \(status) with read issue maps to attention")
            try require(MenuBarGlyph.accessibilityLabel(for: status, hasReadIssue: false) == normalLabel,
                        "accessibility label for \(status) must be \(normalLabel)")
            try require(MenuBarGlyph.accessibilityLabel(for: status, hasReadIssue: true) == readIssueLabel,
                        "accessibility label for \(status) with read issue must be \(readIssueLabel)")
        }

        var bitmaps: [MenuBarGlyphState: Data] = [:]
        for state in MenuBarGlyphState.allCases {
            let image = MenuBarGlyph.image(for: state)
            try require(image === MenuBarGlyph.image(for: state), "menu-bar glyph \(state) must be cached")
            try require(image.isTemplate, "menu-bar glyph \(state) must be a template image")
            try require(image.size == NSSize(width: 22, height: 22), "menu-bar glyph \(state) must be 22x22 pt")

            // Rasterize at 2x into an RGBA bitmap and verify ink coverage, positive controls & transparent cut-outs.
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 44, pixelsHigh: 44,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            rep.size = NSSize(width: 22, height: 22)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22))
            NSGraphicsContext.restoreGraphicsState()

            var opaquePixels = 0
            var alphaBytes: [UInt8] = []
            alphaBytes.reserveCapacity(44 * 44)
            for y in 0..<44 {
                for x in 0..<44 {
                    let alpha = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    alphaBytes.append(UInt8(min(255, max(0, Int((alpha * 255).rounded())))))
                    if alpha > 0.5 { opaquePixels += 1 }
                }
            }
            try require(opaquePixels > 100, "menu-bar glyph \(state) draws visible strokes")
            bitmaps[state] = Data(alphaBytes)

            switch state {
            case .idle:
                // Positive control on drive top stroke (11, 13) -> (22, 26) and LED dot (15.4, 16) -> (31, 32).
                let strokeAlpha = rep.colorAt(x: 22, y: 26)?.alphaComponent ?? 0
                let ledAlpha = rep.colorAt(x: 31, y: 32)?.alphaComponent ?? 0
                try require(strokeAlpha > 0.9 && ledAlpha > 0.9, "idle glyph draws opaque drive stroke and LED")
            case .busy:
                // Positive control on centre dot (11, 16) -> (22, 32) and stream curve (11.1, 9.5) -> (22, 19).
                let centerDotAlpha = rep.colorAt(x: 22, y: 32)?.alphaComponent ?? 0
                let streamAlpha = rep.colorAt(x: 22, y: 19)?.alphaComponent ?? 0
                try require(centerDotAlpha > 0.9 && streamAlpha > 0.9, "busy glyph draws opaque stream and dots")
            case .mounted:
                // Cut-outs: slot (8.45, 16) -> (17, 32) and LED (15.4, 16) -> (31, 32).
                // Positive controls right beside cut-outs on solid drive body: (8.45, 13.8) -> (17, 28) and (13.0, 16) -> (26, 32).
                let slotAlpha = rep.colorAt(x: 17, y: 32)?.alphaComponent ?? 1
                let ledAlpha = rep.colorAt(x: 31, y: 32)?.alphaComponent ?? 1
                let bodyAboveSlot = rep.colorAt(x: 17, y: 28)?.alphaComponent ?? 0
                let bodyBetween = rep.colorAt(x: 26, y: 32)?.alphaComponent ?? 0
                try require(slotAlpha < 0.05 && ledAlpha < 0.05 && bodyAboveSlot > 0.9 && bodyBetween > 0.9,
                            "mounted drive cut-outs must be transparent beside opaque solid body")
            case .attention:
                // Cut-outs: stem (17, 15.6) -> (34, 31), dot (17, 18.75) -> (34, 37), clear ring (12.4, 16.6) -> (25, 33).
                // Positive controls on badge disc beside '!' at (14.5, 16.6) -> (29, 33) and (19.5, 16.6) -> (39, 33).
                let stemAlpha = rep.colorAt(x: 34, y: 31)?.alphaComponent ?? 1
                let dotAlpha = rep.colorAt(x: 34, y: 37)?.alphaComponent ?? 1
                let ringAlpha = rep.colorAt(x: 25, y: 33)?.alphaComponent ?? 1
                let discLeft = rep.colorAt(x: 29, y: 33)?.alphaComponent ?? 0
                let discRight = rep.colorAt(x: 39, y: 33)?.alphaComponent ?? 0
                try require(stemAlpha < 0.05 && dotAlpha < 0.05 && ringAlpha < 0.05 && discLeft > 0.9 && discRight > 0.9,
                            "attention badge cut-outs and clear ring must be transparent beside opaque badge disc")
            }
        }

        let states = MenuBarGlyphState.allCases
        for i in 0..<states.count {
            for j in (i + 1)..<states.count {
                try require(bitmaps[states[i]] != bitmaps[states[j]],
                            "menu-bar glyphs \(states[i]) and \(states[j]) must differ visually")
            }
        }
    }

    /// Automatic update checks persist their toggle and record without touching
    /// the WebDAV bridge, announce each version once across restarts, and never
    /// leak response bodies into the activity log.
    @MainActor static func checkUpdateLifecycle(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("UpdateSupport"))
        try paths.prepare()
        let defaultsSuite = suite + ".updates"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        // Seed legacy settings without `automaticUpdateCheck`: must decode to true.
        let mountPath = root.appendingPathComponent("UpdateMount").path
        let port = try freePort()
        let legacyJSON = """
        {"mountPath":"\(mountPath)","profile":"zeroResidual","autoCleanup":true,"cleanupDelaySeconds":60,"openFinderAfterMount":false,"infusePort":\(port)}
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "QuarkFS.settings.v1")

        var now = Date(timeIntervalSince1970: 1_764_000_000)
        var openedURLs: [URL] = []
        let stub = StubUpdateTransport(tag: "v1.2.0", body: "secret-release-body-marker")

        let first = AppModel(
            credentialStore: TestCredentials(),
            defaults: defaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { now },
            openURL: { openedURLs.append($0) },
            updateTransport: stub.makeTransport()
        )
        do {
            try require(first.settings.automaticUpdateCheck == true,
                        "legacy settings without automaticUpdateCheck decode with automatic checks enabled")
            await first.bootstrap()
            try require(first.infuseBridgeRunning, "update-check test model starts its bridge")
            try require(await waitUntil { first.automaticUpdateBanner?.version == "1.2.0" },
                        "automatic check at launch announces a newer release once")
            try require(first.logs.contains { $0.contains("更新检查：发现新版本 1.2.0") },
                        "finished update check writes one summary line to the activity log")
            try require(!first.logs.contains { $0.contains("secret-release-body-marker") },
                        "activity log never includes the response body")

            // Toggling automaticUpdateCheck must persist and never restart the WebDAV bridge.
            let startCountFile = paths.supportDirectory.appendingPathComponent("webdav-start-count")
            let startsBeforeToggle = try Int(String(contentsOf: startCountFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
            let pidBeforeToggle = first.infuseBridgeProcessIdentifier
            first.settings.automaticUpdateCheck = false
            await first.persistSettings()
            let savedOff = defaults.data(forKey: "QuarkFS.settings.v1")
                .flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }?.automaticUpdateCheck
            first.settings.automaticUpdateCheck = true
            await first.persistSettings()
            let savedOn = defaults.data(forKey: "QuarkFS.settings.v1")
                .flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }?.automaticUpdateCheck
            let startsAfterToggle = try Int(String(contentsOf: startCountFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
            try require(savedOff == false && savedOn == true,
                        "automaticUpdateCheck toggle persists across saves")
            try require(startsBeforeToggle == startsAfterToggle && first.infuseBridgeProcessIdentifier == pidBeforeToggle && first.infuseBridgeRunning,
                        "toggling automaticUpdateCheck must not restart the WebDAV bridge or touch the engine")

            // One-shot update card focus resets after consumption (U5).
            try require(!first.pendingUpdateCardFocus && !first.consumeUpdateCardFocus(),
                        "update card focus starts inactive")
            first.requestUpdateCardFocus()
            try require(first.pendingUpdateCardFocus && first.consumeUpdateCardFocus()
                        && !first.pendingUpdateCardFocus && !first.consumeUpdateCardFocus(),
                        "update card focus is one-shot and never replays on later window openings")

            // Dismissing the banner hides it.
            first.dismissAutomaticUpdateBanner()
            try require(first.automaticUpdateBanner == nil, "dismissing the automatic update banner hides it")
            try require(await first.shutdownNow(), "first update-check model shuts down cleanly")
        } catch {
            _ = await first.shutdownNow()
            throw error
        }

        // Immediate relaunch within 24h (no new check): remembers 1.2.0 in card/menu
        // without re-showing the automatic banner (C3).
        let rememberedCalls = stub.callCount
        let remembered = AppModel(
            credentialStore: TestCredentials(),
            defaults: defaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { now },
            openURL: { openedURLs.append($0) },
            updateTransport: stub.makeTransport()
        )
        try require(remembered.availableUpdate?.version == "1.2.0" && remembered.automaticUpdateBanner == nil,
                    "relaunch restores the last known newer release without re-showing the banner")
        try require(stub.callCount == rememberedCalls, "restoring known release requires no network call")

        // Launching as the upgraded version 1.2.0 drops the saved known release (C3).
        let upgradedDefaultsSuite = suite + ".updates-upgraded"
        let upgradedDefaults = UserDefaults(suiteName: upgradedDefaultsSuite)!
        defer { upgradedDefaults.removePersistentDomain(forName: upgradedDefaultsSuite) }
        if let savedUpdateData = defaults.data(forKey: "QuarkFS.update.v1") {
            upgradedDefaults.set(savedUpdateData, forKey: "QuarkFS.update.v1")
        }
        let upgraded = AppModel(
            credentialStore: TestCredentials(),
            defaults: upgradedDefaults,
            paths: paths,
            runningVersion: "1.2.0",
            updateClock: { now },
            openURL: { _ in },
            updateTransport: stub.makeTransport()
        )
        try require(upgraded.availableUpdate == nil && upgraded.updateResult == nil,
                    "saved newer release is dropped once the running version reaches it")

        // Tampered saved releases (external URL, non-newer version, or invalid version) must be dropped on init.
        let tamperedCases: [(name: String, version: String, url: String)] = [
            ("external-url", "1.9.0", "https://evil.example/007xf/QuarkFS/releases/tag/v1.9.0"),
            ("older-version", "1.0.0", "https://github.com/007xf/QuarkFS/releases/tag/v1.0.0"),
            ("invalid-version", "not-a-version", "https://github.com/007xf/QuarkFS/releases/tag/v1.9.0")
        ]
        for tampered in tamperedCases {
            let tamperedSuite = suite + ".tampered-\(tampered.name)"
            let tamperedDefaults = UserDefaults(suiteName: tamperedSuite)!
            defer { tamperedDefaults.removePersistentDomain(forName: tamperedSuite) }
            let record = UpdateRecord(
                lastCheck: now,
                latestKnownRelease: .init(version: tampered.version, pageURL: tampered.url, publishedAt: now)
            )
            tamperedDefaults.set(try JSONEncoder().encode(record), forKey: "QuarkFS.update.v1")
            let checked = AppModel(
                credentialStore: TestCredentials(),
                defaults: tamperedDefaults,
                paths: paths,
                runningVersion: "1.1.3",
                updateClock: { now },
                openURL: { _ in },
                updateTransport: stub.makeTransport()
            )
            let reloadedRecord = tamperedDefaults.data(forKey: "QuarkFS.update.v1")
                .flatMap { try? JSONDecoder().decode(UpdateRecord.self, from: $0) }
            try require(checked.availableUpdate == nil && checked.updateResult == nil
                        && reloadedRecord?.latestKnownRelease == nil,
                        "tampered saved release (\(tampered.name)) must be dropped and purged from defaults")
        }

        // Known newer release stays available in card/menu even after a subsequent offline failure.
        let rememberedFailStub = StubUpdateTransport(tag: "v1.2.0")
        rememberedFailStub.setFailOffline(true)
        let rememberedFailSuite = suite + ".remembered-fail"
        let rememberedFailDefaults = UserDefaults(suiteName: rememberedFailSuite)!
        defer { rememberedFailDefaults.removePersistentDomain(forName: rememberedFailSuite) }
        if let savedUpdateData = defaults.data(forKey: "QuarkFS.update.v1") {
            rememberedFailDefaults.set(savedUpdateData, forKey: "QuarkFS.update.v1")
        }
        let rememberedFail = AppModel(
            credentialStore: TestCredentials(),
            defaults: rememberedFailDefaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { now },
            openURL: { _ in },
            updateTransport: rememberedFailStub.makeTransport()
        )
        await rememberedFail.checkForUpdatesManually()
        try require(rememberedFail.updateResult == .couldNotCheck(.offline)
                    && rememberedFail.availableUpdate?.version == "1.2.0",
                    "remembered newer release remains available in card and menu when a later check fails offline")

        // Restart with the same UserDefaults 25 hours later: 1.2.0 was already announced,
        // so the automatic check runs again without re-showing the banner.
        now = now.addingTimeInterval(25 * 60 * 60)
        let callsBeforeSecond = stub.callCount
        let second = AppModel(
            credentialStore: TestCredentials(),
            defaults: defaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { now },
            openURL: { openedURLs.append($0) },
            updateTransport: stub.makeTransport()
        )
        do {
            await second.bootstrap()
            try require(await waitUntil { stub.callCount > callsBeforeSecond && second.updateResult != nil },
                        "restarted model runs the due automatic update check")
            try require(second.automaticUpdateBanner == nil,
                        "an already-announced version does not show the automatic banner again after restart")
            try require(await second.shutdownNow(), "second update-check model shuts down cleanly")
        } catch {
            _ = await second.shutdownNow()
            throw error
        }

        // A newer release 1.3.0 another 25 hours later DOES announce again, and opening
        // its release page validates the URL and dismisses the banner.
        now = now.addingTimeInterval(25 * 60 * 60)
        stub.setRelease(tag: "v1.3.0", body: "third-release")
        let third = AppModel(
            credentialStore: TestCredentials(),
            defaults: defaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { now },
            openURL: { openedURLs.append($0) },
            updateTransport: stub.makeTransport()
        )
        do {
            await third.bootstrap()
            try require(await waitUntil { third.automaticUpdateBanner?.version == "1.3.0" },
                        "a newer release after an announced version shows the automatic banner again")
            if let release = third.automaticUpdateBanner {
                third.openReleasePage(release)
            }
            try require(third.automaticUpdateBanner == nil
                        && openedURLs.last?.absoluteString == "https://github.com/007xf/QuarkFS/releases/tag/v1.3.0",
                        "opening the release page opens the validated GitHub URL and dismisses the banner")
            try require(await third.shutdownNow(), "third update-check model shuts down cleanly")
        } catch {
            _ = await third.shutdownNow()
            throw error
        }

        // Switch off = no automatic request at launch, at a tick, or at wake (T4);
        // turning the switch on with a stale lastCheck evaluates promptly (C4).
        let offSuite = suite + ".updates-off"
        let offDefaults = UserDefaults(suiteName: offSuite)!
        defer { offDefaults.removePersistentDomain(forName: offSuite) }
        let offSettings = AppSettings(mountPath: mountPath, openFinderAfterMount: false, infusePort: try freePort(), automaticUpdateCheck: false)
        offDefaults.set(try JSONEncoder().encode(offSettings), forKey: "QuarkFS.settings.v1")
        let offStub = StubUpdateTransport(tag: "v1.4.0")
        var offNow = Date(timeIntervalSince1970: 1_765_000_000)
        let offModel = AppModel(
            credentialStore: TestCredentials(),
            defaults: offDefaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { offNow },
            updateReevaluationInterval: 1,
            wakeGracePeriod: 0.05,
            openURL: { _ in },
            updateTransport: offStub.makeTransport()
        )
        do {
            await offModel.bootstrap()
            offModel.handleSystemWake()
            offNow = offNow.addingTimeInterval(120)
            await offModel.checkForUpdatesAutomaticallyIfDue()
            try? await Task.sleep(for: .milliseconds(200))
            try require(offStub.callCount == 0,
                        "with automaticUpdateCheck off, no automatic request runs at launch, wake, or tick")
            // Turning the switch on with a stale/missing lastCheck triggers a check promptly (C4).
            offModel.settings.automaticUpdateCheck = true
            await offModel.persistSettings()
            try require(await waitUntil { offStub.callCount == 1 },
                        "turning automaticUpdateCheck on with a stale lastCheck evaluates promptly")
            try require(await offModel.shutdownNow(), "switch-off model shuts down cleanly")
        } catch {
            _ = await offModel.shutdownNow()
            throw error
        }

        // Wake grace period & offline automatic retry without tight loop (C1).
        let wakeSuite = suite + ".updates-wake"
        let wakeDefaults = UserDefaults(suiteName: wakeSuite)!
        defer { wakeDefaults.removePersistentDomain(forName: wakeSuite) }
        var wakeNow = Date(timeIntervalSince1970: 1_766_000_000)
        let staleRecord = UpdateRecord(lastCheck: wakeNow.addingTimeInterval(-25 * 60 * 60))
        wakeDefaults.set(try JSONEncoder().encode(staleRecord), forKey: "QuarkFS.update.v1")
        let wakeStub = StubUpdateTransport(tag: "v1.5.0")
        wakeStub.setFailOffline(true)
        let wakeModel = AppModel(
            credentialStore: TestCredentials(),
            defaults: wakeDefaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { wakeNow },
            wakeGracePeriod: 60,
            openURL: { _ in },
            updateTransport: wakeStub.makeTransport()
        )
        // Wake fires while due: ticks inside the 60s grace period must make no request,
        // while a manual check during the grace period runs immediately.
        wakeModel.handleSystemWake()
        wakeNow = wakeNow.addingTimeInterval(30)
        await wakeModel.checkForUpdatesAutomaticallyIfDue()
        try require(wakeStub.callCount == 0, "no automatic check runs inside the 60s post-wake grace period")
        // Verify a separate due model lets a manual check run immediately inside the grace period.
        let manualWakeSuite = suite + ".updates-wake-manual"
        let manualWakeDefaults = UserDefaults(suiteName: manualWakeSuite)!
        defer { manualWakeDefaults.removePersistentDomain(forName: manualWakeSuite) }
        let manualWakeStub = StubUpdateTransport(tag: "v1.5.0")
        let manualWakeModel = AppModel(
            credentialStore: TestCredentials(),
            defaults: manualWakeDefaults,
            paths: paths,
            runningVersion: "1.1.3",
            updateClock: { wakeNow },
            wakeGracePeriod: 60,
            openURL: { _ in },
            updateTransport: manualWakeStub.makeTransport()
        )
        manualWakeModel.handleSystemWake()
        await manualWakeModel.checkForUpdatesManually()
        try require(manualWakeStub.callCount == 1 && manualWakeModel.availableUpdate?.version == "1.5.0",
                    "manual check runs immediately even inside the post-wake grace period")
        _ = await manualWakeModel.shutdownNow()

        // Verify the delayed wake task itself fires automatically once the grace period elapses.
        let delayedWakeSuite = suite + ".updates-wake-delayed"
        let delayedWakeDefaults = UserDefaults(suiteName: delayedWakeSuite)!
        defer { delayedWakeDefaults.removePersistentDomain(forName: delayedWakeSuite) }
        let delayedWakeStub = StubUpdateTransport(tag: "v1.5.0")
        let delayedWakeModel = AppModel(
            credentialStore: TestCredentials(),
            defaults: delayedWakeDefaults,
            paths: paths,
            runningVersion: "1.1.3",
            wakeGracePeriod: 0.15,
            openURL: { _ in },
            updateTransport: delayedWakeStub.makeTransport()
        )
        delayedWakeModel.handleSystemWake()
        try require(delayedWakeStub.callCount == 0, "delayed wake task does not fire before the grace period ends")
        try require(await waitUntil { delayedWakeStub.callCount == 1 && delayedWakeModel.availableUpdate?.version == "1.5.0" },
                    "delayed wake task fires automatically once the post-wake grace period ends")
        _ = await delayedWakeModel.shutdownNow()

        // Past the 60s grace period: automatic check runs and fails offline.
        wakeNow = wakeNow.addingTimeInterval(35)
        await wakeModel.checkForUpdatesAutomaticallyIfDue()
        try require(wakeStub.callCount == 1 && wakeModel.updateResult == .couldNotCheck(.offline),
                    "due automatic check runs once the post-wake grace period has passed")
        // 10 minutes later: skipped (no tight retry loop).
        wakeNow = wakeNow.addingTimeInterval(10 * 60)
        await wakeModel.checkForUpdatesAutomaticallyIfDue()
        try require(wakeStub.callCount == 1, "offline automatic failure does not retry in a tight loop")
        // Next hourly tick: retries and succeeds when back online.
        wakeStub.setRelease(tag: "v1.5.0")
        wakeNow = wakeNow.addingTimeInterval(50 * 60)
        await wakeModel.checkForUpdatesAutomaticallyIfDue()
        try require(wakeStub.callCount == 2 && wakeModel.availableUpdate?.version == "1.5.0",
                    "offline automatic failure retries at the next hourly tick instead of waiting 24h")
        _ = await wakeModel.shutdownNow()
    }

    /// Exercise the real ProcessRunner path without touching a mounted filesystem.
    @MainActor static func checkMountResponsiveness(root: URL, suite: String) async throws {
        let paths = AppPaths(baseDirectory: root.appendingPathComponent("ProbeSupport"))
        try paths.prepare()
        let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
        let calls = paths.supportDirectory.appendingPathComponent("probe-count")
        try """
        #!/bin/zsh
        echo x >> '\(calls.path)'
        sleep 0.22
        echo 'fixture on / (apfs, local)'
        cat '\(fake.table.path)'
        """.write(to: fake.services.mountTable, atomically: false, encoding: .utf8)
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(credentialStore: TestCredentials(), defaults: defaults, paths: paths,
                             system: fake.services, updateTransport: StubUpdateTransport().makeTransport())
        model.settings.mountPath = root.appendingPathComponent("Probe Mount").path
        let heartbeat = Task { @MainActor in
            var maxGap = 0.0
            var last = DispatchTime.now().uptimeNanoseconds
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                let now = DispatchTime.now().uptimeNanoseconds
                maxGap = max(maxGap, Double(now - last) / 1e6)
                last = now
            }
            return maxGap
        }
        await model.refreshPreflight()
        heartbeat.cancel()
        let gap = await heartbeat.value
        let count = try String(contentsOf: calls).split(separator: "\n").count
        let sample = paths.mountCacheDirectory.appendingPathComponent("keep")
        try Data("fixture".utf8).write(to: sample)
        try fake.addQuarkMount(at: model.settings.mountPath)
        await model.clearCache()
        let preserved = FileManager.default.fileExists(atPath: sample.path)
        print("Mount preflight: \(count) command(s), max 10ms MainActor heartbeat gap \(gap)ms; cache preserved after external mount: \(preserved)")
        try require(preserved && model.hasActiveMount, "a stale empty table must not authorize clearing a newly mounted cache")
        try require(count == 1 && gap < 180, "slow preflight needs a single off-main mount lookup")
    }

    @MainActor private static func eventually(_ name: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try require(condition(), name)
    }

    @MainActor private static func checkMountTransactions(root: URL, suite: String, realtime: Bool = false) async throws {
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func fixture(_ name: String, _ reads: MountReads? = nil, budget: Duration = .seconds(30)) throws -> (AppModel, FakeSystem) {
            let paths = AppPaths(baseDirectory: root.appendingPathComponent(name + "-support"))
            try paths.prepare()
            let fake = try FakeSystem(supportDirectory: paths.supportDirectory)
            var system = fake.services
            if let reads { system.mountRead = { reads.read($0, $1) } }
            system.confirmationBudget = budget
            let model = AppModel(credentialStore: TestCredentials(), defaults: defaults, paths: paths,
                                 system: system, openURL: { _ in
                try? Data().write(to: paths.supportDirectory.appendingPathComponent("finder-opened"))
            }, updateTransport: StubUpdateTransport().makeTransport())
            model.settings.mountPath = root.appendingPathComponent(name + "-volume").path
            return (model, fake)
        }
        if realtime {
            let reads = MountReads([(.none, 0), (.none, 0), (.quark, 16), (.quark, 16)])
            let (model, _) = try fixture("real-clock", reads)
            try Data().write(to: model.paths.supportDirectory.appendingPathComponent("fake-mount-never-ready"))
            await model.mount()
            let start = ContinuousClock.now
            while model.status == .mounting && start.duration(to: .now) < .seconds(35) {
                try await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = start.duration(to: .now)
            let held = model.mountOperationInProgress && !model.hasActiveMount && model.status != .mounting
            let count = reads.count
            let finalBudget = reads.lastTimeout
            let stopped = await model.shutdownNow()
            try require(held && stopped && count == 4 && elapsed >= .seconds(29.9) && elapsed < .seconds(30.5),
                        "two non-cooperative 16s reads cannot extend the 30s confirmation or open Finder")
            print("PASS: budget 30s, elapsed \(elapsed), final worker budget \(finalBudget)s, engine held until explicit shutdown")
            return
        }

        let empty = MountTableProbe(tool: URL(fileURLWithPath: "/usr/bin/true"))
        try require(await empty.presence(at: root.path) == .unknown, "empty successful output is not an empty table")
        let serial = MountReads([(.quark, 0.45), (.conflict, 0)])
        let probe = MountTableProbe(tool: URL(fileURLWithPath: "/usr/bin/true"), read: { serial.read($0, $1) })
        let slow = Task { await probe.presence(at: root.path) }
        try await eventually("probe active") { serial.count == 1 }
        let start = ContinuousClock.now
        let queued = await probe.presence(at: root.path, until: start.advanced(by: .milliseconds(70)))
        slow.cancel()
        let cancelled = await slow.value
        try require(queued == .unknown && cancelled == .unknown && start.duration(to: .now) < .milliseconds(300),
                    "queue time and cancellation must not wait for command teardown")
        try require(await probe.presence(at: root.path) == .conflict && serial.count == 2 && serial.serializedOffMain,
                    "expired queued probe is skipped; a late positive cannot answer the next request")
        print("PASS: malformed table, serialized reads, queued deadline, cancellation and late results")

        let reads = MountReads([(.quark, 0.35), (.none, 0.25), (.quark, 0.55)])
        let (changing, _) = try fixture("changing", reads)
        let oldPath = changing.settings.mountPath
        let stale = Task { await changing.refreshPreflight() }
        try await eventually("old query started") { reads.count == 1 }
        changing.settings.mountPath = root.appendingPathComponent("changed").path
        changing.settings.mountPath = oldPath
        let latest = Task { await changing.refreshPreflight() }
        try await eventually("new query started") { reads.count == 2 }
        await changing.refreshPreflight()
        await stale.value
        await latest.value
        try require(reads.count == 2 && reads.serializedOffMain && changing.status == .notMounted && !changing.isChecking,
                    "A-B-A discards old positive, overlapping same-generation requests share one lookup")
        let ignored = Task { await changing.refreshPreflight() }
        try await eventually("cancelled query started") { reads.count == 3 }
        let cancelledAt = ContinuousClock.now
        ignored.cancel()
        await ignored.value
        try require(!changing.hasActiveMount && !changing.isChecking && cancelledAt.duration(to: .now) < .milliseconds(300), "a cancelled preflight cannot publish success")
        print("PASS: path-generation ABA, same-scope coalescing and cancelled preflight")

        for quit in [false, true] {
            let delayed = MountReads([(.none, 0), (.none, 0), (.quark, 0.85)])
            let (model, _) = try fixture(quit ? "quit" : "deadline", delayed, budget: .milliseconds(500))
            let support = model.paths.supportDirectory
            try Data().write(to: support.appendingPathComponent("fake-mount-never-ready"))
            let sample = model.paths.mountCacheDirectory.appendingPathComponent("stay")
            try Data().write(to: sample)
            await model.mount()
            let began = ContinuousClock.now
            try await eventually("confirmation started") { delayed.count == 3 }
            if !quit {
                try await eventually("confirmation reports uncertainty") {
                    if case .failed(let message) = model.status { return message.contains("已保留") }
                    return false
                }
                let elapsed = began.duration(to: .now)
                try require(elapsed > .milliseconds(400) && elapsed < .milliseconds(750) &&
                            delayed.lastTimeout > 0 && delayed.lastTimeout <= 0.26,
                            "confirmation includes command time and only passes the remaining budget")
                try require(model.mountOperationInProgress && FileManager.default.fileExists(atPath: sample.path),
                            "a slow positive is not authority to stop the engine or clear the cache")
                print("Mount confirmation: 500ms budget, 850ms read, elapsed \(elapsed), passed \(delayed.lastTimeout)s")
            }
            try require(await model.shutdownNow(), "owned fixture can quit while confirmation unwinds")
            try require(!FileManager.default.fileExists(atPath: support.appendingPathComponent("finder-opened").path)
                        && model.status == .notMounted && !model.hasActiveMount && !model.isBusy,
                        "late confirmation during quit cannot publish or open Finder")
        }
        print("PASS: confirmation budget includes slow reads, shutdown during confirmation, stale Finder suppression")

        // A table entry reported by another process never conveys cache ownership.
        let (adopted, ext) = try fixture("adopted")
        let externalSample = adopted.paths.mountCacheDirectory.appendingPathComponent("adopted")
        try Data().write(to: externalSample)
        try ext.addQuarkMount(at: adopted.settings.mountPath)
        await adopted.refreshPreflight()
        adopted.unmount()
        try await eventually("adopted mount released") { !adopted.isBusy && adopted.status == .notMounted }
        try require(FileManager.default.fileExists(atPath: externalSample.path), "adopted mount does not own a cache lease")

        for (name, observed) in [("cleared", MountPresence.none), ("replaced", .none), ("link", .none),
                                 ("reappeared", .quark), ("unknown", .unknown), ("foreign", .conflict)] {
            let script = MountReads([(.none, 0), (.none, 0), (.quark, 0), (.none, 0), (observed, 0.4)])
            let (model, fake) = try fixture(name, script)
            let fm = FileManager.default
            let cache = model.paths.mountCacheDirectory
            let original = cache.appendingPathComponent("owned")
            let other = model.paths.infuseCacheDirectory.appendingPathComponent("other")
            try Data().write(to: original)
            try Data().write(to: other)
            await model.mount()
            try await eventually("fixture volume ready: \(name)") {
                model.status == .mounted && ((try? Data(contentsOf: fake.table).count) ?? 0) > 0
            }
            try Data().write(to: fake.table) // Engine detects external release and exits by itself.
            try await eventually("final cleanup check: \(name)") { script.count == 5 }
            let previous = model.paths.cacheDirectory.appendingPathComponent("previous")
            if name == "replaced" || name == "link" {
                try fm.moveItem(at: cache, to: previous)
                if name == "link" {
                    try fm.createSymbolicLink(at: cache, withDestinationURL: model.paths.infuseCacheDirectory)
                } else {
                    try fm.createDirectory(at: cache, withIntermediateDirectories: false)
                }
                try Data().write(to: cache.appendingPathComponent("new"))
            }
            try require(model.isBusy && !model.canClearCache && !model.canEditMountPath, "exclusive cleanup gate: \(name)")
            await model.mount()
            model.unmount()
            await model.clearCache()
            await model.refreshPreflight()
            try require(!(await model.shutdownNow()) && script.count == 5, "restart, cleanup, refresh and quit cannot steal exit: \(name)")
            try await eventually("exit cleanup finished: \(name)") { !model.isBusy && !model.mountOperationInProgress }
            try require(fm.fileExists(atPath: other.path), "mount cleanup preserves the other channel")
            if name == "replaced" || name == "link" {
                try require(fm.fileExists(atPath: cache.appendingPathComponent("new").path)
                            && fm.fileExists(atPath: previous.appendingPathComponent("owned").path)
                            && model.logs.contains(where: { $0.contains("无法清理挂载缓存") }),
                            "a different directory or symlink at the same name is not our lease")
                try require(await model.shutdownNow() && fm.fileExists(atPath: cache.appendingPathComponent("new").path),
                            "a later quit cannot indirectly remove the refused replacement")
            } else {
                try require(fm.fileExists(atPath: original.path) == (name != "cleared"),
                            "only verified absence lets the old owner clean its directory: \(name)")
            }
            if observed == .unknown { try require(!model.canClearCache, "unreadable state remains protected") }
            if observed == .quark { try require(model.hasActiveMount, "a new mount blocks cleanup and remains visible") }
        }
        print("PASS: external release, no-owner adoption, fresh-before-clear, exclusive restart/quit, same-path replacement and symlink containment")

        for collide in [false, true] {
            let script = MountReads(Array(repeating: (MountPresence.none, 0), count: 5) + [(.none, collide ? 1.2 : 0)])
            let (model, _) = try fixture(collide ? "collision" : "busy", script)
            let support = model.paths.supportDirectory
            try Data().write(to: support.appendingPathComponent("fake-mount-busy"))
            await model.mount()
            try await eventually("busy retry scheduled") { model.logs.contains { $0.contains("稍候自动重试一次") } }
            if collide { await model.refreshPreflight() }
            try await eventually("busy retry bounded") {
                if case .failed = model.status { return !model.mountOperationInProgress && !model.isBusy }
                return false
            }
            let count = try String(contentsOf: support.appendingPathComponent("fake-busy-attempts"))
            try require(count == (collide ? "1" : "2"), "busy retry must be single and cannot race a manual refresh")
        }
        print("PASS: persistent EBUSY retries at most once and overlapping manual refresh suspends retry")
    }

    @MainActor static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<80 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(125))
        }
        return condition()
    }

    static func requireRecord(_ pid: Int32) throws -> EngineProcessRecord {
        guard let record = EngineProcessRecord(runningProcess: pid) else { throw POSIXError(.ESRCH) }
        return record
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "QuarkFS.BehaviorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    static func originalSafeMount(_ root: URL) -> String { root.appendingPathComponent("ConflictMount").path }

    /// The literal identity the engine must send; kept here so a change to
    /// the production value is a deliberate, reviewed test change.

    /// The login that an engine finds in its configuration.
    static func runtimeCookie(_ url: URL) -> String? {
        RuntimeConfiguration.read(url).flatMap { try? RcloneObscure.reveal($0.obscuredCookie) }
    }

    static func runtimeConfigLines(_ paths: AppPaths, mount: Bool = false) throws -> [String] {
        try String(contentsOf: mount ? paths.mountRuntimeConfig : paths.runtimeConfig, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .dropLast() // The file ends with a newline.
            .map(String.init)
    }

    static func permissions(of url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    static func directoryIsEmpty(_ directory: URL) throws -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        }
    }

    static func get(port: Int, path: String, authorization: String) async -> Int? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 2)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return ((try? await session.data(for: request))?.1 as? HTTPURLResponse)?.statusCode
    }

    static func anonymousConnection(port: Int) async -> WebDAVHealth {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return await WebDAVHealth.check(url: URL(string: "http://127.0.0.1:\(port)/")!, session: session)
    }

    static func connection(port: Int, authorization: String) async -> WebDAVHealth {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return await WebDAVHealth.check(url: URL(string: "http://127.0.0.1:\(port)/")!, session: session,
                                        authorization: authorization)
    }

    /// A loopback listener that occupies a port, like another local service.
    static func listeningSocket(listenForConnections: Bool = true) throws -> (descriptor: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, !listenForConnections || listen(fd, 4) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        guard (1024...65535).contains(port), port != 8686 else { close(fd); throw POSIXError(.EADDRINUSE) }
        return (fd, port)
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        guard (1024...65535).contains(port), port != 8686 else { throw POSIXError(.EADDRINUSE) }
        return port
    }
}
