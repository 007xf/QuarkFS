import Darwin
import Foundation

public enum SafeCacheError: LocalizedError {
    case unsafePath

    public var errorDescription: String? {
        "拒绝清理不属于 QuarkFS 的目录"
    }
}

public struct SafeCacheManager: Sendable {
    private static let directoryOptions = O_RDONLY | O_DIRECTORY | O_CLOEXEC

    public let cacheRoot: URL
    public let allowedParent: URL

    public init(cacheRoot: URL, allowedParent: URL) {
        self.cacheRoot = cacheRoot.standardizedFileURL
        self.allowedParent = allowedParent.standardizedFileURL
    }

    public func allocatedBytes() -> Int64 {
        guard (try? validateRoot()) != nil else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: cacheRoot,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys), values.isRegularFile == true else {
                continue
            }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    public func clear() throws {
        try validateRoot()

        // Open or create the app-owned directories without following links.
        var directory = try Self.openOrCreateDirectory(at: allowedParent)
        defer { close(directory) }
        let device = try Self.device(for: directory)
        for component in cacheRoot.pathComponents.dropFirst(allowedParent.pathComponents.count) {
            let child = try Self.openOrCreateDirectory(component, in: directory)
            close(directory)
            directory = child
            guard try Self.device(for: directory) == device else { throw SafeCacheError.unsafePath }
        }
        try Self.emptyDirectory(directory, device: device)
    }

    private static func openOrCreateDirectory(at url: URL, options: Int32 = directoryOptions | O_NOFOLLOW) throws -> Int32 {
        let descriptor = open(url.path, options)
        if descriptor >= 0 { return descriptor }
        let error = fileError()
        guard error.code == .ENOENT, url.path != "/" else { throw error }

        // Paths above the app-owned directory can include system links such as /var.
        let parent = try openOrCreateDirectory(at: url.deletingLastPathComponent(), options: directoryOptions)
        defer { close(parent) }
        return try openOrCreateDirectory(url.lastPathComponent, in: parent)
    }

    private static func openOrCreateDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        let options = directoryOptions | O_NOFOLLOW
        let existing = openat(parent, name, options)
        if existing >= 0 { return existing }
        guard errno == ENOENT else { throw fileError() }

        guard mkdirat(parent, name, 0o777) == 0 || errno == EEXIST else { throw fileError() }
        let created = openat(parent, name, options)
        guard created >= 0 else { throw fileError() }
        return created
    }

    private static func emptyDirectory(_ descriptor: Int32, device: dev_t) throws {
        let scan = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard scan >= 0 else { throw fileError() }
        guard let entries = fdopendir(scan) else {
            let error = fileError()
            close(scan)
            throw error
        }
        defer { closedir(entries) }

        // Keep the original filename bytes. Read the names before deleting
        // any entries so changing a directory cannot move the scan cursor.
        var names: [[CChar]] = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw fileError() }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            withUnsafePointer(to: &entry.pointee.d_name) { storage in
                storage.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                    if name[0] == 46 && (length == 1 || (length == 2 && name[1] == 46)) { return }
                    names.append(Array(UnsafeBufferPointer(start: name, count: length + 1)))
                }
            }
        }

        for name in names {
            try name.withUnsafeBufferPointer { filename in
                guard let address = filename.baseAddress else { return }
                let child = openat(descriptor, address, directoryOptions | O_NOFOLLOW)
                if child >= 0 {
                    defer { close(child) }
                    guard try Self.device(for: child) == device else { throw SafeCacheError.unsafePath }
                    try emptyDirectory(child, device: device)
                    if unlinkat(descriptor, address, AT_REMOVEDIR) == 0 || errno == ENOENT { return }
                    throw fileError()
                } else {
                    if errno == ENOENT { return }
                    guard errno == ENOTDIR || errno == ELOOP else { throw fileError() }
                    if unlinkat(descriptor, address, 0) == 0 || errno == ENOENT { return }
                    throw fileError()
                }
            }
        }
    }

    private static func device(for descriptor: Int32) throws -> dev_t {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw fileError() }
        return info.st_dev
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    public func validateRoot() throws {
        guard Self.isDescendant(cacheRoot, of: allowedParent), cacheRoot != allowedParent else {
            throw SafeCacheError.unsafePath
        }
        // A lexical prefix alone permits Cache (or one of its parents) to be
        // a symlink into another folder. Include allowedParent itself: it may
        // have been replaced by a link after the app prepared its directories.
        var current = cacheRoot
        while true {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)) != nil {
                throw SafeCacheError.unsafePath
            }
            if current.path == allowedParent.path { break }
            guard current.path != "/" else { throw SafeCacheError.unsafePath }
            current.deleteLastPathComponent()
        }
    }

    public static func isDescendant(_ candidate: URL, of parent: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let parentPath = parent.standardizedFileURL.path
        return candidatePath.hasPrefix(parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
    }
}
