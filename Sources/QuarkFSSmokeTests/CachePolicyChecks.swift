import Foundation
import QuarkFSCore

/// No account, UI, network or system mount: real local file allocations plus
/// a manually completed scan to make the UI completion order deterministic.
@MainActor
func runCachePolicyChecks() async throws {
    var total = 0
    var failed = [String]()
    func verify(_ value: Bool, _ label: String) {
        total += 1
        if !value { failed.append(label) }
        print("\(value ? "PASS" : "FAIL"): \(label)")
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("QuarkFS-CachePolicy-\(UUID().uuidString)", isDirectory: true)
    let paths = AppPaths(baseDirectory: root)
    defer { try? fm.removeItem(at: root) }
    try paths.prepare()
    var settings = AppSettings(profile: .balanced, cleanupDelaySeconds: .max, infusePort: 1024)
    func option(_ arguments: [String], _ key: String) -> String? {
        guard let i = arguments.firstIndex(of: key), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }
    func ages() -> [String?] {
        [option(MountPlanBuilder.make(settings: settings, paths: paths).arguments, "--vfs-cache-max-age"),
         option(InfusePlanBuilder.make(settings: settings, paths: paths), "--vfs-cache-max-age")]
    }
    func address() -> String? { option(InfusePlanBuilder.make(settings: settings, paths: paths), "--addr") }
    verify(settings.cleanupDelaySeconds == 600 && ages() == ["600s", "600s"], "constructed delay observes the upper limit in both engines")
    verify(address() == "127.0.0.1:1024", "lowest supported port remains valid")
    settings.cleanupDelaySeconds = .min
    verify(settings.cleanupDelaySeconds == 15 && ages() == ["15s", "15s"], "mutated delay observes the lower limit")
    settings.infusePort = 65535
    verify(address() == "127.0.0.1:65535", "highest supported port remains valid")
    settings.infusePort = 65536
    verify(settings.infusePort == 8686 && address() == "127.0.0.1:8686", "out-of-range live port never reaches launch arguments")
    settings.cleanupDelaySeconds = 901
    let encoded = try JSONEncoder().encode(settings)
    verify(try JSONDecoder().decode(AppSettings.self, from: encoded) == settings && ages() == ["600s", "600s"], "in-memory settings equal their persisted round trip")
    settings.autoCleanup = false
    verify(ages() == ["24h", "24h"], "disabled automatic expiry keeps the existing 24h policy")
    settings.profile = .zeroResidual
    verify(ages() == [nil, "60s"], "zero-residual mount and bridge keep their independent policies")

    let raw = Data(#"{"profile":"unrecognized","mountPath":"/Saved/Mount","autoCleanup":false,"cleanupDelaySeconds":83,"infusePort":9777,"automaticUpdateCheck":false}"#.utf8)
    let saved = try JSONDecoder().decode(AppSettings.self, from: raw)
    verify(saved.profile == .zeroResidual && saved.mountPath == "/Saved/Mount" && saved.infusePort == 9777
           && saved.cleanupDelaySeconds == 83 && !saved.autoCleanup && !saved.automaticUpdateCheck,
           "unknown cache profile does not reset unrelated saved settings")
    let badField = Data(#"{"profile":"balanced","autoCleanup":false,"cleanupDelaySeconds":"old","infusePort":65536,"automaticUpdateCheck":false}"#.utf8)
    let partial = try JSONDecoder().decode(AppSettings.self, from: badField)
    verify(partial.profile == .balanced && !partial.autoCleanup && !partial.automaticUpdateCheck
           && partial.cleanupDelaySeconds == 60 && partial.infusePort == 8686, "bad fields are normalized independently")

    var scans = [CacheUsageRefresh.Completion]()
    var publications = [Int64]()
    var starts = 0
    let refresh = CacheUsageRefresh(scan: { completed in starts += 1; scans.append(completed) },
                                   publish: { publications.append($0) })
    for _ in 0..<128 { refresh.request() }
    verify(scans.count == 1 && starts == 1, "128 requests start exactly one current scan")
    guard !scans.isEmpty else { throw CocoaError(.fileReadUnknown) }
    scans.removeFirst()(4096)
    verify(publications == [4096] && starts == 2 && scans.count == 1, "overlap schedules only one trailing scan")
    guard !scans.isEmpty else { throw CocoaError(.fileReadUnknown) }
    scans.removeFirst()(8192)
    verify(publications == [4096, 8192] && scans.isEmpty, "the fresh trailing value is published")
    refresh.request()
    refresh.request()
    refresh.cleared()
    verify(publications.last == 0, "successful clear publishes zero immediately")
    guard !scans.isEmpty else { throw CocoaError(.fileReadUnknown) }
    scans.removeFirst()(65536)
    verify(publications == [4096, 8192, 0] && scans.isEmpty && starts == 3, "outdated completion cannot undo a clear or resume pre-clear work")
    refresh.request()
    refresh.cleared()
    refresh.request()
    guard !scans.isEmpty else { throw CocoaError(.fileReadUnknown) }
    scans.removeFirst()(1024)
    verify(publications.last == 0 && scans.count == 1 && starts == 5, "post-clear refresh waits for old scan without accepting its value")
    guard !scans.isEmpty else { throw CocoaError(.fileReadUnknown) }
    scans.removeFirst()(16384)
    verify(publications.last == 16384 && scans.isEmpty, "new cache data is visible after a clear")

    let f = paths.mountCacheDirectory.appendingPathComponent("sparse.bin")
    _ = fm.createFile(atPath: f.path, contents: Data(repeating: 0x41, count: 8192))
    let writer = try FileHandle(forWritingTo: f)
    do {
        defer { try? writer.close() }
        try writer.seek(toOffset: 5 * 1024 * 1024 * 1024)
        try writer.write(contentsOf: Data(repeating: 0x42, count: 4096))
    }
    let item = try f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
    let allocated = Int64(item.totalFileAllocatedSize ?? item.fileAllocatedSize ?? 0)
    let manager = SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory)
    verify(allocated > 0 && allocated < 1024 * 1024 && manager.allocatedBytes() == allocated,
           "a 5 GiB sparse entry counts actually allocated space")
    let second = paths.infuseCacheDirectory.appendingPathComponent(".second-name")
    try fm.linkItem(at: f, to: second)
    verify(manager.allocatedBytes() == allocated, "hard links spanning cache subdirectories count one allocation")
    try fm.removeItem(at: f)
    verify(manager.allocatedBytes() == allocated, "removing one name keeps the correct allocation")
    try manager.clear()
    verify(manager.allocatedBytes() == 0, "clearing the final name drops allocation to zero")

    // macOS Foundation abbreviates /private/tmp only for existing file URLs.
    // The parent can still exist when both cache subdirectories were cleared.
    let aliasRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("QuarkFS-PathPolicy-\(UUID().uuidString)", isDirectory: true)
    let aliasPaths = AppPaths(baseDirectory: aliasRoot)
    defer { try? fm.removeItem(at: aliasRoot) }
    try aliasPaths.prepare()
    let aliasManager = SafeCacheManager(cacheRoot: aliasPaths.cacheDirectory, allowedParent: aliasRoot)
    try aliasManager.clear()
    try aliasPaths.prepare()
    verify(fm.fileExists(atPath: aliasPaths.mountCacheDirectory.path) && fm.fileExists(atPath: aliasPaths.infuseCacheDirectory.path),
           "cleared app-owned folders can be recreated under the same /private/tmp spelling")
    verify(!SafeCacheManager.isDescendant(root, of: URL(fileURLWithPath: root.path, isDirectory: false)),
           "directory hints cannot make the allowed parent its own descendant")
    let shortcut = aliasPaths.cacheDirectory.appendingPathComponent("shortcut")
    try fm.createSymbolicLink(at: shortcut, withDestinationURL: aliasPaths.runtimeDirectory)
    do {
        try SafeCacheManager(cacheRoot: shortcut, allowedParent: aliasRoot).validateRoot()
        verify(false, "a shortcut within the owned path is not accepted as a cache root")
    } catch SafeCacheError.unsafePath {
        verify(true, "a shortcut within the owned path is not accepted as a cache root")
    }

    print("CACHE_POLICY_RESULT: \(total - failed.count)/\(total) passed")
    if !failed.isEmpty {
        throw NSError(domain: "QuarkFS.CachePolicyChecks", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: failed.joined(separator: "; ")])
    }
}
