import Foundation

struct SaveShareFolder: Encodable, Sendable { let folderId: String; let name: String }
struct SaveSharePage: Encodable, Sendable {
    let accountId: String, parentFolderId: String
    let folders: [SaveShareFolder]
    let skippedFolderCount: Int, page: Int, hasMore: Bool
}
struct SaveShareQuota: Sendable { let total: Int64, used: Int64 }
package enum SaveShareProgress: Sendable { case running, done([String]), failed }

public final class SaveShareProviderClient: Sendable {
    private let transport: SaveShareTransport
    /// The configuration is a parameter for tests only.
    public init(configuration: URLSessionConfiguration = .ephemeral) { transport = SaveShareTransport(configuration: configuration) }

    /// Nothing is stored, added to a request or answered from a cache; the rest
    /// of `base`, such as protocol classes, proxies and time limits, is kept.
    public static func hardenedConfiguration(from base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration {
        let own = base.copy() as! URLSessionConfiguration
        own.httpCookieStorage = nil
        own.httpShouldSetCookies = false
        own.httpCookieAcceptPolicy = .never
        own.httpAdditionalHeaders = nil
        own.urlCache = nil
        own.urlCredentialStorage = nil
        own.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        own.waitsForConnectivity = false
        return own
    }

    private func response(_ receive: @Sendable ([String]) -> Void,
                          _ send: () async throws -> SaveShareHTTPAnswer) async throws -> (Int, SaveShareJSONObject?) {
        let answer: SaveShareHTTPAnswer
        do { answer = try await send(); try Task.checkCancellation() }
        catch { throw SaveShareFailure(.unknownCause) }
        guard (100...599).contains(answer.status) else { throw SaveShareFailure(.unknownCause) }
        guard !(300...399).contains(answer.status) else { throw SaveShareFailure(.unknownCause, httpStatus: answer.status) }
        if !answer.setCookie.isEmpty { receive(answer.setCookie) }
        // HTTP 401 is definitive independently of an error document, including
        // a malformed body; account/info remaps this separately below.
        if answer.status == 401 { throw SaveShareFailure(.notSignedIn, httpStatus: 401) }
        guard let body = answer.body else { throw SaveShareFailure(.unknownCause, httpStatus: answer.status) }
        return (answer.status, SaveShareJSONReader.parse(body)?.object)
    }
    /// `data` of the answer, and the whole answer for what stands next to `data`.
    private func drive(_ endpoint: SaveShareEndpoint, cookie: String, limit: Int,
                       receive: @Sendable ([String]) -> Void) async throws -> (data: SaveShareJSONObject, root: SaveShareJSONObject) {
        try Self.drive(try await response(receive) { try await transport.send(endpoint, cookie: cookie, limit: limit) })
    }
    private static func drive(_ answer: (status: Int, root: SaveShareJSONObject?)) throws -> (data: SaveShareJSONObject, root: SaveShareJSONObject) {
        let (status, root) = answer
        let code = root?["code"]?.int64.flatMap { Int(exactly: $0) }
        if (200...299).contains(status) || (400...499).contains(status), code == 31001 {
            throw SaveShareFailure(.notSignedIn, httpStatus: status, providerCode: code)
        }
        guard (200...299).contains(status), let root, code == 0, let envelope = root["status"]?.int64,
              (envelope == 0 || envelope == 200), let data = root["data"]?.object else {
            throw SaveShareFailure(.unknownCause, httpStatus: status, providerCode: code)
        }
        return (data, root)
    }
    func quota(cookie: String, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> SaveShareQuota {
        let d = try await drive(.member, cookie: cookie, limit: limit, receive: receive).data
        guard let total = d["total_capacity"]?.int64, let used = d["use_capacity"]?.int64, total >= 0, used >= 0 else {
            throw SaveShareFailure(.unknownCause)
        }
        return SaveShareQuota(total: total, used: used)
    }

    /// Transform the raw user identifier inside the decoder; it is never a
    /// result or diagnostic and cannot be forwarded outside this method.
    func account(cookie: String, limit: Int, receive: @Sendable ([String]) -> Void, derive: (String) throws -> String) async throws -> String {
        do {
            let (status, obj) = try await response(receive) { try await transport.send(.accountInfo, cookie: cookie, limit: limit) }
            guard (200...299).contains(status), obj?["success"]?.bool == true, obj?["code"]?.string != nil,
                  obj?["msg"]?.string != nil, let id = obj?["data"]?.object?["user_id"] else { throw SaveShareFailure(.unknownCause) }
            if let s = id.string, !s.isEmpty { return try derive(s) }
            if case let .number(token) = id, !token.utf8.contains(46), !token.utf8.contains(69), !token.utf8.contains(101) {
                // Provider IDs are opaque: no Double conversion, truncation to
                // Int64, or rounding of an unsigned 64-bit JSON integer.
                return try derive(token.utf8.elementsEqual("-0".utf8) ? "0" : token)
            }
        } catch { /* All failures of this distinct envelope mean identity unavailable, never signed out. */ }
        throw SaveShareFailure(.unknownCause, reason: .identityUnavailable)
    }
    func folders(parent: String, page: Int, size: Int, account: String, cookie: String, limit: Int,
                 receive: @Sendable ([String]) -> Void) async throws -> SaveSharePage {
        let d = try await drive(.list(parent: parent, page: page, size: size), cookie: cookie, limit: limit, receive: receive).data
        guard case let .array(entries)? = d["list"], entries.count <= size else { throw SaveShareFailure(.unknownCause) }
        var folders = [SaveShareFolder](), skipped = 0
        for entry in entries {
            guard let o = entry.object else { throw SaveShareFailure(.unknownCause) }
            guard o["dir"]?.bool == true else { continue }
            guard let id = o["fid"]?.string, SaveShareWire.identifier(id), let raw = o["file_name"]?.string,
                  let name = SaveShareName.decodeFileName(raw), SaveShareName.isPathSegment(name) else {
                skipped += 1; continue
            }
            folders.append(.init(folderId: id, name: name))
        }
        return SaveSharePage(accountId: account, parentFolderId: parent, folders: folders,
                             skippedFolderCount: skipped, page: page, hasMore: entries.count == size)
    }

    /// One page of a folder of the drive. A page that is not full is the last one,
    /// as it is for the engine; what the total counts is not known.
    func entries(of folder: String, page: Int, cookie: String, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> SaveShareListing {
        let size = 200
        return try SaveShareListing(try await drive(.list(parent: folder, page: page, size: size), cookie: cookie, limit: limit, receive: receive).root,
                                    pageSize: size, usesTotal: false)
    }

    func grant(share id: String, passcode: String?, cookie: String, limit: Int,
               receive: @Sendable ([String]) -> Void) async throws -> SaveShareGrant {
        do {
            let endpoint = SaveShareEndpoint.shareToken(id: id, passcode: passcode ?? "")
            return try SaveShareInspectAnswer.grant(try await drive(endpoint, cookie: cookie, limit: limit, receive: receive).data)
        } catch let failure as SaveShareFailure {
            throw SaveShareInspectAnswer.refusal(failure, passcodeGiven: passcode != nil)
        }
    }
    func listing(share id: String, token: String, folder: String, page: Int, cookie: String, limit: Int,
                 receive: @Sendable ([String]) -> Void) async throws -> SaveShareListing {
        let endpoint = SaveShareEndpoint.shareDetail(id: id, token: token, parent: folder, page: page)
        do {
            return try SaveShareInspectAnswer.listing(try await drive(endpoint, cookie: cookie, limit: limit, receive: receive).root,
                                                      pageSize: SaveShareEndpoint.sharePageSize)
        } catch let failure as SaveShareFailure {
            throw SaveShareInspectAnswer.refusal(failure, passcodeGiven: nil)
        }
    }

    // MARK: Writes

    package func seal(_ write: SaveShareWrite, cookie: String) throws -> SaveShareSealedWrite { try SaveShareTransport.seal(write, cookie: cookie) }

    /// The ID of the new folder.
    package func createFolder(_ write: SaveShareSealedWrite, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> String {
        try await written(write, limit, receive) { data in data["fid"]?.string.flatMap { SaveShareWire.identifier($0) ? $0 : nil } }
    }
    /// The task in which the provider saves the share.
    package func save(_ write: SaveShareSealedWrite, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> String {
        try await written(write, limit, receive) { data in data["task_id"]?.string.flatMap { $0.isEmpty ? nil : $0 } }
    }
    /// Once a write is sent, every failure means that it may have happened.
    private func written(_ write: SaveShareSealedWrite, _ limit: Int, _ receive: @Sendable ([String]) -> Void,
                         _ result: (SaveShareJSONObject) -> String?) async throws -> String {
        let data: SaveShareJSONObject
        do { data = try Self.drive(try await response(receive) { try await transport.sendOnce(write, limit: limit) }).data }
        catch { throw Self.outcomeUnknown(error) }
        guard let id = result(data) else { throw SaveShareFailure(.outcomeUnknown, reason: .unrecognizedProviderResponse) }
        return id
    }
    static func outcomeUnknown(_ error: Error) -> SaveShareFailure {
        let failure = error as? SaveShareFailure
        if let failure, failure.kind == .outcomeUnknown { return failure }
        guard let failure, let status = failure.httpStatus else { return .init(.outcomeUnknown, reason: .transportLost) }
        if (200...299).contains(status), [nil, 0].contains(failure.providerCode) { return .init(.outcomeUnknown, reason: .unrecognizedProviderResponse) }
        return .init(.outcomeUnknown, httpStatus: status, providerCode: failure.providerCode, reason: .providerErrorAfterDispatch)
    }

    /// Measured with the web page: 0 while the task runs, then 2, and the place of
    /// the new IDs. That 3 means a failure is known from other tasks only.
    package func progress(of task: String, poll: Int, cookie: String, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> SaveShareProgress {
        let data = try await drive(.task(id: task, poll: poll), cookie: cookie, limit: limit, receive: receive).data
        switch data["status"]?.int64 {
        case 2:
            guard case let .array(list)? = data["save_as"]?.object?["save_as_top_fids"] else { return .done([]) }
            var known = Set<String>()
            return .done(list.compactMap(\.string).filter { SaveShareWire.identifier($0) && known.insert($0).inserted })
        case 3: return .failed
        default: return .running
        }
    }
}
