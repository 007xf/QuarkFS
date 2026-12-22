import Foundation

/// A place in the drive as the contract writes it (section 8): names as the
/// engine shows them, with nothing in them that could lead anywhere else.
package struct SaveSharePath: Sendable {
    let text: String, names: [String]

    init?(_ text: String?) {
        guard let text, text.utf8.first == 47, text.utf8.count <= 2048 else { return nil }
        // By bytes: with a mark behind it, a slash is part of another character.
        names = text.utf8.count == 1 ? [] : text.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard names.allSatisfy(SaveShareName.isPathSegment) else { return nil }
        self.text = text
    }
    /// Nil if the name is not known, or nothing that a path can have.
    func appending(_ name: String?) -> Self? {
        guard let name, SaveShareName.isPathSegment(name) else { return nil }
        return Self((names.isEmpty ? "" : text) + "/" + name)
    }
}

/// The folder of the drive that a write goes to, as it is right before.
struct SaveShareDestination {
    let id: String, path: SaveSharePath, limits: SaveShareLimits
    let page: (_ folder: String, _ number: Int) async throws -> SaveShareListing

    /// Throws unless the path leads to this folder and to no other. Its names
    /// are compared as they are: two that look alike can be two folders.
    func check() async throws {
        func missing(_ reason: SaveShareReason) -> SaveShareFailure { .init(.destinationMissing, reason: reason) }
        guard path.names.count <= limits.pathDepth else { throw missing(.notResolvedWithinLimits) }
        var folder = "0", left = limits.pathPages
        for name in path.names {
            let most = min(left, limits.folderPages)
            var pages = most, matches = [SaveShareListing.Entry]()
            let isWhole = try await SaveShareWalk.entries(of: folder, pages: &pages, page: page) { entry in
                if entry.isDirectory, let own = entry.name, own.utf8.elementsEqual(name.utf8) { matches.append(entry) }
                return true
            }
            left -= most - pages
            guard isWhole else { throw missing(.notResolvedWithinLimits) }
            guard let match = matches.first else { throw missing(.notFound) }
            guard matches.count == 1 else { throw missing(.ambiguousName) }
            guard let next = match.id else { throw SaveShareFailure(.unknownCause) }
            folder = next
        }
        guard folder.utf8.elementsEqual(id.utf8) else { throw missing(.idMismatch) }
    }

    /// Hands over what is in the folder, until `each` wants no more. False if
    /// that may not be everything.
    func entries(_ each: (SaveShareListing.Entry) throws -> Bool) async throws -> Bool {
        var pages = limits.folderPages
        return try await SaveShareWalk.entries(of: id, pages: &pages, page: page, each: each)
    }
}

/// What can be seen in the drive of the entries that a finished save has made.
/// If it cannot be read to its end, that part stays which is known.
final class SaveShareSavedFiles: @unchecked Sendable {
    struct Item: Encodable, Sendable { let path: String, sizeBytes: Int64, isVideo: Bool, formatType: String? }
    private struct Folder { let id: String, path: SaveSharePath?, depth: Int }

    // Changed by one task only, and read when that has ended.
    private(set) var items = [Item]()
    /// Files without a path that could be given to anyone.
    private(set) var skipped = 0
    /// How many of the new entries were found, and whether all below them was read.
    private(set) var found = 0, isWhole = false
    private var queue = [Folder](), entered = Set<String>(), isCut = false

    /// Entries are recognised by their ID, never by their name.
    func read(_ ids: [String], below destination: SaveShareDestination) async throws {
        let limits = destination.limits
        var missing = Set(ids), left = limits.savedPages
        while true {
            _ = try await SaveShareWalk.entries(of: destination.id, pages: &left, page: destination.page) { entry in
                guard let id = entry.id, missing.remove(id) != nil else { return true }
                found += 1
                return try add(entry, to: destination.path, depth: 1, limits) && !missing.isEmpty
            }
            // What is there already is read before the rest is waited for.
            while !queue.isEmpty {
                let folder = queue.removeFirst()
                let isRead = try await SaveShareWalk.entries(of: folder.id, pages: &left, page: destination.page) {
                    try add($0, to: folder.path, depth: folder.depth + 1, limits)
                }
                if !isRead { isCut = true }
            }
            if missing.isEmpty || left == 0 { break }
            try await Task.sleep(for: .seconds(limits.pollInterval))
        }
        isWhole = missing.isEmpty && !isCut
    }
    /// False if there are too many files.
    private func add(_ entry: SaveShareListing.Entry, to parent: SaveSharePath?, depth: Int, _ limits: SaveShareLimits) throws -> Bool {
        let path = parent?.appending(entry.name)
        if entry.isDirectory {
            if let id = entry.id, depth < limits.savedDepth {
                if entered.insert(id).inserted { queue.append(Folder(id: id, path: path, depth: depth)) }
            } else { isCut = true }
            return true
        }
        guard items.count + skipped < limits.savedFiles else { isCut = true; return false }
        guard let size = entry.size else { throw SaveShareFailure(.unknownCause) }
        if let path { items.append(.init(path: path.text, sizeBytes: size, isVideo: Self.isVideo(path.text, entry.formatType), formatType: entry.formatType)) }
        else { skipped += 1 }
        return true
    }

    private static let videos: Set = ["3gp", "asf", "avi", "f4v", "flv", "m2ts", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "ogv", "rm", "rmvb",
                                      "ts", "vob", "webm", "wmv"]
    private static func isVideo(_ path: String, _ type: String?) -> Bool {
        type?.lowercased().hasPrefix("video/") == true || videos.contains((path as NSString).pathExtension.lowercased())
    }
}
