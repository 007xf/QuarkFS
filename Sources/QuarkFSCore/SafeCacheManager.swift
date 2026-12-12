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

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    public let cacheRoot: URL
    public let allowedParent: URL

    public init(cacheRoot: URL, allowedParent: URL) {
        // RFC path normalization is lexical. standardizedFileURL may shorten
        // /private/tmp to /tmp only for existing paths; after a clear that
        // would give an existing parent and its missing child different roots.
        // Do not resolve any links inside the app-owned path.
        self.cacheRoot = cacheRoot.standardized
        self.allowedParent = allowedParent.standardized
    }

    public func allocatedBytes() -> Int64 {
        guard (try? validateRoot()) != nil else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey, .linkCountKey]
        guard let enumerator = FileManager.default.enumerator(
            at: cacheRoot,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else { return 0 }

        // Keep identities only for multiply-linked files. Sparse files must
        // still contribute their allocated blocks rather than their logical size.
        var linkedFiles = Set<FileIdentity>()
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys), values.isRegularFile == true else {
                continue
            }
            if (values.linkCount ?? 1) > 1 {
                var file = stat()
                guard lstat(fileURL.path, &file) == 0, (file.st_mode & S_IFMT) == S_IFREG else { continue }
                if !linkedFiles.insert(FileIdentity(device: file.st_dev, inode: file.st_ino)).inserted { continue }
            }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    public func clear() throws {
        let descriptor = try openRoot(create: true)
        defer { close(descriptor) }
        try Self.emptyDirectory(descriptor, device: Self.device(for: descriptor))
    }

    /// Hold the existing engine cache from before launch until final cleanup.
    /// Never apply a deferred deletion to a new directory at an old pathname.
    public final class PinnedRoot: Sendable {
        private let manager: SafeCacheManager
        private let descriptor: Int32

        fileprivate init(manager: SafeCacheManager, descriptor: Int32) {
            self.manager = manager
            self.descriptor = descriptor
        }

        deinit { close(descriptor) }

        public func validate() throws {
            try manager.validateRoot()
            var original = stat()
            var current = stat()
            guard fstat(descriptor, &original) == 0, lstat(manager.cacheRoot.path, &current) == 0,
                  original.st_dev == current.st_dev, original.st_ino == current.st_ino,
                  current.st_uid == geteuid(), (current.st_mode & S_IFMT) == S_IFDIR else {
                throw SafeCacheError.unsafePath
            }
        }

        public func clear() throws {
            try validate()
            // The visible root is never unlinked. Even if the path changes
            // after validation, recursion stays relative to the original FD.
            try SafeCacheManager.emptyDirectory(descriptor, device: SafeCacheManager.device(for: descriptor))
        }
    }

    public func pinExistingRoot() throws -> PinnedRoot {
        let root = PinnedRoot(manager: self, descriptor: try openRoot(create: false))
        try root.validate()
        return root
    }

    private func openRoot(create: Bool) throws -> Int32 {
        try validateRoot()
        let flags = Self.directoryOptions | O_NOFOLLOW
        var directory = create ? try Self.openOrCreateDirectory(at: allowedParent) : open(allowedParent.path, flags)
        guard directory >= 0 else { throw Self.fileError() }
        do {
            let device = try Self.device(for: directory)
            for component in cacheRoot.pathComponents.dropFirst(allowedParent.pathComponents.count) {
                let child = create ? try Self.openOrCreateDirectory(component, in: directory) : openat(directory, component, flags)
                guard child >= 0 else { throw Self.fileError() }
                close(directory)
                directory = child
                guard try Self.device(for: directory) == device else { throw SafeCacheError.unsafePath }
            }
            return directory
        } catch {
            close(directory)
            throw error
        }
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
        var names: [(bytes: [CChar], regular: Bool)] = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw fileError() }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let regular = entry.pointee.d_type == DT_REG
            withUnsafePointer(to: &entry.pointee.d_name) { storage in
                storage.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                    if name[0] == 46 && (length == 1 || (length == 2 && name[1] == 46)) { return }
                    names.append((Array(UnsafeBufferPointer(start: name, count: length + 1)), regular))
                }
            }
        }

        for name in names {
            try name.bytes.withUnsafeBufferPointer { filename in
                guard let address = filename.baseAddress else { return }
                // A regular entry needs no failed O_DIRECTORY open. With flags
                // zero unlinkat cannot remove a directory, even if the entry was
                // replaced meanwhile. Unknown types retain the no-follow path.
                if name.regular {
                    if unlinkat(descriptor, address, 0) == 0 || errno == ENOENT { return }
                    throw fileError()
                }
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
        guard cacheRoot.isFileURL, allowedParent.isFileURL, Self.isDescendant(cacheRoot, of: allowedParent) else {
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
        let candidatePath = candidate.standardized.path
        let parentPath = parent.standardized.path
        return candidatePath != parentPath && candidatePath.hasPrefix(parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
    }
}
