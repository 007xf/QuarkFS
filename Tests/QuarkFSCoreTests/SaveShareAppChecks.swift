import Combine
import Darwin
import Foundation
import QuarkFSCore

/// The app around the save-share entry: its switch, the moments at which the
/// Keychain is read, the engine that is told to look again, and what the
/// window says. The provider is a stub inside this process.

private func expect(_ ok: Bool, _ label: String) throws { try AppBehaviorChecks.require(ok, label) }

/// Something that takes its time until the check lets it go on.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock(), way = DispatchSemaphore(value: 0)
    private var reached = false
    var isReached: Bool { lock.withLock { reached } }
    func pass() { lock.withLock { reached = true }; _ = way.wait(timeout: .now() + 15); way.signal() }
    func open() { way.signal() }
}

/// A Keychain that can be slow or refuse.
private final class Vault: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?, reads = 0, updates = 0, updateStatus = errSecSuccess, refuses = false, gate: Gate?
    init(_ value: String? = "sid=first") { self.value = value }
    func save(_ value: String) throws { lock.withLock { self.value = value } }
    func updateExisting(_ value: String) throws {
        try lock.withLock {
            updates += 1
            guard updateStatus == errSecSuccess, self.value != nil else { throw CredentialStoreError.unexpectedStatus(self.value == nil ? errSecItemNotFound : updateStatus) }
            self.value = value
        }
    }
    var current: String? { lock.withLock { value } }
    var updateCount: Int { lock.withLock { updates } }
    /// How a renewal is answered from now on.
    func answerUpdates(_ status: OSStatus) { lock.withLock { updateStatus = status } }
    func contains() throws -> Bool { lock.withLock { value != nil } }
    func load() throws -> String? {
        let (found, refused, gate) = lock.withLock { () -> (String?, Bool, Gate?) in reads += 1; return (value, refuses, self.gate) }
        gate?.pass()
        if refused { throw CredentialStoreError.unexpectedStatus(errSecUserCanceled) }
        return found
    }
    func delete() throws { lock.withLock { value = nil } }
    var readCount: Int { lock.withLock { reads } }
    /// For the questions from now on; an earlier one keeps its answer.
    func set(refuses: Bool = false) { lock.withLock { self.refuses = refuses; gate = nil } }
    func hold(refuses: Bool = false) -> Gate {
        let gate = Gate()
        lock.withLock { self.refuses = refuses; self.gate = gate }
        return gate
    }
}

/// What the system says about the mount.
private final class Mount: @unchecked Sendable {
    private let lock = NSLock()
    private var presence = MountPresence.none, gate: Gate?
    func read() -> MountPresence {
        let (found, gate) = lock.withLock { (presence, self.gate) }
        gate?.pass()
        return found
    }
    func set(_ presence: MountPresence) { lock.withLock { self.presence = presence; gate = nil } }
    func hold(_ presence: MountPresence = .none) -> Gate {
        let gate = Gate()
        lock.withLock { self.presence = presence; self.gate = gate }
        return gate
    }
}

/// The provider: one account, and a drive in which folders can be created.
private final class ProviderStub: URLProtocol {
    private static let lock = NSLock()
    private static var cookies = [String](), folders = [[String: Any]](), renewals = [String: String](), gates = [String: Gate]()
    static func reset() { lock.withLock { cookies = []; folders = []; renewals = [:]; gates = [:] } }
    /// What the next answer to this path renews, and what holds the answer back.
    static func renew(_ path: String, _ header: String, after gate: Gate? = nil) { lock.withLock { renewals[path] = header; gates[path] = gate } }
    /// The cookie of each request so far.
    static var seen: [String] { lock.withLock { cookies } }
    static func session() -> URLSessionConfiguration {
        let own = URLSessionConfiguration.ephemeral
        own.protocolClasses = [ProviderStub.self]
        return own
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!, isWrite = request.httpMethod == "POST"
        let answer: [String: Any] = Self.lock.withLock {
            Self.cookies.append(request.value(forHTTPHeaderField: "Cookie") ?? "")
            switch url.path {
            case "/account/info": return ["success": true, "code": "OK", "data": ["mobilekps": "user-mark"]]
            case "/1/clouddrive/member": return ["code": 0, "status": 200, "data": ["total_capacity": 100, "use_capacity": 1]]
            case "/1/clouddrive/file/sort": return ["code": 0, "status": 200, "data": ["list": Self.folders], "metadata": ["_total": Self.folders.count]]
            case "/1/clouddrive/file" where isWrite:
                Self.folders = [["fid": "new_1", "file_name": "时轨之门", "dir": true]]
                return ["code": 0, "status": 200, "data": ["fid": "new_1"]]
            default: return ["code": 1, "status": 500]
            }
        }
        let key = isWrite ? "POST" : url.path
        let (renewal, gate) = Self.lock.withLock { (Self.renewals.removeValue(forKey: key), Self.gates.removeValue(forKey: key)) }
        gate?.pass()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: renewal.map { ["Set-Cookie": $0] })!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// An app with its own folder, as a player and as its user see it.
@MainActor private final class Rig {
    let paths: AppPaths, defaults: UserDefaults, vault: Vault, model: AppModel, port: Int, mount = Mount()
    private let suite: String, folder: URL

    init(_ folder: URL? = nil, isOn: Bool = false, vault: Vault = Vault(), creation: Gate? = nil, components: Gate? = nil) throws {
        ProviderStub.reset()
        // The path of a socket has to be short.
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("QFS-" + UUID().uuidString.prefix(8))
        paths = AppPaths(baseDirectory: self.folder.appendingPathComponent("S"))
        suite = "QuarkFS.Tests.SaveShare." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        self.vault = vault
        port = try AppBehaviorChecks.freePort()
        model = AppModel(credentialStore: vault, defaults: defaults, paths: paths,
                         system: SystemServices(mountRead: { [mount] _, _ in mount.read() }, macFUSEStatus: { components?.pass(); return (true, true) }, saveShareSession: { creation?.pass(); return ProviderStub.session() }),
                         runningVersion: "2.1.0", openURL: { _ in }, updateTransport: { _, _ in throw UpdateChecker.Failure.offline })
        model.settings.mountPath = self.folder.appendingPathComponent("M").path
        model.settings.infusePort = port
        model.settings.profile = .balanced
        model.settings.autoCleanup = false
        model.settings.automaticUpdateCheck = false
        model.settings.allowPlayerSaveShare = isOn
    }
    func end() async {
        _ = await model.shutdownNow()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    func turn(_ isOn: Bool) async { model.settings.allowPlayerSaveShare = isOn; await model.persistSettings() }

    var runtime: URL { paths.runtimeDirectory }
    func file(_ name: String) -> URL { paths.supportDirectory.appendingPathComponent(name) }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    var channel: [String: Any]? {
        (try? Data(contentsOf: runtime.appendingPathComponent("SaveShare-channel.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    var isOpen: Bool {
        channel?["enabled"] as? Bool == true && exists(runtime.appendingPathComponent("save.sock")) && exists(runtime.appendingPathComponent("SaveShare-credential.json"))
    }
    /// Nothing is left that a player could use.
    var isClosed: Bool {
        channel?["enabled"] as? Bool != true && !exists(runtime.appendingPathComponent("save.sock")) && !exists(runtime.appendingPathComponent("SaveShare-credential.json"))
    }
    /// Whether the app has the sign-in in its memory: for players, or for the first start of the engine.
    var kept: (forPlayers: Bool, forEngine: Bool) {
        let app = Mirror(reflecting: model)
        return (app.descendant("saveShare", "some", "holder", "cookie", "some") != nil, app.descendant("launchCredential", "some") != nil)
    }
    func says(_ text: String) -> Bool { model.logs.contains { $0.contains(text) } }

    /// One request as a player sends it.
    func ask(_ op: String, _ more: [String: Any] = [:]) async throws -> (result: [String: Any], error: [String: Any]) {
        let credential = try JSONSerialization.jsonObject(with: Data(contentsOf: runtime.appendingPathComponent("SaveShare-credential.json"))) as? [String: Any]
        let request: [String: Any] = ["protocolVersion": 1, "requestId": "r", "token": credential?["token"] ?? "", "op": op, "params": more]
        let payload = try JSONSerialization.data(withJSONObject: request), path = runtime.appendingPathComponent("save.sock").path
        let answer = try await Task.detached { try Self.exchange(payload, path) }.value
        let reply = try JSONSerialization.jsonObject(with: answer) as? [String: Any] ?? [:]
        return (reply["result"] as? [String: Any] ?? [:], reply["error"] as? [String: Any] ?? [:])
    }
    private nonisolated static func exchange(_ payload: Data, _ path: String) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var limit = timeval(tv_sec: 20, tv_usec: 0), address = sockaddr_un()
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(path.utf8CString)
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { out in name.withUnsafeBytes { out.copyBytes(from: $0) } }
        let isConnected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
        guard isConnected else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let frame = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload
        guard frame.withUnsafeBytes({ write(fd, $0.baseAddress!, $0.count) }) == frame.count else { throw POSIXError(.EIO) }
        func take(_ count: Int) throws -> Data {
            var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
            while data.count < count {
                let n = read(fd, &buffer, min(buffer.count, count - data.count))
                guard n > 0 else { throw POSIXError(.ECONNRESET) }
                data.append(contentsOf: buffer[..<n])
            }
            return data
        }
        return try take(try take(4).reduce(0) { $0 << 8 | Int($1) })
    }
}

extension AppBehaviorChecks {
    @MainActor static func checkSaveShare() async throws {
        let groups: [(String, () async throws -> Void)] = [
            ("off by default", saveShareOff), ("launch", saveShareLaunch), ("switch", saveShareSwitch), ("unreadable Keychain", saveShareUnreadable),
            ("sign-in", saveShareSignIn), ("late Keychain", saveShareLate), ("busy launch", saveShareBusyLaunch), ("interrupted launch", saveShareInterruptedLaunch),
            ("quit", saveShareQuit), ("failed start", saveShareFailedStart),
            ("damaged journal", saveSharePause), ("engine and run log", saveShareEngine), ("records", saveShareRecords), ("renewed login", saveShareRenewal)
        ]
        var failures = [String]()
        for (name, check) in groups {
            do { try await check(); print("PASS: save-share app / \(name)") }
            catch { failures.append("save-share app / \(name): \(error.localizedDescription)") }
        }
        try expect(failures.isEmpty, failures.joined(separator: "\n"))
    }
    @MainActor private static func with(_ rig: Rig, _ body: (Rig) async throws -> Void) async throws {
        do { try await body(rig) } catch { await rig.end(); throw error }
        await rig.end()
    }

    @MainActor private static func saveShareOff() async throws {
        try expect(!AppSettings().allowPlayerSaveShare, "nobody is allowed to save by default")
        for old in ["{}", #"{"allowPlayerSaveShare":"yes"}"#, #"{"allowPlayerSaveShare":null}"#] {
            try expect(try !JSONDecoder().decode(AppSettings.self, from: Data(old.utf8)).allowPlayerSaveShare, "settings that do not say it plainly: \(old)")
        }
        let on = try JSONEncoder().encode({ var s = AppSettings(); s.allowPlayerSaveShare = true; return s }() as AppSettings)
        try expect(try JSONDecoder().decode(AppSettings.self, from: on).allowPlayerSaveShare, "the choice is kept")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: "Resources/Info.plist")), format: nil) as? [String: Any]
        try expect(plist?["QuarkFSSaveShareProtocolVersions"] as? [Int] == [1], "players can see that this version has the entry")

        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            try expect(rig.isClosed && rig.channel?["enabled"] as? Bool == false && rig.channel?["unavailableReason"] == nil, "players are told that it is off: \(rig.channel ?? [:])")
            try expect(rig.channel?["appVersion"] as? String == "2.1.0", "and which version says so")
            try expect(rig.model.saveShareStatus == .off && rig.model.saveShareStatus.notice == nil, "the window says nothing")
            try expect(rig.vault.readCount == 1 && rig.model.infuseBridgeRunning, "only the engine needed the sign-in: \(rig.vault.readCount)")
            // Any other setting leaves it alone.
            rig.model.settings.openFinderAfterMount.toggle()
            await rig.model.persistSettings()
            try expect(rig.isClosed && rig.vault.readCount == 1 && ProviderStub.seen.isEmpty, "nothing else opens it")
        }
    }

    @MainActor private static func saveShareLaunch() async throws {
        try await with(Rig(isOn: true)) { rig in
            await rig.model.bootstrap()
            try expect(rig.isOpen && rig.model.saveShareStatus == .on, "it is open after the launch: \(rig.model.saveShareStatus)")
            try expect(rig.vault.readCount == 1, "the engine and the entry share one look into the Keychain: \(rig.vault.readCount)")
            try expect(runtimeCookie(rig.paths.runtimeConfig) == "sid=first", "the engine got the sign-in")
            let status = try await rig.ask("status")
            try expect(status.result["signedIn"] as? Bool == true && status.result["credentialUnavailable"] == nil && status.result["freeBytes"] as? Int == 99, "a player is answered: \(status)")
            try expect(status.result["appVersion"] as? String == "2.1.0" && status.result["webdavRunning"] as? Bool == true, "version and engine: \(status.result)")
            try expect(!ProviderStub.seen.isEmpty && ProviderStub.seen.allSatisfy { $0 == "sid=first" } && rig.vault.readCount == 1, "with the sign-in of the launch: \(ProviderStub.seen)")
        }
        // Without an engine the entry still has its sign-in, and with a refusing Keychain nobody asks twice.
        for refuses in [false, true] {
            let busy = try listeningSocket()
            defer { close(busy.descriptor) }
            let vault = Vault()
            vault.set(refuses: refuses)
            try await with(Rig(isOn: true, vault: vault)) { rig in
                if !refuses { rig.model.settings.infusePort = busy.port }
                await rig.model.bootstrap()
                _ = await waitUntil { refuses ? rig.model.saveShareStatus != .on : rig.kept.forPlayers }
                try expect(rig.isOpen && !rig.model.infuseBridgeRunning && vault.readCount == 1, "one look without an engine too (refused: \(refuses)): \(vault.readCount)")
                try expect(rig.model.saveShareStatus == (refuses ? .unreadableCredential : .on), "\(rig.model.saveShareStatus)")
                let status = try await rig.ask("status")
                try expect(status.result["signedIn"] as? Bool == true && status.result["credentialUnavailable"] as? Bool == (refuses ? true : nil), "\(status)")
            }
        }
        try await with(Rig(isOn: true, vault: Vault(nil))) { rig in
            await rig.model.bootstrap()
            let status = try await rig.ask("status")
            try expect(rig.model.saveShareStatus == .on && status.result["signedIn"] as? Bool == false && ProviderStub.seen.isEmpty, "signed out: \(status)")
        }
    }

    @MainActor private static func saveShareSwitch() async throws {
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            let engine = rig.model.infuseBridgeProcessIdentifier
            await rig.turn(true)
            try expect(rig.isOpen && rig.model.saveShareStatus == .on && rig.vault.readCount == 2, "turning it on opens it and looks into the Keychain once: \(rig.vault.readCount)")
            try expect(rig.kept.forPlayers && !rig.kept.forEngine, "the engine needs no copy: \(rig.kept)")
            try expect(try await rig.ask("status").result["freeBytes"] as? Int == 99, "it works at once")
            await rig.model.persistSettings()
            try expect(rig.vault.readCount == 2, "nothing is read without a change")
            await rig.turn(false)
            try expect(rig.isClosed && rig.model.saveShareStatus == .off && rig.channel?["enabled"] as? Bool == false, "turning it off closes it")
            // The sign-in was dropped with it: a Keychain that refuses now leaves nothing to work with.
            rig.vault.set(refuses: true)
            await rig.turn(true)
            let calls = ProviderStub.seen.count
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true && ProviderStub.seen.count == calls, "the earlier sign-in is gone")
            try expect(rig.model.infuseBridgeRunning && rig.model.infuseBridgeProcessIdentifier == engine, "the engine runs on through all of it")
            try expect(AppBehaviorChecks.keptSettings(rig.defaults)?.allowPlayerSaveShare == true, "the choice is stored")
        }
    }

    @MainActor private static func saveShareUnreadable() async throws {
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            rig.vault.set(refuses: true)
            await rig.turn(true)
            try expect(rig.isOpen && rig.model.saveShareStatus == .unreadableCredential && rig.model.saveShareStatus.canRetry, "the window says why nothing can be saved")
            try expect(rig.model.saveShareStatus.notice?.contains("钥匙串") == true, "\(rig.model.saveShareStatus.notice ?? "")")
            let reads = rig.vault.readCount
            for _ in 0..<3 {
                let folders = try await rig.ask("list_folders", ["parentFolderId": "0"])
                try expect(folders.error["kind"] as? String == "unknown_cause" && folders.error["reason"] as? String == "credential_unavailable", "\(folders)")
            }
            try expect(rig.vault.readCount == reads && ProviderStub.seen.isEmpty, "no player makes the app look into the Keychain")
            let slow = rig.vault.hold()
            async let first: Void = rig.model.retrySaveShare()
            async let second: Void = rig.model.retrySaveShare()
            try expect(await waitUntil { slow.isReached }, "it looks again")
            slow.open()
            _ = await (first, second)
            rig.vault.set()
            try expect(rig.isOpen && rig.model.saveShareStatus == .on && rig.vault.readCount == reads + 1, "the user can try again, and a double click asks once: \(rig.vault.readCount - reads)")
            try expect(try await rig.ask("status").result["freeBytes"] as? Int == 99, "and it works")
            await rig.turn(false)
            await rig.model.retrySaveShare()
            try expect(rig.isClosed && rig.vault.readCount == reads + 1, "there is nothing to try again while it is off")
            rig.vault.set(refuses: true)
            await rig.turn(true)
            await rig.turn(false)
            rig.vault.set()
            await rig.turn(true)
            try expect(rig.model.saveShareStatus == .on, "turning it off and on again is as good: \(rig.model.saveShareStatus)")
        }
    }

    @MainActor private static func saveShareSignIn() async throws {
        try await with(Rig(isOn: true)) { rig in
            await rig.model.bootstrap()
            try expect(await rig.model.saveCookieFromQR("sid=second"), "the new sign-in is stored")
            try expect(rig.vault.readCount == 2, "only the engine reads the new one: \(rig.vault.readCount)")
            ProviderStub.reset()
            try expect(try await rig.ask("status").result["signedIn"] as? Bool == true && ProviderStub.seen.allSatisfy { $0 == "sid=second" } && !ProviderStub.seen.isEmpty, "the entry has the new one: \(ProviderStub.seen)")
            await rig.model.forgetCredential()
            ProviderStub.reset()
            try expect(try await rig.ask("status").result["signedIn"] as? Bool == false && ProviderStub.seen.isEmpty && rig.isOpen, "after signing out nothing is asked")
            // Only what the app has kept would work now.
            try rig.vault.save("sid=elsewhere")
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true && ProviderStub.seen.isEmpty, "and nothing of the old one is kept")
            try expect(await rig.model.saveCookieFromQR("sid=third"), "signed in again")
            _ = try await rig.ask("status")
            try expect(Set(ProviderStub.seen) == ["sid=third"], "\(ProviderStub.seen)")
        }
        // While it is off, a sign-in is not kept.
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            _ = await rig.model.saveCookieFromQR("sid=second")
            rig.vault.set(refuses: true)
            await rig.turn(true)
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true && ProviderStub.seen.isEmpty, "a sign-in from before is not used")
            rig.vault.set()
            _ = await rig.model.saveCookieFromQR("sid=third")
            try expect(rig.model.saveShareStatus == .on, "a new sign-in settles it: \(rig.model.saveShareStatus)")
        }
    }

    /// The Keychain may ask the user, so its answer can come long after the question.
    @MainActor private static func saveShareLate() async throws {
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            let one = rig.vault.hold()
            let slow = Task { await rig.turn(true) }
            try expect(await waitUntil { rig.isOpen && one.isReached }, "it opens before the Keychain answers")
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true, "and says that it has no sign-in yet")
            rig.vault.set(refuses: true)
            await rig.turn(false)
            await rig.turn(true)
            one.open()
            await slow.value
            try expect(rig.model.saveShareStatus == .unreadableCredential, "the answer to the first question does not count: \(rig.model.saveShareStatus)")
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true && ProviderStub.seen.isEmpty, "and is not used")
            await rig.turn(false)

            let two = rig.vault.hold()
            let second = Task { await rig.turn(true) }
            try expect(await waitUntil { rig.isOpen && two.isReached }, "open again")
            rig.vault.set()
            _ = await rig.model.saveCookieFromQR("sid=second")
            two.open()
            await second.value
            _ = try await rig.ask("status")
            try expect(Set(ProviderStub.seen) == ["sid=second"], "a sign-in meanwhile is the newer one: \(ProviderStub.seen)")
            await rig.turn(false)

            // Together with a setting that restarts the engine, the Keychain is asked only after that.
            let reads = rig.vault.readCount
            rig.model.settings.infusePort = try freePort()
            let third = Task { await rig.turn(true) }
            try expect(await waitUntil { rig.isOpen }, "open once more")
            await rig.turn(false)
            await third.value
            try expect(rig.model.infuseBridgeRunning && rig.vault.readCount == reads, "nothing is read for an entry that is closed by then: \(rig.vault.readCount - reads)")
            rig.vault.set(refuses: true)
            await rig.turn(true)
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true, "and nothing is kept for it")

            // A click that waited for the engine finds the question of a later one.
            await rig.turn(false)
            let engine = rig.model.infuseBridgeProcessIdentifier, asked = rig.vault.readCount
            rig.model.settings.infusePort = try freePort()
            let waiting = Task { await rig.turn(true) }
            let isOpen = await waitUntil { rig.isOpen }
            await rig.turn(false)
            let both = rig.vault.hold()
            let later = Task { await rig.turn(true) }
            let isAsked = await waitUntil { both.isReached && rig.model.infuseBridgeRunning && rig.model.infuseBridgeProcessIdentifier != engine }
            try? await Task.sleep(for: .milliseconds(200))
            both.open()
            await waiting.value
            await later.value
            try expect(isOpen && isAsked && rig.vault.readCount == asked + 1 && rig.model.saveShareStatus == .on, "both share one question: \(isOpen), \(isAsked), \(rig.vault.readCount - asked)")

            await rig.turn(false)
            let four = rig.vault.hold()
            let fourth = Task { await rig.turn(true) }
            try expect(await waitUntil { rig.isOpen && four.isReached }, "open for a moment")
            await rig.turn(false)
            four.open()
            await fourth.value
            rig.vault.set(refuses: true)
            await rig.turn(true)
            try expect(try await rig.ask("status").result["credentialUnavailable"] as? Bool == true, "an answer that comes while it is off is not kept either")
        }
    }

    /// What the user can do while the app is still starting, or while macOS asks for the Keychain.
    @MainActor private static func saveShareBusyLaunch() async throws {
        // A sign-in: neither the entry nor the engine gets the older one.
        let components = Gate()
        try await with(Rig(isOn: true, components: components)) { rig in
            let busy = try listeningSocket()
            rig.model.settings.infusePort = busy.port
            let older = rig.vault.hold()
            let launch = Task { await rig.model.bootstrap() }
            let hasAsked = await waitUntil { older.isReached && components.isReached }
            rig.vault.set()
            let isStored = await rig.model.saveCookieFromQR("sid=second")
            // The engine could not start for the new sign-in, so it still has to get one.
            close(busy.descriptor)
            older.open()
            try? await Task.sleep(for: .milliseconds(100))
            components.open()
            await launch.value
            try expect(hasAsked && isStored, "the launch looks into the Keychain at once (\(hasAsked)), and a sign-in is stored meanwhile (\(isStored))")
            _ = try await rig.ask("status")
            try expect(Set(ProviderStub.seen) == ["sid=second"], "the entry has the newer one: \(ProviderStub.seen)")
            try expect(rig.model.infuseBridgeRunning && runtimeCookie(rig.paths.runtimeConfig) == "sid=second", "and so has the engine: \(rig.model.infuseBridgeDetail)")
        }
        // The switch: each turn asks once, and a late answer to an earlier one says nothing.
        try await with(Rig(isOn: true)) { rig in
            let check = rig.mount.hold(), first = rig.vault.hold(refuses: true)
            let launch = Task { await rig.model.bootstrap() }
            let hasAsked = await waitUntil { first.isReached }
            rig.vault.set()
            await rig.turn(false)
            await rig.turn(true)
            check.open()
            await launch.value
            first.open()
            try? await Task.sleep(for: .milliseconds(100))
            try expect(hasAsked && rig.vault.readCount == 2 && rig.model.infuseBridgeRunning, "one question for each turn, and the engine shares the last: \(rig.vault.readCount)")
            try expect(rig.model.saveShareStatus == .on, "the window goes by the last answer: \(rig.model.saveShareStatus)")
            try expect(try await rig.ask("status").result["freeBytes"] as? Int == 99, "and it works")
        }
        // Another button: the engine starts all the same, when macOS has got its answer.
        try await with(Rig(isOn: true)) { rig in
            let slow = rig.vault.hold()
            let launch = Task { await rig.model.bootstrap() }
            let isWaiting = await waitUntil { slow.isReached && rig.model.preflight.hasCompletedCheck && !rig.model.isChecking }
            let isBusy = rig.model.isBusy
            if isBusy { await rig.model.mount() }
            await letEngineAsk(rig, 1)
            slow.open()
            await launch.value
            try expect(isWaiting && isBusy, "nothing else can begin meanwhile: \(isWaiting), \(isBusy)")
            try expect(rig.model.infuseBridgeRunning && rig.vault.readCount == 1, "one question for the engine and the entry: \(rig.vault.readCount)")
        }
        // The switch, while the engine waits for the answer too: it takes the answer to the new question.
        try await with(Rig(isOn: true)) { rig in
            let first = rig.vault.hold()
            let launch = Task { await rig.model.bootstrap() }
            let isWaiting = await waitUntil { first.isReached && rig.model.isBusy }
            await letEngineAsk(rig, 1)
            await rig.turn(false)
            let second = rig.vault.hold()
            let turn = Task { await rig.turn(true) }
            let isAsked = await waitUntil { second.isReached }
            first.open()
            await letEngineAsk(rig, 2)
            second.open()
            await turn.value
            await launch.value
            try expect(isWaiting && isAsked && rig.vault.readCount == 2 && rig.model.infuseBridgeRunning, "one question for each turn: \(isWaiting), \(isAsked), \(rig.vault.readCount)")
        }
        // Without an engine nobody needs a copy, however long macOS waits for an answer.
        try await with(Rig(isOn: true)) { rig in
            let busy = try listeningSocket()
            defer { close(busy.descriptor) }
            rig.model.settings.infusePort = busy.port
            let first = rig.vault.hold()
            let launch = Task { await rig.model.bootstrap() }
            let isWaiting = await waitUntil { first.isReached && rig.model.infuseBridgeDetail.contains("端口") && !rig.model.isBusy }
            rig.vault.set()
            await rig.turn(false)
            await rig.turn(true)
            let after = rig.kept
            first.open()
            await launch.value
            try expect(isWaiting && after.forPlayers && !after.forEngine, "no copy: \(isWaiting), \(after)")
        }
        // The copy for the engine lives until the engine has taken it, and not longer than the switch is on.
        try await with(Rig(isOn: true)) { rig in
            let check = rig.mount.hold()
            let launch = Task { await rig.model.bootstrap() }
            let isKept = await waitUntil { rig.kept.forEngine && rig.kept.forPlayers }
            await rig.turn(false)
            let after = rig.kept
            check.open()
            await launch.value
            try expect(isKept && !after.forEngine && !after.forPlayers, "turning it off drops both: \(isKept), \(after)")
            try expect(rig.model.infuseBridgeRunning && rig.vault.readCount == 2, "the engine asks for itself then: \(rig.vault.readCount)")
        }
        try await with(Rig(isOn: true)) { rig in
            try rig.paths.prepare()
            let hold = rig.file("webdav-hold-listing"), count = rig.file("webdav-refresh-count")
            try Data().write(to: hold)
            let launch = Task { await rig.model.bootstrap() }
            let isStarting = await waitUntil { rig.exists(rig.file("webdav-listing-held")) }
            let during = rig.kept, refreshed = try? await rig.ask("refresh_cache")
            try? await Task.sleep(for: .milliseconds(200))
            let wasSignalled = rig.exists(count)
            try FileManager.default.removeItem(at: hold)
            await launch.value
            try expect(isStarting && during.forPlayers && !during.forEngine, "the engine has it before it is ready: \(isStarting), \(during)")
            // The signal would end an engine that is still starting.
            try expect(refreshed?.result["webdavRunning"] as? Bool == false && refreshed?.result["dirCacheRefreshed"] as? Bool == false && !wasSignalled, "nobody signals it before that: \(String(describing: refreshed))")
            try expect(rig.model.infuseBridgeRunning && !rig.kept.forEngine, "it gets ready")
            try expect(try await rig.ask("refresh_cache").result["dirCacheRefreshed"] as? Bool == true, "and then it is signalled")
        }
    }

    /// Time for the engine to ask for itself, which it must not do.
    @MainActor private static func letEngineAsk(_ rig: Rig, _ expected: Int) async {
        for _ in 0..<10 where rig.vault.readCount == expected { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The window can be closed and a quit can be refused at any moment. The app goes on, and so does the entry.
    @MainActor private static func saveShareInterruptedLaunch() async throws {
        func check(_ rig: Rig, _ name: String) async throws {
            try expect(await waitUntil { rig.isOpen && rig.kept.forPlayers }, "\(name): the entry has its sign-in, status \(rig.model.saveShareStatus)")
            try expect(rig.model.saveShareStatus == .on && rig.vault.readCount == 1, "\(name): \(rig.model.saveShareStatus), \(rig.vault.readCount)")
            try expect(try await rig.ask("status").result["freeBytes"] as? Int == 99, "\(name): and works")
            await rig.turn(false)
            try expect(rig.isClosed && rig.model.saveShareStatus == .off, "\(name): the switch works")
            await rig.turn(true)
            try expect(rig.isOpen && rig.model.saveShareStatus == .on, "\(name): in both directions")
        }
        for isClosed in [true, false] {
            let name = isClosed ? "window closed" : "quit refused"
            // While the app looks at the mount.
            try await with(Rig(isOn: true)) { rig in
                let mount = rig.mount.hold()
                let launch = Task { await rig.model.bootstrap() }
                let isChecking = await waitUntil { mount.isReached }
                rig.mount.set(.unknown)
                let quit = Task { isClosed ? false : await rig.model.shutdownNow() }
                if isClosed { launch.cancel() }
                try? await Task.sleep(for: .milliseconds(100))
                mount.open()
                let hasQuit = await quit.value
                await launch.value
                rig.mount.set(.none)
                try expect(isChecking && !hasQuit, "\(name): the app goes on")
                try await check(rig, "\(name) during the check")
            }
            // While the entry is made.
            let creation = Gate()
            try await with(Rig(isOn: true, creation: creation)) { rig in
                let launch = Task { await rig.model.bootstrap() }
                let isCreating = await waitUntil { creation.isReached }
                let mount = rig.mount.hold(.unknown)
                let quit = Task { isClosed ? false : await rig.model.shutdownNow() }
                if isClosed { launch.cancel() } else { _ = await waitUntil { mount.isReached } }
                creation.open()
                _ = await waitUntil { rig.isOpen }
                mount.open()
                let hasQuit = await quit.value
                await launch.value
                rig.mount.set(.none)
                try expect(isCreating && !hasQuit, "\(name): the app goes on")
                try await check(rig, "\(name) during the start of the entry")
            }
        }
    }

    /// What the provider renews for the entry gets to the Keychain and the engine, and the other way round.
    @MainActor private static func saveShareRenewal() async throws {
        func generation(_ rig: Rig) -> UInt64? { Mirror(reflecting: rig.model).descendant("saveShare", "some", "holder", "generation") as? UInt64 }
        try await with(Rig(isOn: true, vault: Vault("sid=first; tok=first; own=first"))) { rig in
            await rig.model.bootstrap()
            let engine = rig.model.infuseBridgeProcessIdentifier, first = generation(rig)
            ProviderStub.renew("/1/clouddrive/member", "tok=read; Path=/; Max-Age=600")
            let account = try await rig.ask("status").result["accountId"]
            try expect(await waitUntil { rig.vault.current == "sid=first; tok=read; own=first" }, "a read: \(rig.vault.current ?? "")")
            let gate = Gate()
            ProviderStub.renew("POST", "tok=write; Path=/", after: gate)
            let written = Task { try await rig.ask("create_folder", ["idempotencyKey": "key-0000000000-1", "expectedAccountId": account ?? "", "parentFolderId": "0", "parentFolderPath": "/", "name": "时轨之门"]) }
            try expect(await waitUntil { gate.isReached }, "a write is under way")
            // Meanwhile the engine renews another item, and the entry gets it.
            try Data(RcloneObscure.obscure("sid=first; tok=first; own=engine").utf8).write(to: rig.file("webdav-renew"), options: .atomic)
            try expect(await waitUntil { rig.vault.current == "sid=first; tok=read; own=engine" }, "the engine: \(rig.vault.current ?? "")")
            gate.open()
            try expect(try await written.value.result["created"] as? Bool == true, "the write goes on")
            try expect(await waitUntil { rig.vault.current == "sid=first; tok=write; own=engine" }, "a write: \(rig.vault.current ?? "")")
            try expect(first != nil && generation(rig) == first && rig.model.infuseBridgeProcessIdentifier == engine && rig.vault.readCount == 1, "the same sign-in and the same engine: \(rig.vault.readCount)")
            let sent = ProviderStub.seen.count
            _ = try await rig.ask("list_folders", ["parentFolderId": "0"])
            try expect(ProviderStub.seen.count > sent && ProviderStub.seen.dropFirst(sent).allSatisfy { $0 == "sid=first; tok=write; own=engine" }, "the next request has all of it")
            await rig.model.restartInfuseBridge()
            try expect(runtimeCookie(rig.paths.runtimeConfig) == "sid=first; tok=write; own=engine", "and so has the next engine")

            // Turned off and on while the Keychain still has the older one.
            rig.vault.answerUpdates(errSecUserCanceled)
            ProviderStub.renew("/1/clouddrive/file/sort", "tok=unsaved")
            _ = try await rig.ask("list_folders", ["parentFolderId": "0"])
            try expect(await waitUntil { rig.model.loginSaveIssue == .needsAttention }, "it cannot be stored")
            await rig.turn(false)
            await rig.turn(true)
            let again = ProviderStub.seen.count
            _ = try await rig.ask("list_folders", ["parentFolderId": "0"])
            try expect(ProviderStub.seen.dropFirst(again).first == "sid=first; tok=unsaved; own=engine", "the app's own is the newer one: \(ProviderStub.seen.last ?? "")")
            try expect(!rig.model.logs.contains { $0.contains("tok=") || $0.contains("sid=") }, "nothing of it is in the run log")
        }
        // Without an engine, and with answers that come after a new sign-in or after signing out.
        for isSignedOut in [false, true] {
            let busy = try listeningSocket()
            defer { close(busy.descriptor) }
            try await with(Rig(isOn: true, vault: Vault("sid=first; tok=first"))) { rig in
                rig.model.settings.infusePort = busy.port
                await rig.model.bootstrap()
                try expect(await waitUntil { rig.kept.forPlayers } && !rig.model.infuseBridgeActive, "no engine")
                ProviderStub.renew("/1/clouddrive/member", "tok=second")
                _ = try await rig.ask("status")
                try expect(await waitUntil { rig.vault.current == "sid=first; tok=second" }, "the entry alone: \(rig.vault.current ?? "")")
                let gate = Gate(), updates = rig.vault.updateCount
                ProviderStub.renew("/1/clouddrive/file/sort", "tok=late", after: gate)
                let late = Task { try? await rig.ask("list_folders", ["parentFolderId": "0"]) }
                try expect(await waitUntil { gate.isReached }, "asked")
                if isSignedOut { await rig.model.forgetCredential() } else { _ = await rig.model.saveCookieFromQR("sid=new; tok=new") }
                gate.open()
                _ = await late.value
                try? await Task.sleep(for: .milliseconds(300))
                try expect(rig.vault.current == (isSignedOut ? nil : "sid=new; tok=new") && rig.vault.updateCount == updates, "a late answer changes nothing: \(rig.vault.current ?? "nil")")
            }
        }
    }

    @MainActor private static func saveShareQuit() async throws {
        let rig = try Rig(isOn: true)
        try await with(rig) { rig in
            await rig.model.bootstrap()
            try expect(rig.isOpen, "open")
            // A quit that is refused changes nothing.
            let stopped = Task { withUnsafeCurrentTask { $0?.cancel() }; return await rig.model.shutdownNow() }
            try expect(await stopped.value == false && rig.isOpen, "a refused quit leaves it open")
            rig.mount.set(.unknown)
            try expect(await rig.model.shutdownNow() == false && rig.isOpen, "also one that is refused later, because nobody knows whether something is mounted")
            rig.mount.set(.none)
            try expect(try await rig.ask("status").result["freeBytes"] as? Int == 99, "and working")
            try expect(await rig.model.shutdownNow(), "quit")
            try expect(rig.channel == nil && rig.isClosed, "nothing is left for players")
            // Not even a late click opens it again.
            await rig.turn(false)
            await rig.turn(true)
            try expect(rig.channel == nil && rig.isClosed, "after the quit it stays closed: \(rig.channel ?? [:])")
            _ = await rig.model.saveCookieFromQR("sid=second")
            try expect(rig.vault.readCount <= 2 && !rig.kept.forPlayers, "and nothing is read for it or kept: \(rig.vault.readCount), \(rig.kept)")
        }
        // While the app still looks at its components.
        let components = Gate()
        try await with(Rig(isOn: true, components: components)) { rig in
            let launch = Task { await rig.model.bootstrap() }
            let isKept = await waitUntil { components.isReached && rig.kept.forPlayers && rig.kept.forEngine }
            let hasQuit = await rig.model.shutdownNow(), after = rig.kept
            components.open()
            await launch.value
            try expect(isKept && hasQuit && !after.forPlayers && !after.forEngine, "a quit drops what the launch has read: \(isKept), \(hasQuit), \(after)")
        }
        // The Keychain answers after the quit.
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            let slow = rig.vault.hold()
            let turn = Task { await rig.turn(true) }
            let isAsked = await waitUntil { slow.isReached }
            let hasQuit = await rig.model.shutdownNow()
            slow.open()
            await turn.value
            try expect(isAsked && hasQuit && !rig.kept.forPlayers, "a late answer is not kept: \(isAsked), \(hasQuit), \(rig.kept)")
        }
        // The user quits while the app is still starting.
        let creation = Gate()
        try await with(Rig(isOn: true, creation: creation)) { rig in
            let launch = Task { await rig.model.bootstrap() }
            let isCreating = await waitUntil { creation.isReached }
            let hasQuit = await rig.model.shutdownNow()
            creation.open()
            await launch.value
            try expect(isCreating && hasQuit, "quit during the launch: \(isCreating), \(hasQuit)")
            try expect(rig.channel == nil && rig.isClosed && rig.vault.readCount == 0, "nothing opens after that: \(rig.channel ?? [:]), \(rig.vault.readCount)")
        }
    }

    @MainActor private static func saveShareFailedStart() async throws {
        try await with(Rig()) { rig in
            await rig.model.bootstrap()
            let obstacle = rig.runtime.appendingPathComponent("save.sock")
            try Data("keep".utf8).write(to: obstacle)
            await rig.turn(true)
            guard case .failed = rig.model.saveShareStatus else { return try expect(false, "it cannot start: \(rig.model.saveShareStatus)") }
            try expect(rig.says("未能开启播放器转存"), "the run log says so: \(rig.model.logs)")
            try expect(rig.model.saveShareStatus.canRetry && rig.model.saveShareStatus.notice != nil && rig.vault.readCount == 1, "nothing is read for an entry that did not start: \(rig.vault.readCount)")
            try expect(rig.channel?["unavailableReason"] as? String == "start_failed" && (try Data(contentsOf: obstacle)) == Data("keep".utf8), "players are told, and the file stays")
            _ = await rig.model.saveCookieFromQR("sid=second")
            guard case .failed = rig.model.saveShareStatus else { return try expect(false, "a sign-in does not hide it") }
            try FileManager.default.removeItem(at: obstacle)
            let reads = rig.vault.readCount
            await rig.model.retrySaveShare()
            try expect(rig.isOpen && rig.model.saveShareStatus == .on && rig.vault.readCount == reads + 1, "it starts when the obstacle is gone")
            _ = try await rig.ask("status")
            try expect(Set(ProviderStub.seen) == ["sid=second"], "\(ProviderStub.seen)")
        }
        // A home folder with a path that is too long for a socket.
        let long = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("QFS-" + UUID().uuidString + String(repeating: "x", count: 60))
        try await with(Rig(long, isOn: true)) { rig in
            await rig.model.bootstrap()
            try expect(rig.model.saveShareStatus.notice?.contains("太长") == true && rig.channel?["unavailableReason"] as? String == "socket_path_too_long" && !rig.model.saveShareStatus.canRetry, "\(rig.model.saveShareStatus)")
            try expect(rig.model.infuseBridgeRunning && rig.vault.readCount == 1, "the rest of the app is not affected")
        }
    }

    @MainActor private static func saveSharePause() async throws {
        try await with(Rig(isOn: true)) { rig in
            try rig.paths.prepare()
            try Data("{".utf8).write(to: rig.file("SaveShare-Journal.json"))
            await rig.model.bootstrap()
            guard case let .paused(.until(end)) = rig.model.saveShareStatus else { return try expect(false, "paused: \(rig.model.saveShareStatus)") }
            try expect(abs(end.timeIntervalSinceNow - 86_400) < 60, "for a day: \(end.timeIntervalSinceNow)")
            let clock = DateFormatter(); clock.locale = Locale(identifier: "zh_CN"); clock.dateFormat = "HH:mm"
            let notice = rig.model.saveShareStatus.notice ?? ""
            try expect(notice.contains("暂停") && notice.contains("明天") && notice.contains(clock.string(from: end)) && !rig.model.saveShareStatus.canRetry, "the window says until when: \(notice)")
            let answer = try await rig.ask("create_folder", ["idempotencyKey": "key-0000000000-1", "expectedAccountId": try await rig.ask("status").result["accountId"] ?? "",
                                                             "parentFolderId": "0", "parentFolderPath": "/", "name": "时轨之门"])
            try expect(answer.error["reason"] as? String == "journal_corrupt", "\(answer)")
            await rig.turn(false)
            try expect(rig.model.saveShareStatus == .off, "nothing to say while it is off")
            await rig.turn(true)
            try expect(rig.model.saveShareStatus.notice == notice, "still paused")
        }
        // The end of the pause shows without a restart.
        try await with(Rig(isOn: true)) { rig in
            try rig.paths.prepare()
            let aside = rig.file("SaveShare-Journal.20260101T000000Z.00000000.corrupt")
            try Data("{".utf8).write(to: aside)
            var seen = [SaveShareStatus]()
            let watch = rig.model.$saveShareStatus.sink { seen.append($0) }
            defer { watch.cancel() }
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400 + 4)], ofItemAtPath: aside.path)
            await rig.model.bootstrap()
            try expect(await waitUntil { rig.model.saveShareStatus == .on }, "the notice goes away by itself: \(rig.model.saveShareStatus)")
            try expect(seen.contains { if case .paused(.until) = $0 { true } else { false } }, "after some seconds: \(seen)")
        }
        // A damaged file that cannot be moved.
        try await with(Rig(isOn: true)) { rig in
            try rig.paths.prepare()
            let journal = rig.file("SaveShare-Journal.json")
            try Data("{".utf8).write(to: journal)
            guard chflags(journal.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EPERM) }
            defer { chflags(journal.path, 0) }
            await rig.model.bootstrap()
            try expect(rig.model.saveShareStatus == .paused(.untilRestart), "\(rig.model.saveShareStatus)")
            try expect(rig.model.saveShareStatus.notice?.contains("重新启动") == true && !rig.model.saveShareStatus.canRetry, "the user has to restart it")
        }
    }

    @MainActor private static func saveShareEngine() async throws {
        try await with(Rig(isOn: true)) { rig in
            await rig.model.bootstrap()
            let count = rig.file("webdav-refresh-count"), engine = rig.model.infuseBridgeProcessIdentifier
            let refreshed = try await rig.ask("refresh_cache")
            try expect(refreshed.result["dirCacheRefreshed"] as? Bool == true && refreshed.result["webdavRunning"] as? Bool == true, "\(refreshed)")
            try expect(await waitUntil { (try? String(contentsOf: count, encoding: .utf8)) == "1" }, "the engine looks again")
            let account = try await rig.ask("status").result["accountId"] ?? ""
            let created = try await rig.ask("create_folder", ["idempotencyKey": "key-0000000000-1", "expectedAccountId": account, "parentFolderId": "0", "parentFolderPath": "/", "name": "时轨之门"])
            try expect(created.result["created"] as? Bool == true && created.result["dirCacheRefreshed"] as? Bool == true, "\(created)")
            try expect(await waitUntil { (try? String(contentsOf: count, encoding: .utf8)) == "2" }, "and again after a write")
            try expect(await waitUntil { rig.says("已新建文件夹") }, "the run log has a line")
            try expect(rig.model.logs.filter { $0.contains("新建文件夹") || $0.contains("转存") }.count == 1, "one line for one write: \(rig.model.logs)")
            try expect(!rig.model.logs.contains { $0.contains("时轨之门") || $0.contains("new_1") || $0.contains("sid=") }, "which names nothing: \(rig.model.logs)")
            try expect(rig.model.infuseBridgeProcessIdentifier == engine && rig.model.infuseBridgeRunning, "the engine is still the same")
            await rig.model.disconnectInfuseBridge()
            let stopped = try await rig.ask("refresh_cache")
            try expect(stopped.result["dirCacheRefreshed"] as? Bool == false && stopped.result["webdavRunning"] as? Bool == false, "a stopped engine: \(stopped)")
            await rig.model.restartInfuseBridge()
            try expect(try await rig.ask("refresh_cache").result["dirCacheRefreshed"] as? Bool == true, "a new engine")
            kill(rig.model.infuseBridgeProcessIdentifier ?? 0, SIGKILL)
            try expect(await waitUntil { !rig.model.infuseBridgeActive }, "the engine is gone")
            try expect(try await rig.ask("refresh_cache").result["webdavRunning"] as? Bool == false, "which players see")
        }
        for (event, text) in [(SaveShareEntry.Event.saved(files: 12), "转存完成：12 个文件"), (.saved(files: nil), "转存完成，但没有找到文件，请到网盘里查看"), (.saved(files: 0), "转存完成，但没有找到文件，请到网盘里查看"), (.createdFolder, "已新建文件夹"),
                              (.unclear(isFolder: false, isFromEarlierRun: false), "转存结果未知，请到网盘里查看"), (.unclear(isFolder: true, isFromEarlierRun: false), "新建文件夹结果未知，请到网盘里查看"),
                              (.unclear(isFolder: false, isFromEarlierRun: true), "上次退出前的转存结果未知，请到网盘里查看"), (.unclear(isFolder: true, isFromEarlierRun: true), "上次退出前的新建文件夹结果未知，请到网盘里查看")] {
            try expect(AppModel.text(event) == text, "\(event): \(AppModel.text(event))")
        }
    }

    @MainActor private static func saveShareRecords() async throws {
        try await with(Rig()) { rig in
            try rig.paths.prepare()
            // What an app leaves that was killed while it saved something.
            let journal = rig.file("SaveShare-Journal.json"), records = rig.file("SaveShare-Records.jsonl"), older = rig.file("SaveShare-Records.1.jsonl")
            let entry: [String: Any] = ["idempotencyKey": "key-0000000000-1", "op": "save_share", "accountId": "acct_" + String(repeating: "0", count: 32),
                                        "fingerprintHmac": String(repeating: "a", count: 64), "state": "dispatched_unknown", "dispatchedAt": Date().addingTimeInterval(-60).formatted(.iso8601)]
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "entries": [entry]]).write(to: journal)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
            await rig.model.bootstrap()
            try expect(await waitUntil { rig.says("上次退出前的转存结果未知，请到网盘里查看") }, "an interrupted save is mentioned: \(rig.model.logs)")
            try Data("{}\n".utf8).write(to: older)
            let kept = try Data(contentsOf: journal)
            try expect(rig.exists(records), "and recorded")
            // It can be cleared while the switch is off.
            rig.model.clearSaveRecords()
            try expect(!rig.exists(records) && !rig.exists(older) && rig.says("已清除保存记录"), "the records are gone")
            try expect(try Data(contentsOf: journal) == kept, "but not what prevents saving twice")
            try FileManager.default.createDirectory(at: records, withIntermediateDirectories: false)
            rig.model.clearSaveRecords()
            try expect(rig.says("无法清除保存记录"), "a failure is mentioned: \(rig.model.logs.last ?? "")")
        }
    }

    private static func keptSettings(_ defaults: UserDefaults) -> AppSettings? {
        defaults.data(forKey: "QuarkFS.settings.v1").flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    }
}
