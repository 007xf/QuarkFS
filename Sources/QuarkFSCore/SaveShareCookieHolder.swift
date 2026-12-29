import CryptoKit
import Foundation
import Security

struct SaveShareStatusData: Sendable {
    let signedIn: Bool
    var unavailable = false
    var account: String?
    var quota: SaveShareQuota?
}
/// What one request works with: the cookie and the generation it belongs to,
/// taken together. Never log or print it.
struct SaveShareSnapshot: Sendable {
    let generation: UInt64
    /// Nil if it was not loaded, empty if the provider has taken all of it away.
    let cookie: String?
    let account: String?
    let cached: (ContinuousClock.Instant, SaveShareStatusData)?
    /// How many writes had ended by then.
    let writes: UInt64
}

public final class SaveShareCookieHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var cookie: String?
    private var generation: UInt64 = 0
    private var account: String?
    private var status: (ContinuousClock.Instant, SaveShareStatusData)?
    private var writes: UInt64 = 0
    /// The sign-in as it was given, without what the provider has renewed since.
    private var installed: String?
    /// What the provider has renewed, when it came, in nanoseconds since 1970, and for which sign-in.
    package typealias Renewed = @Sendable (_ headers: [String], _ time: Int64, _ generation: UInt64) -> Void
    private let renewed: Renewed
    package init(renewed: @escaping Renewed = { _, _, _ in }) { self.renewed = renewed }
    public func install(_ cookie: String) { reset(cookie.isEmpty ? nil : cookie) }
    public func clear() { reset(nil) }
    private func reset(_ value: String?) {
        lock.lock(); defer { lock.unlock() }
        cookie = value; installed = value; generation &+= 1; account = nil; status = nil
    }
    func snapshot() -> SaveShareSnapshot {
        lock.lock(); defer { lock.unlock() }
        return .init(generation: generation, cookie: cookie, account: account, cached: status, writes: writes)
    }
    func current<T>(_ g: UInt64, _ f: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard generation == g else { throw GenerationChanged() }
        return try f()
    }
    struct GenerationChanged: Error {}
    func store(account id: String, generation g: UInt64) throws {
        try current(g) { account = id }
    }
    /// Not if a write has ended since the snapshot, because it has changed the free space.
    func store(status s: SaveShareStatusData, at time: ContinuousClock.Instant, for snapshot: SaveShareSnapshot) throws {
        try current(snapshot.generation) { if writes == snapshot.writes { status = (time, s) } }
    }
    /// Also if it belongs to an earlier sign-in, which may be of the same account.
    func writeEnded() { lock.withLock { status = nil; writes &+= 1 } }
    package func merge(_ headers: [String], generation g: UInt64) {
        try? current(g) {
            guard let current = cookie else { return }
            cookie = Self.merging(current, headers: headers)
        }
        report(headers, generation: g)
    }
    /// For the app alone: a write keeps its renewals out of the shared cookie.
    package func report(_ headers: [String], generation g: UInt64) {
        guard !headers.isEmpty, (try? current(g, { cookie != nil })) == true else { return }
        renewed(headers, Int64(clock_gettime_nsec_np(CLOCK_REALTIME)), g)
    }
    /// The sign-in that a report belongs to. Nil if there has been another one since.
    package func held(_ g: UInt64) -> String? { try? current(g) { installed } }
    /// What the app has renewed, here or elsewhere. It is the same sign-in: requests
    /// under way go on. Does not bring back a sign-in that is not here.
    package func renew(_ pairs: String) {
        lock.withLock {
            guard let current = cookie, !current.isEmpty else { return }
            cookie = SaveShareCookieMerge.setting(SaveShareCookieMerge.changes(from: current, to: pairs), in: current)
        }
    }

    public static func merging(_ input: String, headers: [String], now: Date = Date()) -> String {
        SaveShareCookieMerge.merge(input, headers: headers, now: now)
    }
}

enum SaveShareAccount {
    private struct Record: Codable { let schemaVersion: Int; let secret: String }
    private static func base64url(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func key(at url: URL) throws -> Data {
        func existing() throws -> Data? {
            let data: Data?
            do { data = try PrivateStateFile.read(url) }
            catch let error as POSIXError where error.code == .EFBIG { return nil }
            guard let raw = data, let obj = SaveShareJSONReader.parse(raw)?.object,
                  obj["schemaVersion"]?.int64 == 1, let secret = obj["secret"]?.string, secret.utf8.count == 43 else { return nil }
            let b64 = secret.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")+"="
            guard let bytes = Data(base64Encoded: b64), bytes.count == 32, base64url(bytes) == secret else { return nil }
            return bytes
        }
        if let found = try existing() { return found }
        return try PrivateStateFile.withRepairLock(for: url) {
            if let found = try existing() { return found }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw SaveShareFailure(.unknownCause, reason: .identityUnavailable) }
            let data = Data(bytes)
            let record = Record(schemaVersion: 1, secret: base64url(data))
            try PrivateStateFile.publish(JSONEncoder().encode(record), to: url)
            return data
        }
    }
    static func derive(_ raw: String, at url: URL) throws -> String { "acct_" + (try mac("account-id", raw, at: url).prefix(32)) }
    /// Each purpose has a key of its own, derived from the secret of this installation.
    static func mac(_ purpose: String, _ text: String, at url: URL) throws -> String {
        let secret = try key(at: url)
        let sub = HMAC<SHA256>.authenticationCode(for: Data(purpose.utf8), using: SymmetricKey(data: secret))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(sub)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}
