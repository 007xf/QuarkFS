import Foundation

struct SaveShareFolder: Encodable, Sendable { let folderId: String; let name: String }
struct SaveSharePage: Encodable, Sendable {
    let accountId: String, parentFolderId: String
    let folders: [SaveShareFolder]
    let skippedFolderCount: Int, page: Int, hasMore: Bool
}
struct SaveShareQuota: Sendable { let total: Int64, used: Int64 }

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

    private func response(_ endpoint: SaveShareEndpoint, cookie: String, limit: Int,
                          receive: @Sendable ([String]) -> Void) async throws -> (Int, SaveShareJSONObject?) {
        let answer: SaveShareHTTPAnswer
        do { answer = try await transport.get(endpoint, cookie: cookie, limit: limit); try Task.checkCancellation() }
        catch { throw SaveShareFailure(.unknownCause) }
        guard (100...599).contains(answer.status) else { throw SaveShareFailure(.unknownCause) }
        guard !(300...399).contains(answer.status) else { throw SaveShareFailure(.unknownCause, httpStatus: answer.status) }
        if !answer.setCookie.isEmpty { receive(answer.setCookie) }
        // HTTP 401 is definitive independently of an error document, including
        // a malformed body; account/info remaps this separately below.
        if answer.status == 401 { throw SaveShareFailure(.notSignedIn) }
        guard let body = answer.body else { throw SaveShareFailure(.unknownCause, httpStatus: answer.status) }
        return (answer.status, SaveShareJSONReader.parse(body)?.object)
    }
    private func drive(_ endpoint: SaveShareEndpoint, cookie: String, limit: Int,
                       receive: @Sendable ([String]) -> Void) async throws -> SaveShareJSONObject {
        let (status, root) = try await response(endpoint, cookie: cookie, limit: limit, receive: receive)
        let code = root?["code"]?.int64.flatMap { Int(exactly: $0) }
        if (200...299).contains(status) || (400...499).contains(status), code == 31001 { throw SaveShareFailure(.notSignedIn) }
        guard (200...299).contains(status), code == 0, let envelope = root?["status"]?.int64,
              (envelope == 0 || envelope == 200), let data = root?["data"]?.object else {
            throw SaveShareFailure(.unknownCause, httpStatus: status, providerCode: code)
        }
        return data
    }
    func quota(cookie: String, limit: Int, receive: @Sendable ([String]) -> Void) async throws -> SaveShareQuota {
        let d = try await drive(.member, cookie: cookie, limit: limit, receive: receive)
        guard let total = d["total_capacity"]?.int64, let used = d["use_capacity"]?.int64, total >= 0, used >= 0 else {
            throw SaveShareFailure(.unknownCause)
        }
        return SaveShareQuota(total: total, used: used)
    }

    /// Transform the raw user identifier inside the decoder; it is never a
    /// result or diagnostic and cannot be forwarded outside this method.
    func account(cookie: String, limit: Int, receive: @Sendable ([String]) -> Void, derive: (String) throws -> String) async throws -> String {
        do {
            let (status, obj) = try await response(.accountInfo, cookie: cookie, limit: limit, receive: receive)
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
        let d = try await drive(.list(parent: parent, page: page, size: size), cookie: cookie, limit: limit, receive: receive)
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
}
