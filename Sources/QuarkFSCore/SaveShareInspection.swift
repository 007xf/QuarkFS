import Foundation

// The part of `inspect_share` that only computes: what a request may say, what
// the provider's answers mean, and what they add up to. It sends nothing.
//
// The names of the provider's fields and its codes were measured with the
// requests of its web page. Those of QuarkFS were tried with two small shares.

package struct SaveShareInvalidField: Error { package let field: SaveShareField }

package struct SaveShareInspectRequest: Sendable {
    package let shareId: String, passcode: String?, expectedAccountId: String?

    /// Nothing is cleaned or repaired: what the player asks about must be what
    /// it shows to the user. Compared as bytes, because Swift takes different
    /// Unicode forms of a text for equal.
    package init(_ params: SaveShareJSONObject) throws {
        let prefix = "https://pan.quark.cn/s/".utf8
        guard let url = params["shareUrl"]?.string, url.utf8.starts(with: prefix) else { throw SaveShareInvalidField(field: .shareUrl) }
        shareId = String(decoding: url.utf8.dropFirst(prefix.count), as: UTF8.self)
        guard SaveShareWire.identifier(shareId) else { throw SaveShareInvalidField(field: .shareUrl) }

        passcode = params["passcode"]?.string
        if params["passcode"] != nil {
            guard let passcode, (1...64).contains(passcode.utf8.count), !passcode.unicodeScalars.contains(where: {
                $0.properties.isWhitespace || $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
            }) else { throw SaveShareInvalidField(field: .passcode) }
        }
        expectedAccountId = params["expectedAccountId"]?.string
        if params["expectedAccountId"] != nil {
            guard let expectedAccountId, SaveShareWire.accountID(expectedAccountId) else { throw SaveShareInvalidField(field: .expectedAccountId) }
        }
    }
}

package struct SaveShareGrant: Sendable { package let token: String, title: String? }

/// One page of a folder of the share.
package struct SaveShareListing: Sendable {
    struct Entry: Sendable {
        /// Absent if the provider cannot be asked about it.
        let id: String?
        /// As the engine shows it, even if no path can have it; absent if that is not certain.
        let name: String?
        /// The size is absent if the provider gives none for a file. Only an entry of a share has a token.
        let isDirectory: Bool, size: Int64?, formatType: String?, token: String?
    }
    let entries: [Entry]
    let isFull: Bool
    /// How many entries the folder has, if the provider says so.
    let total: Int64?
    /// It belongs to a share that this account has made.
    let isOwn: Bool

    /// Takes the whole answer: the total stands next to `data`, not in it.
    init(_ root: SaveShareJSONObject, pageSize: Int, usesTotal: Bool) throws {
        let data = root["data"]?.object
        guard case let .array(list)? = data?["list"], list.count <= pageSize else { throw SaveShareFailure(.unknownCause) }
        entries = try list.map { value in
            guard let o = value.object else { throw SaveShareFailure(.unknownCause) }
            let isDirectory = o["dir"]?.bool == true
            return Entry(id: o["fid"]?.string.flatMap { SaveShareWire.identifier($0) ? $0 : nil }, name: o["file_name"]?.string.flatMap(SaveShareName.decodeFileName),
                         isDirectory: isDirectory, size: isDirectory ? 0 : o["size"]?.int64.flatMap { $0 >= 0 ? $0 : nil },
                         formatType: o["format_type"]?.string.flatMap { Self.isFormatType($0) ? $0 : nil },
                         token: o["share_fid_token"]?.string.flatMap { $0.isEmpty ? nil : $0 })
        }
        isFull = list.count == pageSize
        isOwn = data?["is_owner"]?.int64 == 1
        total = usesTotal ? root["metadata"]?.object?["_total"]?.int64 : nil
    }
    private static func isFormatType(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || ".+_/-".utf8.contains($0)
        }
    }
}

package enum SaveShareInspectAnswer {
    package static func grant(_ data: SaveShareJSONObject) throws -> SaveShareGrant {
        guard let token = data["stoken"]?.string, !token.isEmpty else { throw SaveShareFailure(.unknownCause) }
        return SaveShareGrant(token: token, title: data["title"]?.string)
    }

    package static func listing(_ root: SaveShareJSONObject, pageSize: Int) throws -> SaveShareListing {
        let listing = try SaveShareListing(root, pageSize: pageSize, usesTotal: true)
        // Without the size of every file the sum would be a wrong promise.
        guard listing.entries.allSatisfy({ $0.size != nil }) else { throw SaveShareFailure(.unknownCause) }
        return listing
    }

    /// Only what was measured is explained; `passcodeGiven` is nil for a listing.
    /// The code decides, because a refused passcode comes with HTTP 200.
    package static func refusal(_ failure: SaveShareFailure, passcodeGiven: Bool?) -> SaveShareFailure {
        guard failure.kind == .unknownCause, let status = failure.httpStatus,
              (200...299).contains(status) || (400...499).contains(status) else { return failure }
        switch (failure.providerCode, passcodeGiven) {
        case (41008, false): return SaveShareFailure(.passcodeRequired)
        case (41007, true): return SaveShareFailure(.passcodeWrong)
        // There is no such share, its content is forbidden, or its owner has ended it.
        case (41006, _), (41010, _), (41012, _): return SaveShareFailure(.linkInvalid)
        default: return failure
        }
    }

    static func name(_ raw: String?) -> String? {
        raw.flatMap(SaveShareName.decodeFileName).flatMap { SaveShareName.isPathSegment($0) ? $0 : nil }
    }
}

/// What is known of the share. Everything found is counted; `items` has only
/// what has a certain path.
package struct SaveShareTree: Sendable {
    struct Item: Encodable, Sendable { let relativePath: String, isDirectory: Bool, sizeBytes: Int64, formatType: String? }
    var isOwn = false, topLevel = 0, files = 0, folders = 0, skipped = 0, size: Int64 = 0
    var items = [Item]()
    /// Something is left that was not read; the numbers are lower bounds.
    var truncated = false
}

package enum SaveShareWalk {
    private struct Folder {
        let id: String
        /// Empty for the share itself, absent below a name that is not certain.
        let path: String?
        let depth: Int
    }

    /// Hands over every entry of one folder once, and counts `pages` down. False
    /// if something of the folder is left, because no page is or `each` wants no more.
    static func entries(of folder: String, pages: inout Int, page: (_ folder: String, _ number: Int) async throws -> SaveShareListing,
                        each: (SaveShareListing.Entry) throws -> Bool) async throws -> Bool {
        var known = Set<String>(), count = 0, number = 0, total: Int64?, isRepeating = false
        while pages > 0 {
            try Task.checkCancellation()
            pages -= 1; number += 1
            let listing = try await page(folder, number), before = count
            for entry in listing.entries {
                // Pages overlap if the order changes between them. Then another entry
                // may never be shown, and only the exact total can say that none is missing.
                if let id = entry.id, !known.insert(id).inserted { isRepeating = true; continue }
                guard try each(entry) else { return false }
                count += 1
            }
            total = listing.total ?? total
            // With a total, a page may have fewer entries than asked for and not be the last.
            let isShort = total ?? 0 > Int64(count)
            if count == before || !listing.isFull && !isShort { return !isShort && (!isRepeating || total == Int64(count)) }
        }
        // No page is left to make sure that a full one was the last.
        return total == Int64(count)
    }

    /// Level by level, so that the top level, which decides whether the share
    /// can be saved, is complete before a limit is reached.
    package static func run(root: String, limits: SaveShareLimits,
                            page: (_ folder: String, _ number: Int) async throws -> SaveShareListing) async throws -> SaveShareTree {
        var tree = SaveShareTree(), pages = limits.inspectPages
        var queue = [Folder(id: root, path: "", depth: 0)][...], entered: Set = [root]

        func add(_ entry: SaveShareListing.Entry, of folder: Folder) throws {
            let depth = folder.depth + 1, size = entry.size ?? 0, name = entry.name.flatMap { SaveShareName.isPathSegment($0) ? $0 : nil }
            let path = folder.path.flatMap { parent in name.map { parent.isEmpty ? $0 : parent + "/" + $0 } }.flatMap { $0.utf8.count <= 2048 ? $0 : nil }
            if let path { tree.items.append(.init(relativePath: path, isDirectory: entry.isDirectory, sizeBytes: size, formatType: entry.formatType)) }
            else { tree.skipped += 1 }
            if depth == 1 { tree.topLevel += 1 }
            guard entry.isDirectory else {
                tree.files += 1
                let (sum, overflow) = tree.size.addingReportingOverflow(size)
                guard !overflow else { throw SaveShareFailure(.unknownCause) }
                tree.size = sum
                return
            }
            tree.folders += 1
            guard let id = entry.id, depth < limits.inspectDepth else { tree.truncated = true; return }
            if entered.insert(id).inserted { queue.append(Folder(id: id, path: path, depth: depth)) }
        }

        while let folder = queue.popFirst() {
            let isWhole = try await entries(of: folder.id, pages: &pages, page: { id, number in
                let listing = try await page(id, number)
                if listing.isOwn { tree.isOwn = true }
                return listing
            }) { entry in
                guard tree.files + tree.folders < limits.inspectItems else { return false }
                try add(entry, of: folder)
                return true
            }
            if isWhole { continue }
            tree.truncated = true
            // The number at the top decides whether the share can be saved, and
            // it must not be too small.
            if folder.depth == 0, tree.topLevel <= limits.inspectTopLevelItems { throw SaveShareFailure(.unknownCause) }
            if pages == 0 || tree.files + tree.folders >= limits.inspectItems { break }
        }
        return tree
    }
}

/// `result` of the answer (contract section 4.3).
package struct SaveShareInspection: Encodable, Sendable {
    private enum Reason: String, Encodable { case own = "own_share", empty = "empty_share", tooMany = "too_many_top_level_items" }
    /// Written as `null` when it is open; a plain optional would be left out.
    private struct Answer: Encodable {
        let value: Bool?
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            if let value { try container.encode(value) } else { try container.encodeNil() }
        }
    }
    private let accountId: String, shareId: String, title: String?
    private let topLevelItemCount: Int, saveable: Bool, notSaveableReason: Reason?
    private let fileCount: Int, folderCount: Int, totalSizeBytes: Int64, skippedItemCount: Int, truncated: Bool
    private let freeBytes: Int64, hasEnoughSpace: Answer
    private let items: [SaveShareTree.Item]

    package init(accountId: String, shareId: String, title: String?, tree: SaveShareTree, freeBytes: Int64, limits: SaveShareLimits) {
        self.accountId = accountId; self.shareId = shareId; self.title = SaveShareInspectAnswer.name(title)
        topLevelItemCount = tree.topLevel
        notSaveableReason = tree.isOwn ? .own : tree.topLevel == 0 ? .empty : tree.topLevel > limits.inspectTopLevelItems ? .tooMany : nil
        saveable = notSaveableReason == nil
        fileCount = tree.files; folderCount = tree.folders; totalSizeBytes = tree.size
        skippedItemCount = tree.skipped; truncated = tree.truncated; items = tree.items
        self.freeBytes = freeBytes
        hasEnoughSpace = Answer(value: freeBytes < tree.size ? false : tree.truncated ? nil : true)
    }
}
