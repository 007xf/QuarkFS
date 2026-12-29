import Foundation
import QuarkFSCore

/// A drive with folders, and one share. The answers have the fields that the
/// provider was measured to send to its web page, as far as they matter here.
/// Not every one of them was seen in an answer to QuarkFS.
final class SaveShareDrive: @unchecked Sendable {
    struct Entry: Sendable {
        /// `name` is in the provider's own form. `size` and `id` are absent in a damaged entry.
        var id: String?
        var name: String, isFolder = false
        var size: Int?, type: String?, token: String?
        static func folder(_ id: String?, _ name: String) -> Entry { .init(id: id, name: name, isFolder: true, size: 0, type: nil, token: id.map { "t/" + $0 }) }
        static func file(_ id: String?, _ name: String, _ size: Int? = 1, type: String? = nil) -> Entry {
            .init(id: id, name: name, size: size, type: type, token: id.map { "t/" + $0 })
        }
        fileprivate var json: [String: Any] {
            var o: [String: Any] = ["file_name": name, "dir": isFolder]
            o["fid"] = id; o["size"] = size; o["format_type"] = type; o["share_fid_token"] = token
            return o
        }
    }
    static let share = "share-mark_1", passcode = "passcode-mark", shareToken = "token-mark+/=", user = "user-mark", task = "task-mark+/="
    static let link = "https://pan.quark.cn/s/" + share

    private let lock = NSLock()
    /// The children of each folder, by its ID.
    private var drive: [String: [Entry]], shared: [String: [Entry]]
    private var hidden = [String: Int](), created = 0, states = [Int?]()
    private var special: (@Sendable (SaveShareEndpoint) async throws -> SaveShareFixtureResponse?)?
    /// What the finished task says is new; nil for the truth.
    private var reported: (([String]) -> Any?)?
    private var newIDs = [String](), quota = (total: 1_000_000, used: 0), isOwn = false
    /// How many listings of a folder do not show a new entry yet.
    var delay = 0

    init(_ drive: [String: [Entry]] = ["0": [.folder("f_1", "电影")], "f_1": []], share: [String: [Entry]] = ["0": [.file("s_1", "星环战记.mkv", 10)]]) {
        self.drive = drive; shared = share
    }
    func children(of folder: String) -> [Entry] { lock.withLock { drive[folder] ?? [] } }
    func set(_ folder: String, _ entries: [Entry]) { lock.withLock { drive[folder] = entries } }
    func setShare(_ entries: [String: [Entry]]) { lock.withLock { shared = entries } }
    func setQuota(total: Int, used: Int) { lock.withLock { quota = (total, used) } }
    /// The share was made by the user of the drive.
    func own() { lock.withLock { isOwn = true } }
    /// `data.status` of one poll after the other; then 2.
    func setStates(_ values: [Int?]) { lock.withLock { states = values } }
    func report(_ change: @escaping ([String]) -> Any?) { lock.withLock { reported = change } }
    /// Asked before every answer; nil means the usual one.
    func instead(_ answer: (@Sendable (SaveShareEndpoint) async throws -> SaveShareFixtureResponse?)?) { lock.withLock { special = answer } }

    static func json(_ object: Any, _ status: Int = 200) -> SaveShareFixtureResponse {
        .init(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }
    static func data(_ data: [String: Any], total: Int? = nil) -> SaveShareFixtureResponse {
        var o: [String: Any] = ["code": 0, "status": 200, "data": data]
        if let total { o["metadata"] = ["_total": total] }
        return json(o)
    }
    @Sendable func answer(_ endpoint: SaveShareEndpoint) async throws -> SaveShareFixtureResponse {
        if let special = lock.withLock({ special }), let answer = try await special(endpoint) { return answer }
        return usual(endpoint)
    }
    func usual(_ endpoint: SaveShareEndpoint) -> SaveShareFixtureResponse {
        lock.lock(); defer { lock.unlock() }
        func page(_ entries: [Entry], _ number: Int, _ size: Int) -> [[String: Any]] { entries.dropFirst((number - 1) * size).prefix(size).map(\.json) }
        switch endpoint {
        case .member: return Self.data(["total_capacity": quota.total, "use_capacity": quota.used])
        case .accountInfo: return Self.json(["success": true, "code": "OK", "data": ["mobilekps": Self.user]])
        case let .list(parent, number, size):
            guard let all = drive[parent] else { return Self.json(["code": 23018, "status": 404, "message": "message-mark"], 404) }
            let shown = all.filter { hidden[$0.id ?? ""] ?? 0 == 0 }
            for id in all.compactMap(\.id) { hidden[id] = hidden[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
            return Self.data(["list": page(shown, number, size)], total: shown.count)
        case .shareToken: return Self.data(["stoken": Self.shareToken, "title": "晴空物语"])
        case let .shareDetail(_, _, parent, number):
            let all = shared[parent] ?? []
            return Self.data(["is_owner": isOwn ? 1 : 0, "list": page(all, number, 50)], total: all.count)
        case let .createFolder(parent, name):
            created += 1
            let id = "new_\(created)"
            add(.folder(id, name), to: parent)
            return Self.data(["finish": true, "fid": id])
        case let .save(_, _, ids, _, destination):
            newIDs = (shared["0"] ?? []).filter { ids.contains($0.id ?? "") }.map { copy($0, to: destination, isTop: true) }
            return Self.data(["task_id": Self.task])
        case .task:
            if !states.isEmpty {
                let state = states.removeFirst()
                let none: [String: Any] = ["save_as_top_fids": [String]()]
                return Self.data(state.map { ["task_id": Self.task, "status": $0, "save_as": none] } ?? [:])
            }
            var data: [String: Any] = ["task_id": Self.task, "status": 2]
            if let list = reported.map({ $0(newIDs) }) ?? newIDs { data["save_as"] = ["save_as_top_fids": list] }
            return Self.data(data)
        }
    }
    private func add(_ entry: Entry, to parent: String, isTop: Bool = true) {
        if isTop, delay > 0, let id = entry.id { hidden[id] = delay }
        // Folders come first, and the newest before the others, as the provider is asked to sort them.
        let all = drive[parent] ?? []
        drive[parent, default: []].insert(entry, at: entry.isFolder ? 0 : all.firstIndex { !$0.isFolder } ?? all.count)
        if entry.isFolder, let id = entry.id { drive[id] = [] }
    }
    private func copy(_ entry: Entry, to parent: String, isTop: Bool) -> String {
        created += 1
        var own = entry
        let id = "new_\(created)"
        // A damaged entry stays one.
        own.id = isTop || entry.id != nil ? id : nil; own.token = nil
        add(own, to: parent, isTop: isTop)
        if entry.isFolder { for child in shared[entry.id ?? ""] ?? [] { _ = copy(child, to: id, isTop: false) } }
        return id
    }
}

/// The real chain, a fake drive below it, and the files that a write leaves.
final class WriteRig {
    final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0, ready = true
        var signals: Int { lock.withLock { count } }
        func stop() { lock.withLock { ready = false } }
        func signal() -> Bool { lock.withLock { if ready { count += 1 }; return ready } }
    }
    let drive: SaveShareDrive, rig: ProviderRig, engine = Engine(), account: String
    private let known: Int
    var folder: URL { rig.directory }

    init(_ base: URL, _ drive: SaveShareDrive = .init(), at directory: URL? = nil, limits adjust: (inout SaveShareLimits) -> Void = { _ in },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, wall: @escaping @Sendable () -> Date = { Date() },
         report: @escaping @Sendable (SaveShareEntry.Event) -> Void = { _ in }, renewed: @escaping SaveShareCookieHolder.Renewed = { _, _, _ in }) async throws {
        self.drive = drive
        let engine = engine
        rig = try ProviderRig(base, at: directory, limits: { $0.pollInterval = 0.01; adjust(&$0) }, refresh: { engine.signal() }, now: now, wall: wall, report: report, renewed: renewed, drive.answer)
        let status = try await rig.call("status")
        guard let id = status.result["accountId"] as? String else { throw ProviderCheck("no account: \(status.error)") }
        account = id
        known = rig.stub.endpoints.count
    }
    /// What the provider was asked since the account is known.
    var calls: [SaveShareEndpoint] { Array(rig.stub.endpoints.dropFirst(known)) }
    var cookies: [String] { Array(rig.stub.cookies.dropFirst(known)) }
    var writes: Int { calls.filter { if case .save = $0 { true } else if case .createFolder = $0 { true } else { false } }.count }

    static let key = "key-0000000000-1"
    func folderRequest(_ change: [String: Any] = [:]) -> [String: Any] {
        ["idempotencyKey": Self.key, "expectedAccountId": account, "parentFolderId": "f_1", "parentFolderPath": "/电影", "name": "时轨之门"]
            .merging(change) { $1 }
    }
    func saveRequest(_ change: [String: Any] = [:]) -> [String: Any] {
        ["idempotencyKey": Self.key, "expectedAccountId": account, "shareUrl": SaveShareDrive.link, "passcode": SaveShareDrive.passcode,
         "destinationFolderId": "f_1", "destinationFolderPath": "/电影"].merging(change) { $1 }
    }
    func createFolder(_ change: [String: Any] = [:]) async throws -> ProviderRig.Reply { try await rig.call("create_folder", folderRequest(change)) }
    func save(_ change: [String: Any] = [:]) async throws -> ProviderRig.Reply { try await rig.call("save_share", saveRequest(change)) }

    func journal() throws -> [[String: Any]] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("SaveShare-Journal.json")) else { return [] }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["entries"] as? [[String: Any]] ?? []
    }
    func states() throws -> [String] { try journal().compactMap { $0["state"] as? String } }
    func records() throws -> [[String: Any]] {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("SaveShare-Records.jsonl"), encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:] }
    }
    func outcomes() throws -> [String] { try records().compactMap { $0["outcome"] as? String } }
    /// Neither sent nor written down anywhere, so the same key can be used again.
    func isUntouched() throws -> Bool { try writes == 0 && journal().isEmpty && records().isEmpty && engine.signals == 0 }
}
