import Darwin
import Foundation
import QuarkFSCore

/// Only fabricated values enter this fixture; assertions name the category, never the marker contents.
private final class R1RedactionProvider: @unchecked Sendable {
    enum Step: Equatable { case member, account, list }
    static let user = "R1-only-user-private"
    static let message = "R1-provider-message-marker"
    static let address = "https://fixture.invalid/R1-error-address"
    static let folder = "雾港的回声"
    private let lock = NSLock()
    private var refused: Step?, refusals = 0, broken = false, carriedCookie = false
    func refuse(_ step: Step?, broken: Bool = false) { lock.withLock { refused = step; refusals = 0; self.broken = broken; carriedCookie = false } }
    /// The refused request did carry the marker that must not turn up anywhere else.
    var cookieReached: Bool { lock.withLock { carriedCookie } }
    var errorCalls: Int { lock.withLock { refusals } }
    func answer(_ e: SaveShareEndpoint) throws -> SaveShareFixtureResponse {
        let step: Step
        switch e { case .member: step = .member; case .accountInfo: step = .account; default: step = .list }
        let (denied, broken) = lock.withLock { () -> (Bool, Bool) in
            if step == refused { refusals += 1; carriedCookie = SaveShareStub.cookie == SaveShareR1Fixture.syntheticCookie; return (true, self.broken) }
            return (false, false)
        }
        if broken {
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                          userInfo: [NSURLErrorFailingURLStringErrorKey: Self.address, NSLocalizedDescriptionKey: Self.message])
        }
        let obj: [String: Any]
        if denied {
            obj = ["status": 503, "code": 42, "msg": Self.message + " " + Self.address,
                   "data": ["mobilekps": Self.user, "file_name": Self.folder]]
        } else {
            switch e {
            case .member: obj = ["code": 0, "status": 200, "data": ["total_capacity": 1000, "use_capacity": 20]]
            case .accountInfo: obj = ["success": true, "code": "OK", "data": ["mobilekps": Self.user]]
            default: obj = ["code": 0, "status": 200, "data": ["list": [["dir": true, "fid": "f1", "file_name": Self.folder]]]]
            }
        }
        return .init(status: denied ? 503 : 200, body: try JSONSerialization.data(withJSONObject: obj))
    }
}
private func r1Text(_ value: Any) -> [String] {
    if let s = value as? String { return [s] }
    if let a = value as? [Any] { return a.flatMap(r1Text) }
    if let o = value as? [String: Any] { return Array(o.keys) + o.values.flatMap(r1Text) }
    return []
}
func runSaveShareR1Redaction(base: URL, groups: inout [String]) throws {
    let backend = R1RedactionProvider()
    let f = try SaveShareR1Fixture(base, "r1redact", provider: { try backend.answer($0) })
    defer { try? f.owner.stop(quitting: true) }
    let t = try f.start()
    let markers = [("cookie", SaveShareR1Fixture.syntheticCookie), ("token", t), ("user", R1RedactionProvider.user),
                   ("message", R1RedactionProvider.message), ("URL", R1RedactionProvider.address), ("folder", R1RedactionProvider.folder)]
    func scan(_ strings: [String], allowing: String? = nil) throws {
        for (label, marker) in markers where label != allowing {
            try ssRequire(!strings.contains { $0.contains(marker) }, "T9 redaction: " + label)
        }
    }
    func scanFiles() throws {
        let manager = FileManager.default
        guard let files = manager.enumerator(at: f.root, includingPropertiesForKeys: nil,
                                             options: [], errorHandler: nil) else { throw SaveChannelTestError("T9 fixture enumeration") }
        // Foundation may enumerate /tmp via /private/tmp. Identify the one authorized
        // entry by its real parent and file identity, not by textual path or name alone.
        var runtime = stat(), originalCredential = stat(), originalChannel = stat()
        try ssRequire(lstat(f.paths.runtime.path, &runtime) == 0 && lstat(f.paths.credential.path, &originalCredential) == 0 &&
                      lstat(f.paths.channel.path, &originalChannel) == 0 && originalCredential.st_nlink == 1,
                      "T9 locate the one canonical credential entry")
        func same(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }
        var sawChannel = false, sawCredential = false
        for case let file as URL in files {
            var attributes = stat()
            try ssRequire(lstat(file.path, &attributes) == 0, "T9 enumerate fixture entry")
            guard attributes.st_mode & S_IFMT == S_IFREG else { continue }
            let bytes = try Data(contentsOf: file)
            var strings = [String(decoding: bytes, as: UTF8.self)]
            if let obj = try? JSONSerialization.jsonObject(with: bytes) { strings += r1Text(obj) }
            var parent = stat()
            try ssRequire(lstat(file.deletingLastPathComponent().path, &parent) == 0, "T9 enumerate fixture parent")
            let inRuntime = same(parent, runtime)
            let credential = inRuntime && file.lastPathComponent == f.paths.credential.lastPathComponent &&
                same(attributes, originalCredential)
            if credential {
                sawCredential = true
                try ssRequire(try ssFile(file)["token"] as? String == t, "T9 credential positive control")
            }
            if inRuntime && file.lastPathComponent == f.paths.channel.lastPathComponent && same(attributes, originalChannel) {
                sawChannel = true
            }
            try scan(strings, allowing: credential ? "token" : nil)
        }
        try ssRequire(sawChannel && sawCredential, "T9 audited actual channel and credential records")
    }
    let peer = try f.peer(); defer { peer.finish() }
    let status = try ssRequest(t), list = try ssRequest(t, id: "list", op: "list_folders")
    for (step, broken) in [R1RedactionProvider.Step.member, .account, .list].flatMap({ [($0, false), ($0, true)] }) {
        backend.refuse(nil); f.holder.install(SaveShareR1Fixture.syntheticCookie)
        if step == .list {
            let healthy = try peer.round(status)
            try ssRequire(healthy["ok"] as? Bool == true, "T9 cached the synthetic account")
            try scan(r1Text(healthy))
        }
        backend.refuse(step, broken: broken)
        let failure = try peer.round(step == .list ? list : status)
        try ssRequire(failure["ok"] as? Bool == false && backend.errorCalls == 1, "T9 observed selected provider error")
        try ssRequire(backend.cookieReached, "T9 the request carried the cookie marker")
        try scan(r1Text(failure)); try scanFiles()
    }
    backend.refuse(nil)
    let success = try peer.round(list)
    let folders = (success["result"] as? [String: Any])?["folders"] as? [[String: Any]]
    try ssRequire(success["ok"] as? Bool == true && folders?.first?["name"] as? String == R1RedactionProvider.folder,
                  "T9 successful listing is the folder-name positive control")
    try scan(r1Text(success), allowing: "folder"); try scanFiles()
    groups.append("T9 three endpoint error envelopes and connection errors, successful listing, recursive local file redaction")
}
