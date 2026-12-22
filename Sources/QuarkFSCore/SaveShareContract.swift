import Foundation

/// Wire sizes, timings and rates. Times are in seconds.
public struct SaveShareLimits: Sendable {
    public var maxConnections = 4
    public var maxRequestBytes = 65_536
    public var maxResponseBytes = 2_097_152
    public var maxProviderBytes = 4_194_304
    public var maxReads = 2
    public var readRate = 30
    public var readWindow: TimeInterval = 60
    public var statusCache: TimeInterval = 5
    public var frameTimeout: TimeInterval = 5
    public var idleTimeout: TimeInterval = 60
    public var writeTimeout: TimeInterval = 10
    public var statusTimeout: TimeInterval = 15
    public var listTimeout: TimeInterval = 20
    public var inspectTimeout: TimeInterval = 30
    /// How far `inspect_share` reads. Entries at the top of the share have depth 1.
    public var inspectDepth = 8, inspectPages = 20, inspectItems = 500
    public var inspectTopLevelItems = 100
    /// Dispatches of each write, and refreshes, in one window.
    public var saveRate = 6, folderRate = 12, writeWindow: TimeInterval = 60
    public var refreshRate = 10, refreshWindow: TimeInterval = 60
    /// The parts of a write: before it is sent, until it is confirmed, and for
    /// a save the listing of what is new. What one part leaves over is lost.
    public var folderCheckTimeout: TimeInterval = 10, folderSendTimeout: TimeInterval = 10
    public var saveCheckTimeout: TimeInterval = 30, saveSendTimeout: TimeInterval = 90, saveListTimeout: TimeInterval = 30
    /// Between two questions whether something has happened, and how many in a row may fail.
    public var pollInterval: TimeInterval = 0.5, pollFailures = 3
    /// How far a folder of the drive is looked for, and how many pages of any one folder are read before a write.
    public var pathDepth = 16, pathPages = 20, folderPages = 10
    /// How far `save_share` lists what is new. The saved entries themselves have depth 1.
    public var savedDepth = 8, savedPages = 20, savedFiles = 500
    /// Entries leave the journal by age only; when it is full, writes wait.
    public var journalBytes = 1_048_576, journalAge: TimeInterval = 86_400
    public var recordBytes = 262_144
    public init() {}
}

public enum SaveShareErrorKind: String, Codable, Sendable, CaseIterable {
    case entryDisabled = "entry_disabled", versionNotSupported = "version_not_supported"
    case unauthorized, invalidRequest = "invalid_request", notSignedIn = "not_signed_in"
    case accountMismatch = "account_mismatch", linkInvalid = "link_invalid"
    case passcodeRequired = "passcode_required", passcodeWrong = "passcode_wrong", noSpace = "no_space"
    case destinationMissing = "destination_missing", shareNotSaveable = "share_not_saveable"
    case rateLimited = "rate_limited", busy, outcomeUnknown = "outcome_unknown", unknownCause = "unknown_cause"
}

package enum SaveShareField: String, Encodable {
    case requestId, protocolVersion, op, params, parentFolderId, expectedAccountId, page, pageSize, shareUrl, passcode
    case idempotencyKey, parentFolderPath, name, destinationFolderId, destinationFolderPath, expectedTopLevelItemCount
}
package enum SaveShareReason: String, Encodable {
    case identityUnavailable = "identity_unavailable", credentialUnavailable = "credential_unavailable", timeout
    case journalCorrupt = "journal_corrupt", alreadyExecutedBeforeRestart = "already_executed_before_restart"
    case transportLost = "transport_lost", taskTimeout = "task_timeout"
    case unrecognizedProviderResponse = "unrecognized_provider_response", providerErrorAfterDispatch = "provider_error_after_dispatch"
    case notFound = "not_found", idMismatch = "id_mismatch", ambiguousName = "ambiguous_name", notResolvedWithinLimits = "not_resolved_within_limits"
    case emptyShare = "empty_share", tooManyTopLevelItems = "too_many_top_level_items", changedSinceInspection = "changed_since_inspection"
    case ownShare = "own_share", nameConflict = "name_conflict", collisionCheckIncomplete = "collision_check_incomplete"
}
package struct SaveShareFailure: Error, Encodable {
    package let kind: SaveShareErrorKind
    package let httpStatus: Int?
    package let providerCode: Int?
    package let retryAfterSeconds: Int?
    package let reason: SaveShareReason?
    package let requiredBytes: Int64?, freeBytes: Int64?
    package init(_ kind: SaveShareErrorKind, httpStatus: Int? = nil, providerCode: Int? = nil,
         retryAfterSeconds: Int? = nil, reason: SaveShareReason? = nil, requiredBytes: Int64? = nil, freeBytes: Int64? = nil) {
        self.kind = kind; self.httpStatus = httpStatus; self.providerCode = providerCode
        self.retryAfterSeconds = retryAfterSeconds; self.reason = reason; self.requiredBytes = requiredBytes; self.freeBytes = freeBytes
    }
}

public enum SaveShareWire {
    private struct ErrorBody: Encodable {
        let kind: SaveShareErrorKind
        let field: SaveShareField?
        let supportedProtocolVersions: [Int]?
        let httpStatus: Int?
        let providerCode: Int?
        let retryAfterSeconds: Int?
        let reason: SaveShareReason?
        let requiredBytes: Int64?, freeBytes: Int64?
    }
    private struct FailureEnvelope: Encodable {
        let protocolVersion = 1, ok = false
        let requestId: String, error: ErrorBody
    }
    private struct SuccessEnvelope<T: Encodable>: Encodable {
        let protocolVersion = 1, ok = true
        let requestId: String, result: T
    }
    public static func error(_ kind: SaveShareErrorKind, requestId: String = "") -> Data {
        failure(SaveShareFailure(kind), requestId: requestId)
    }
    static func failure(_ e: SaveShareFailure, requestId: String, field: SaveShareField? = nil) -> Data {
        // The other kinds say all there is to say; numbers of the provider only explain an open question.
        let isOpen = e.kind == .unknownCause || e.kind == .outcomeUnknown
        let body = ErrorBody(kind: e.kind, field: field, supportedProtocolVersions: e.kind == .versionNotSupported ? [1] : nil,
                             httpStatus: isOpen ? e.httpStatus : nil, providerCode: isOpen ? e.providerCode : nil, retryAfterSeconds: e.retryAfterSeconds, reason: e.reason,
                             requiredBytes: e.requiredBytes, freeBytes: e.freeBytes)
        // This envelope contains only bounded strings, booleans and integers.
        return (try? JSONEncoder().encode(FailureEnvelope(requestId: requestId, error: body))) ?? Data()
    }
    static func success<T: Encodable>(_ value: T, requestId: String, limit: Int) -> Data {
        guard let data = try? JSONEncoder().encode(SuccessEnvelope(requestId: requestId, result: value)), data.count <= limit else {
            return error(.unknownCause, requestId: requestId)
        }
        return data
    }
    static func identifier(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
    static func accountID(_ s: String) -> Bool {
        s.utf8.count == 37 && s.utf8.starts(with: "acct_".utf8) && s.utf8.dropFirst(5).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// JSON's integer grammar is stricter than Foundation's numeric coercions.
/// Keep numeric tokens until the field's own bounds (rather than Double) are known.
package struct SaveShareJSONObject: Sendable {
    // Object identity is decoded UTF-8, not Unicode canonical equivalence. Not
    // `Data`: older systems hash only its first 80 bytes.
    fileprivate var fields = [[UInt8]: SaveShareJSON]()

    subscript(_ field: StaticString) -> SaveShareJSON? {
        field.withUTF8Buffer { fields[Array($0)] }
    }
}

struct SaveShareParsedRequest: Sendable {
    let object: SaveShareJSONObject?
    let echoID: String

    init(_ payload: Data, limit: Int) {
        let fields = payload.count <= limit ? SaveShareJSONReader.parse(payload)?.object : nil
        object = fields
        if let id = fields?["requestId"]?.string, SaveShareWire.identifier(id) { echoID = id }
        else { echoID = "" }
    }
    /// Which of the two writes it asks for, if any.
    var writeOp: SaveShareWriteOp? {
        guard let name = object?["op"]?.string else { return nil }
        return SaveShareWriteOp.allCases.first { $0.rawValue.utf8.elementsEqual(name.utf8) }
    }
}

package indirect enum SaveShareJSON: Sendable {
    case object(SaveShareJSONObject), array([SaveShareJSON]), string(String), number(String), bool(Bool), null
    package var object: SaveShareJSONObject? { if case let .object(v) = self { return v }; return nil }
    var string: String? { if case let .string(v) = self { return v }; return nil }
    var int64: Int64? { if case let .number(v) = self { return Int64(v) }; return nil }
    var bool: Bool? { if case let .bool(v) = self { return v }; return nil }
}

package enum SaveShareJSONReader {
    private enum Malformed: Error { case invalid }
    package static func parse(_ data: Data) -> SaveShareJSON? {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        var p = Parser(Array(data))
        guard let result = try? p.value(0) else { return nil }
        p.space()
        return p.pos == p.bytes.count ? result : nil
    }
    private struct Parser {
        let bytes: [UInt8]
        var pos = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        var next: UInt8? { pos < bytes.count ? bytes[pos] : nil }
        mutating func consume(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            pos += 1; return true
        }
        mutating func space() { while let n = next, n == 32 || n == 13 || n == 10 || n == 9 { pos += 1 } }
        mutating func literal(_ x: StaticString) throws {
            for b in String(describing: x).utf8 where !consume(b) { throw Malformed.invalid }
        }
        mutating func quoted() throws -> String {
            let start = pos
            guard consume(34) else { throw Malformed.invalid }
            while let b = next {
                pos += 1
                if b == 34 {
                    return try JSONDecoder().decode(String.self, from: Data(bytes[start..<pos]))
                }
                if b == 92 {
                    guard next != nil else { throw Malformed.invalid }
                    pos += 1
                } else if b < 32 { throw Malformed.invalid }
            }
            throw Malformed.invalid
        }
        mutating func digits() -> Int {
            let start = pos
            while let b = next, (48...57).contains(b) { pos += 1 }
            return pos-start
        }
        mutating func value(_ depth: Int) throws -> SaveShareJSON {
            guard depth <= 128 else { throw Malformed.invalid }
            space()
            switch next {
            case 123:
                pos += 1; space()
                var object = SaveShareJSONObject()
                if consume(125) { return .object(object) }
                repeat {
                    space(); let key = Array(try quoted().utf8); space()
                    guard object.fields[key] == nil, consume(58) else { throw Malformed.invalid }
                    object.fields[key] = try value(depth + 1); space()
                } while consume(44)
                guard consume(125) else { throw Malformed.invalid }
                return .object(object)
            case 91:
                pos += 1; space()
                var array = [SaveShareJSON]()
                if consume(93) { return .array(array) }
                repeat { array.append(try value(depth + 1)); space() } while consume(44)
                guard consume(93) else { throw Malformed.invalid }
                return .array(array)
            case 34: return .string(try quoted())
            case 116: try literal("true"); return .bool(true)
            case 102: try literal("false"); return .bool(false)
            case 110: try literal("null"); return .null
            default:
                let start = pos
                _ = consume(45)
                if !consume(48), digits() == 0 { throw Malformed.invalid }
                if consume(46), digits() == 0 { throw Malformed.invalid }
                if consume(69) || consume(101) {
                    if !consume(43) { _ = consume(45) }
                    guard digits() > 0 else { throw Malformed.invalid }
                }
                return .number(String(decoding: bytes[start..<pos], as: UTF8.self))
            }
        }
    }
}
