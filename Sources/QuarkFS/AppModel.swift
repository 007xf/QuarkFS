import AppKit
import Foundation
import QuarkFSCore

enum MountStatus: Equatable {
    case notMounted
    case mounting
    case mounted
    case unmounting
    case failed(String)

    var title: String {
        switch self {
        case .notMounted: "未挂载"
        case .mounting: "正在挂载"
        case .mounted: "已挂载"
        case .unmounting: "正在卸载"
        case .failed: "需要处理"
        }
    }

    var symbol: String {
        switch self {
        case .notMounted: "externaldrive"
        case .mounting, .unmounting: "arrow.triangle.2.circlepath"
        case .mounted: "externaldrive.fill.badge.checkmark"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

}

struct PreflightState: Sendable {
    var hasCompletedCheck = false
    var engine = EngineInspection(
        path: nil,
        isQuarkCapable: false,
        mountCommand: nil,
        version: nil,
        problem: "正在检查"
    )
    var macFUSEInstalled = false
    var macFUSEReady = false
    var hasCredential = false
    var mountDirectoryReady = false
    var mountDirectoryProblem: String?

    var setupReady: Bool {
        engine.isQuarkCapable && engine.mountCommand == "cmount" && macFUSEReady && hasCredential
    }

    var needsSetup: Bool { hasCompletedCheck && !setupReady }

    var ready: Bool { setupReady && mountDirectoryReady }
}

/// The operating-system tools AppModel relies on. The behaviour checks replace
/// them to exercise busy or unreadable mounts without macFUSE.
struct SystemServices: Sendable {
    var mountTable = URL(fileURLWithPath: "/sbin/mount")
    var unmount = URL(fileURLWithPath: "/sbin/umount")
    var macFUSEStatus: @Sendable () -> (installed: Bool, ready: Bool) = {
        (EngineLocator.isMacFUSEInstalled, EngineLocator.isMacFUSEReady)
    }

    static let live = SystemServices()
}

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings
    @Published private(set) var status: MountStatus = .notMounted
    @Published private(set) var preflight = PreflightState()
    @Published private(set) var cacheBytes: Int64 = 0
    private lazy var cacheUsageRefresh: CacheUsageRefresh = {
        let manager = SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory)
        return CacheUsageRefresh(scan: { completed in
            Task.detached(priority: .utility) {
                let bytes = manager.allocatedBytes()
                await completed(bytes)
            }
        }, publish: { [weak self] bytes in self?.cacheBytes = bytes })
    }()
    @Published private(set) var infuseBridgeRunning = false
    @Published private(set) var infuseBridgeActive = false
    @Published private(set) var hasActiveMount = false
    @Published private(set) var isBusy = false
    @Published private(set) var isChecking = false
    @Published private(set) var infuseBridgeDetail = "尚未运行"
    @Published private(set) var bridgeCacheCleanupIssue: String?
    /// The latest read failure an engine logged, such as Quark refusing a
    /// large file; nil until one occurs after an engine starts.
    @Published private(set) var readIssue: String?
    @Published private(set) var shortcuts: ShortcutPreferences
    @Published private(set) var logs: [String] = []
    @Published var cookieInput = ""
    @Published var showingLogin = false
    @Published private(set) var isCheckingForUpdates = false
    @Published private(set) var updateResult: UpdateChecker.Result?
    @Published private(set) var knownNewerRelease: UpdateChecker.Release?
    @Published private(set) var automaticUpdateBanner: UpdateChecker.Release?
    @Published private(set) var lastUpdateCheck: Date?
    @Published private(set) var pendingUpdateCardFocus = false

    let paths: AppPaths
    let runningVersion: String?

    var displayVersion: String {
        guard let runningVersion, !runningVersion.isEmpty else { return "未知版本" }
        return ReleaseVersion(runningVersion)?.display ?? runningVersion
    }

    var availableUpdate: UpdateChecker.Release? {
        if case .newerAvailable(let release) = updateResult { return release }
        return knownNewerRelease
    }

    private let credentialStore: any CredentialStoring
    private let system: SystemServices
    private let defaults: UserDefaults
    private let openURL: @MainActor (URL) -> Void
    private let updateClock: () -> Date
    private let updateReevaluationInterval: TimeInterval
    private let wakeGracePeriod: TimeInterval
    private var previousAutomaticUpdateCheck: Bool
    private var lastWakeAt: Date?
    private var updateRecord: UpdateRecord
    private var updateChecker: UpdateChecker!
    private var updateScheduleTask: Task<Void, Never>?
    private var wakeCheckTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var previousCacheProfile: CacheProfile
    private var engineProcess: Process?
    /// A mount engine that unmount or quit is stopping on purpose. Its
    /// termination can be handled after that operation has already finished.
    private var intentionallyStoppedEngine: Process?
    private var infuseBridgeProcess: Process?
    /// A deliberate stop and the termination handler share one stop operation.
    private var bridgeStopTask: Task<Bool, Never>?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var mountDiagnostics: MountAttemptDiagnostics?
    private var mountNeedsRecovery = false
    private var mayRetryBusyMount = true
    private var mountRetryTask: Task<Void, Never>?
    private var mountLogMonitor: Task<Void, Never>?
    private var bridgeLogMonitor: Task<Void, Never>?
    @Published private var mountStateKnown = true
    private var activeMountPath: String?
    private var infuseBridgeSettings: AppSettings?
    private var cachedObscuredCookie: String?
    private var hasBootstrapped = false
    private var isShuttingDown = false
    private var preflightRevision = 0
    private let settingsKey = "QuarkFS.settings.v1"
    private let bridgeCacheCleanupKey = "QuarkFS.bridgeCacheCleanupPending"
    private let shortcutsKey = "QuarkFS.shortcuts.v1"
    private let updateKey = "QuarkFS.update.v1"

    /// The running WebDAV engine, for diagnostics and the behaviour checks.
    var infuseBridgeProcessIdentifier: Int32? {
        infuseBridgeProcess?.isRunning == true ? infuseBridgeProcess?.processIdentifier : nil
    }

    var mountOperationInProgress: Bool {
        status == .mounting || status == .unmounting || (engineProcess?.isRunning == true && !hasActiveMount)
    }

    var shouldOfferUnmount: Bool {
        hasActiveMount || mountOperationInProgress
    }

    var canEditMountPath: Bool {
        mountStateKnown && !hasActiveMount && !mountOperationInProgress && !isBusy
    }

    var canClearCache: Bool {
        mountStateKnown && !hasActiveMount && !mountOperationInProgress && !isBusy
    }

    init(
        credentialStore: any CredentialStoring = KeychainCredentialStore(),
        defaults: UserDefaults = .standard,
        paths: AppPaths = AppPaths(),
        system: SystemServices = .live,
        runningVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        updateClock: @escaping () -> Date = { Date() },
        updateReevaluationInterval: TimeInterval = 3600,
        wakeGracePeriod: TimeInterval = 60,
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        updateTransport: @escaping UpdateChecker.Transport
    ) {
        self.credentialStore = credentialStore
        self.system = system
        self.defaults = defaults
        self.paths = paths
        self.runningVersion = runningVersion
        self.updateClock = updateClock
        self.updateReevaluationInterval = updateReevaluationInterval
        self.wakeGracePeriod = wakeGracePeriod
        self.openURL = openURL
        let initialSettings: AppSettings
        if let data = defaults.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            initialSettings = decoded
        } else {
            initialSettings = AppSettings()
        }
        settings = initialSettings
        previousCacheProfile = initialSettings.profile
        previousAutomaticUpdateCheck = initialSettings.automaticUpdateCheck
        if let data = defaults.data(forKey: shortcutsKey),
           let decoded = try? JSONDecoder().decode(ShortcutPreferences.self, from: data) {
            shortcuts = decoded
        } else {
            shortcuts = ShortcutPreferences()
        }
        if let data = defaults.data(forKey: updateKey),
           let decoded = try? JSONDecoder().decode(UpdateRecord.self, from: data) {
            updateRecord = decoded
        } else {
            updateRecord = UpdateRecord()
        }
        lastUpdateCheck = [updateRecord.lastCheck, updateRecord.lastOfflineAutomaticAttempt].compactMap { $0 }.max()

        // Restore the last known newer release across relaunches while it is
        // still newer than the running version; drop it once upgraded or invalid.
        if let saved = updateRecord.latestKnownRelease {
            if let running = runningVersion.flatMap(ReleaseVersion.init),
               let savedVersion = ReleaseVersion(saved.version),
               let pageURL = UpdateChecker.validateReleasePage(saved.pageURL),
               running < savedVersion {
                let restored = UpdateChecker.Release(
                    parsedVersion: savedVersion,
                    pageURL: pageURL,
                    publishedAt: saved.publishedAt,
                    notes: ""
                )
                knownNewerRelease = restored
                updateResult = .newerAvailable(restored)
            } else {
                updateRecord.latestKnownRelease = nil
                if let data = try? JSONEncoder().encode(updateRecord) {
                    defaults.set(data, forKey: updateKey)
                }
            }
        }

        updateChecker = UpdateChecker(
            runningVersion: runningVersion,
            readSchedule: { [weak self] in
                guard let self else {
                    return UpdateChecker.Schedule(automaticEnabled: false, lastCheck: nil, lastAnnouncedVersion: nil)
                }
                return UpdateChecker.Schedule(
                    automaticEnabled: self.settings.automaticUpdateCheck,
                    lastCheck: self.updateRecord.lastCheck,
                    lastAnnouncedVersion: self.updateRecord.lastAnnouncedVersion,
                    lastOfflineAutomaticAttempt: self.updateRecord.lastOfflineAutomaticAttempt,
                    offlineAutomaticRetryCount: self.updateRecord.offlineAutomaticRetryCount
                )
            },
            recordCheck: { [weak self] date in
                self?.recordUpdateCheck(at: date)
            },
            recordOfflineAutomaticAttempt: { [weak self] date, count in
                self?.recordOfflineAutomaticUpdateAttempt(at: date, retryCount: count)
            },
            recordAnnouncement: { [weak self] version in
                self?.recordAnnouncedUpdateVersion(version)
            },
            clock: updateClock,
            onCheckingChanged: { [weak self] checking in
                self?.isCheckingForUpdates = checking
            },
            onCheckFinished: { [weak self] result in
                self?.recordFinishedUpdateCheck(result)
            },
            transport: updateTransport
        )
    }

    func shortcut(for action: ShortcutAction) -> AppShortcut {
        shortcuts[action]
    }

    @discardableResult
    func setShortcut(_ shortcut: AppShortcut, for action: ShortcutAction) -> Bool {
        guard let key = shortcut.key?.lowercased(),
              key.count == 1,
              key.first?.isLetter == true || key.first?.isNumber == true,
              shortcut.control || shortcut.option || shortcut.shift || shortcut.command else {
            return false
        }

        var normalized = shortcut
        normalized.key = key
        guard !ShortcutAction.allCases.contains(where: {
            $0 != action && shortcuts[$0] == normalized
        }) else { return false }

        shortcuts[action] = normalized
        persistShortcuts()
        return true
    }

    func clearShortcut(for action: ShortcutAction) {
        shortcuts[action] = .disabled
        persistShortcuts()
    }

    func resetShortcuts() {
        shortcuts = ShortcutPreferences()
        persistShortcuts()
    }

    private func persistShortcuts() {
        if let data = try? JSONEncoder().encode(shortcuts) {
            defaults.set(data, forKey: shortcutsKey)
        }
    }

    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        do {
            try paths.prepare()
        } catch {
            status = .failed(error.localizedDescription)
            appendLog("初始化失败：\(error.localizedDescription)")
        }
        // A crash or force quit skips the cleanup on quit. Each engine start
        // writes the config again, so a leftover copy or temp file is never needed.
        RuntimeConfiguration.remove(at: paths.runtimeConfig)
        await refreshPreflight()
        refreshCacheUsage()
        await restartInfuseBridge()
        startAutomaticUpdateSchedule()
    }

    func checkForUpdatesManually() async {
        let result = await updateChecker.checkManually()
        if case .newerAvailable(let release) = result,
           let banner = automaticUpdateBanner,
           !(release.parsedVersion < banner.parsedVersion) {
            automaticUpdateBanner = nil
        }
    }

    func checkForUpdatesAutomaticallyIfDue() async {
        guard !isShuttingDown else { return }
        if let lastWakeAt {
            let elapsedSinceWake = updateClock().timeIntervalSince(lastWakeAt)
            if elapsedSinceWake >= 0 && elapsedSinceWake < wakeGracePeriod {
                return
            }
        }
        guard await updateChecker.checkAutomaticallyIfDue() != nil else { return }
        if let notice = updateChecker.takeAutomaticNotice() {
            automaticUpdateBanner = notice
        }
    }

    func openReleasePage(_ release: UpdateChecker.Release) {
        guard let validated = UpdateChecker.validateReleasePage(release.pageURL.absoluteString) else { return }
        updateChecker.markAnnounced(release)
        if let banner = automaticUpdateBanner, !(release.parsedVersion < banner.parsedVersion) {
            automaticUpdateBanner = nil
        }
        openURL(validated)
    }

    func dismissAutomaticUpdateBanner() {
        if let banner = automaticUpdateBanner {
            updateChecker.markAnnounced(banner)
        }
        automaticUpdateBanner = nil
    }

    func requestUpdateCardFocus() {
        pendingUpdateCardFocus = true
    }

    @discardableResult
    func consumeUpdateCardFocus() -> Bool {
        guard pendingUpdateCardFocus else { return false }
        pendingUpdateCardFocus = false
        return true
    }

    /// Delays automatic update re-evaluation briefly after system wake so
    /// Wi-Fi has time to associate before a check runs.
    func handleSystemWake() {
        lastWakeAt = updateClock()
        wakeCheckTask?.cancel()
        let grace = max(0, wakeGracePeriod)
        wakeCheckTask = Task { @MainActor [weak self] in
            if grace > 0 {
                do { try await Task.sleep(for: .seconds(grace)) } catch { return }
            }
            guard !Task.isCancelled, let current = self else { return }
            await current.checkForUpdatesAutomaticallyIfDue()
        }
    }

    private func startAutomaticUpdateSchedule() {
        updateScheduleTask?.cancel()
        let interval = max(1, updateReevaluationInterval)
        let tolerance = min(300, interval / 4)
        updateScheduleTask = Task { @MainActor [weak self] in
            await self?.checkForUpdatesAutomaticallyIfDue()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval), tolerance: .seconds(tolerance)) } catch { return }
                guard !Task.isCancelled, let current = self else { return }
                await current.checkForUpdatesAutomaticallyIfDue()
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemWake()
                }
            }
        }
    }

    private func stopAutomaticUpdateSchedule() {
        updateScheduleTask?.cancel()
        updateScheduleTask = nil
        wakeCheckTask?.cancel()
        wakeCheckTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func recordUpdateCheck(at date: Date) {
        updateRecord.lastCheck = date
        updateRecord.lastOfflineAutomaticAttempt = nil
        updateRecord.offlineAutomaticRetryCount = 0
        lastUpdateCheck = date
        persistUpdateRecord()
    }

    private func recordOfflineAutomaticUpdateAttempt(at date: Date, retryCount: Int) {
        updateRecord.lastOfflineAutomaticAttempt = date
        updateRecord.offlineAutomaticRetryCount = retryCount
        lastUpdateCheck = [updateRecord.lastCheck, date].compactMap { $0 }.max()
        persistUpdateRecord()
    }

    private func recordAnnouncedUpdateVersion(_ version: String) {
        updateRecord.lastAnnouncedVersion = version
        persistUpdateRecord()
    }

    private func recordFinishedUpdateCheck(_ result: UpdateChecker.Result) {
        updateResult = result
        switch result {
        case .upToDate:
            knownNewerRelease = nil
            automaticUpdateBanner = nil
            if updateRecord.latestKnownRelease != nil {
                updateRecord.latestKnownRelease = nil
                persistUpdateRecord()
            }
        case .newerAvailable(let release):
            knownNewerRelease = release
            updateRecord.latestKnownRelease = UpdateRecord.KnownRelease(
                version: release.version,
                pageURL: release.pageURL.absoluteString,
                publishedAt: release.publishedAt
            )
            persistUpdateRecord()
        case .couldNotCheck:
            break
        }
        appendLog("更新检查：\(result.message)")
    }

    private func persistUpdateRecord() {
        if let data = try? JSONEncoder().encode(updateRecord) {
            defaults.set(data, forKey: updateKey)
        }
    }

    func persistSettings() async {
        let shouldRestartBridge = infuseBridgeProcess?.isRunning == true && infuseBridgeSettings.map {
            $0.profile != settings.profile
                || $0.autoCleanup != settings.autoCleanup
                || $0.cleanupDelaySeconds != settings.cleanupDelaySeconds
                || $0.infusePort != settings.infusePort
        } == true
        let autoCheckTurnedOn = !previousAutomaticUpdateCheck && settings.automaticUpdateCheck
        previousAutomaticUpdateCheck = settings.automaticUpdateCheck
        let switchedToZeroResidual = previousCacheProfile != .zeroResidual && settings.profile == .zeroResidual
        previousCacheProfile = settings.profile
        if switchedToZeroResidual {
            defaults.set(true, forKey: bridgeCacheCleanupKey)
        }
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
        if shouldRestartBridge {
            await restartInfuseBridge()
        } else if switchedToZeroResidual, !isBusy, !isShuttingDown {
            isBusy = true
            defer { isBusy = false }
            if await stopInfuseBridge() {
                _ = await recoverPreviousInfuseBridge()
            }
        }
        if autoCheckTurnedOn {
            Task { @MainActor [weak self] in
                await self?.checkForUpdatesAutomaticallyIfDue()
            }
        }
    }

    func refreshPreflight() async {
        preflightRevision += 1
        let revision = preflightRevision
        isChecking = true
        let mountPath = activeMountPath ?? settings.mountPath
        let support = paths.supportDirectory
        let store = credentialStore
        let system = system
        let snapshot = await Task.detached {
            var result = PreflightState()
            result.engine = EngineLocator.inspect(EngineLocator.locate())
            let macFUSE = system.macFUSEStatus()
            result.macFUSEInstalled = macFUSE.installed
            result.macFUSEReady = macFUSE.ready
            result.hasCredential = (try? store.contains()) == true
            let mounts = try? ProcessRunner.run(executable: system.mountTable, arguments: [])
            if mounts?.status != 0 {
                result.mountDirectoryProblem = "无法读取系统挂载状态，请重新检查；挂载和缓存清理已暂停"
            } else if MountDetector.presence(output: mounts?.standardOutput ?? "", path: mountPath) == .quark {
                result.mountDirectoryReady = true
            } else {
                do {
                    _ = try MountDirectory.validate(path: mountPath, supportDirectory: support)
                    result.mountDirectoryReady = true
                } catch {
                    result.mountDirectoryProblem = error.localizedDescription
                }
            }
            result.hasCompletedCheck = true
            return result
        }.value
        guard revision == preflightRevision else { return }
        preflight = snapshot
        isChecking = false
        refreshMountStatus()
    }

    func applyMountPath(_ path: String) async {
        guard canEditMountPath else { return }
        do {
            let url = try MountDirectory.validate(path: path, supportDirectory: paths.supportDirectory)
            settings.mountPath = url.path
            await persistSettings()
            status = .notMounted
            await refreshPreflight()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func chooseMountFolder() {
        guard canEditMountPath else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "设为挂载位置"
        panel.message = "选择个人文件夹内的空文件夹"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in await self?.applyMountPath(url.path) }
        }
    }

    func applyInfusePort(_ text: String) async {
        guard !isBusy else { return }
        guard let port = Int(text), (1024...65535).contains(port) else {
            infuseBridgeDetail = "端口应为 1024–65535 之间的整数"
            return
        }
        guard port != settings.infusePort else { return }
        // Check before stopping a working bridge or saving a port that would
        // fail on every launch.
        guard WebDAVHealth.isPortAvailable(port) else {
            infuseBridgeDetail = "端口 \(port) 已被其他程序占用，仍使用端口 \(settings.infusePort)"
            appendLog(infuseBridgeDetail)
            return
        }
        let previousPort = settings.infusePort
        let bridgeWasRunning = infuseBridgeRunning
        settings.infusePort = port
        await persistSettings()
        // The probe binds 127.0.0.1 only and can miss a listener on all
        // addresses; restore the working port if the restart failed.
        if bridgeWasRunning, !infuseBridgeRunning {
            let failure = infuseBridgeDetail
            settings.infusePort = previousPort
            await persistSettings()
            await restartInfuseBridge()
            appendLog("端口 \(port) 无法使用（\(failure)），已恢复端口 \(previousPort)")
        }
    }

    /// The local WebDAV server requires these credentials; players such as
    /// Infuse store them once, since they persist across launches.
    func webDAVCredentials() throws -> WebDAVCredentials {
        try paths.prepare()
        return try WebDAVCredentials.loadOrCreate(at: paths.webDAVCredentials)
    }

    func infuseConnectionText() throws -> String {
        let credentials = try webDAVCredentials()
        return "WebDAV\n服务器：127.0.0.1\n端口：\(settings.infusePort)\n路径：/\nHTTPS：关闭\n"
            + "用户名：\(credentials.username)\n密码：\(credentials.password)"
    }

    func copyInfuseConnection(to pasteboard: NSPasteboard = .general) {
        do {
            let text = try infuseConnectionText()
            // The text contains the WebDAV password. Clipboard managers that
            // follow the nspasteboard.org conventions skip concealed and
            // transient items instead of recording and syncing them.
            let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
            pasteboard.declareTypes([.string, concealed, transient], owner: nil)
            pasteboard.setString(text, forType: .string)
            pasteboard.setData(Data(), forType: concealed)
            pasteboard.setData(Data(), forType: transient)
            appendLog("Infuse 连接信息已复制（含用户名和密码）")
        } catch {
            appendLog("无法读取本机连接密码：\(error.localizedDescription)")
        }
    }

    func openInfuse() {
        let app = URL(fileURLWithPath: "/Applications/Infuse.app")
        if FileManager.default.fileExists(atPath: app.path) {
            NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, _ in }
        } else {
            NSWorkspace.shared.open(URL(string: "https://firecore.com/infuse")!)
        }
    }

    func disconnectInfuseBridge() async {
        guard !isBusy, !isShuttingDown else { return }
        isBusy = true
        defer { isBusy = false }
        _ = await stopInfuseBridge()
    }

    func saveCookie() async {
        let cookie = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else {
            status = .failed("请粘贴完整的夸克 Cookie")
            return
        }
        await saveCredential(cookie, message: "登录信息已保存到 macOS 钥匙串")
    }

    /// Returns false when the login could not be saved; the reason is shown
    /// in the status so the login sheet can offer a new QR code.
    @discardableResult
    func saveCookieFromQR(_ cookie: String) async -> Bool {
        await saveCredential(cookie, message: "夸克扫码登录成功，凭据已写入钥匙串")
    }

    @discardableResult
    private func saveCredential(_ cookie: String, message: String) async -> Bool {
        // A scan can complete while another operation, such as cache cleanup,
        // is still running. Wait for it rather than dropping a valid login.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        while isBusy, !isShuttingDown, clock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard !Task.isCancelled, !isShuttingDown else { return false }
        guard canEditMountPath else {
            let reason = !mountStateKnown ? "无法读取系统挂载状态，请点“重新检查”"
                : (hasActiveMount || mountOperationInProgress) ? "请先卸载 Quark"
                : "其他操作仍在进行"
            status = .failed("登录信息尚未保存：\(reason)，然后重新扫码或保存 Cookie")
            appendLog("登录信息尚未保存：\(reason)")
            return false
        }
        isBusy = true
        defer { isBusy = false }
        let wasRunning = infuseBridgeRunning
        // Dismissing the sheet cancels the QR task, but it must not cancel
        // restoration of the old account or startup of a committed new one.
        // Await the independently owned task while the operation gate is held.
        func startCommittedBridge() async {
            await Task { @MainActor in await self.startInfuseBridge() }.value
        }
        do {
            guard await stopInfuseBridge() else {
                status = .failed("登录信息尚未保存：无法停止本机连接，请重试")
                return false
            }
            guard !Task.isCancelled, !isShuttingDown else {
                if wasRunning && !isShuttingDown { await startCommittedBridge() }
                return false
            }
            try credentialStore.save(cookie)
            cachedObscuredCookie = nil
            cookieInput = ""
            showingLogin = false
            RuntimeConfiguration.remove(at: paths.runtimeConfig)
            appendLog(message)
            await startCommittedBridge()
            return true
        } catch {
            if wasRunning && !isShuttingDown { await startCommittedBridge() }
            status = .failed(error.localizedDescription)
            return false
        }
    }

    func forgetCredential() async {
        guard canEditMountPath else {
            status = .failed("请先卸载 Quark")
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            guard await stopInfuseBridge() else { return }
            try credentialStore.delete()
            cachedObscuredCookie = nil
            RuntimeConfiguration.remove(at: paths.runtimeConfig)
            appendLog("已从钥匙串删除夸克登录信息")
            await refreshPreflight()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func mount(retryBusyMount: Bool = true) async {
        guard !mountOperationInProgress, !hasActiveMount, !isBusy, !isChecking else { return }
        isBusy = true
        defer { isBusy = false }
        await refreshPreflight()
        if hasActiveMount { return }
        let presence = mountPresence(at: settings.mountPath)
        guard presence == .none else {
            refreshMountStatus()
            return
        }
        guard preflight.ready,
              let enginePath = preflight.engine.path,
              let command = preflight.engine.mountCommand else {
            status = .failed("请先完成下方所有运行条件")
            return
        }

        do {
            try prepareMountDirectory()
            let mountSettings = settings
            let mountPath = mountSettings.mountPath
            let engine = URL(fileURLWithPath: enginePath)
            try await prepareRuntimeConfig(engine: engine)
            let plan = MountPlanBuilder.make(settings: mountSettings, paths: paths, command: command)
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            let diagnostics = MountAttemptDiagnostics(logFile: paths.logFile)
            let logTail = EngineLogTail(url: paths.logFile)
            process.executableURL = engine
            process.arguments = [plan.command] + plan.arguments
            process.environment = RuntimeConfiguration.engineEnvironment(inheriting: ProcessInfo.processInfo.environment)
            process.standardOutput = stdout
            process.standardError = stderr

            // Reserve both readers before starting the child: a very short
            // failure may otherwise be classified before its stderr arrives.
            let readers = DispatchGroup()
            readers.enter()
            readers.enter()
            process.terminationHandler = { [weak self] terminated in
                DispatchQueue.global().async {
                    _ = readers.wait(timeout: .now() + 2)
                    Task { @MainActor [weak self] in
                        self?.handleTermination(process: terminated, status: terminated.terminationStatus)
                    }
                }
            }

            try process.run()
            engineProcess = process
            activeMountPath = mountPath
            outputPipe = stdout
            errorPipe = stderr
            mountDiagnostics = diagnostics
            mountNeedsRecovery = false
            mayRetryBusyMount = retryBusyMount
            status = .mounting
            readIssue = nil
            mountLogMonitor?.cancel()
            mountLogMonitor = monitorEngineLog(logTail, source: "磁盘挂载") { [weak self] in
                self?.engineProcess === process
            }
            appendLog("正在挂载 \(mountPath)")
            for pipe in [stdout, stderr] {
                DispatchQueue.global().async { [weak self] in
                    defer { readers.leave() }
                    let handle = pipe.fileHandleForReading
                    while true {
                        let data = handle.availableData
                        guard !data.isEmpty else { break }
                        diagnostics.append(data)
                        let line = String(decoding: data, as: UTF8.self)
                        Task { @MainActor [weak self] in
                            guard let self, !self.isShuttingDown, self.engineProcess === process else { return }
                            self.appendEngineOutput(line)
                        }
                    }
                    try? handle.close()
                }
            }

            Task {
                await self.confirmMount(process: process, path: mountPath, openFinder: mountSettings.openFinderAfterMount)
            }
        } catch {
            status = .failed(error.localizedDescription)
            appendLog("挂载失败：\(error.localizedDescription)")
        }
    }

    func unmount() {
        guard status != .unmounting, !isBusy else { return }
        mountRetryTask?.cancel()
        mountRetryTask = nil
        let process = engineProcess
        let mountPath = activeMountPath ?? settings.mountPath
        let presence = mountPresence(at: mountPath)
        guard presence != .unknown else {
            mountStateKnown = false
            status = .failed("无法读取系统挂载状态，已保留文件系统引擎，请重新检查")
            return
        }
        guard presence != .conflict else {
            hasActiveMount = false
            status = .failed("挂载位置被其他磁盘占用，QuarkFS 不会卸载它")
            appendLog("拒绝卸载：挂载位置不是 Quark macFUSE 磁盘")
            return
        }
        guard process != nil || presence == .quark else {
            activeMountPath = nil
            hasActiveMount = false
            mountNeedsRecovery = false
            status = .notMounted
            return
        }
        status = .unmounting
        isBusy = true
        appendLog("正在卸载 Quark")

        let unmountTool = system.unmount
        Task { @MainActor [weak self, mountPath, process, presence, unmountTool] in
            guard let self else { return }
            defer { self.isBusy = false }
            if presence == .quark {
                let result = await Task.detached {
                    try? ProcessRunner.run(
                        executable: unmountTool,
                        arguments: [mountPath], timeout: 8
                    )
                }.value
                // An exit code alone does not establish that the mount is gone.
                let remaining = self.mountPresence(at: mountPath)
                guard remaining == .none else {
                    self.hasActiveMount = remaining == .quark
                    self.mountStateKnown = remaining != .unknown
                    let detail = result?.standardError.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    self.status = .failed(remaining == .unknown
                        ? "无法确认卸载结果，已保留文件系统引擎，请重新检查"
                        : "卸载未完成，请关闭正在使用磁盘的窗口或播放器后重试")
                    self.appendLog(detail.isEmpty ? "卸载未完成，已保留文件系统引擎" : "卸载未完成：\(detail)")
                    return
                }
            }
            // From here the engine's exit is the requested outcome.
            if let process { self.intentionallyStoppedEngine = process }
            if let process, process.isRunning {
                guard await ProcessRunner.stop(process) else {
                    // The engine keeps running, so a later exit is not the requested one.
                    self.intentionallyStoppedEngine = nil
                    self.status = .failed("文件系统引擎尚未停止，请稍后重试")
                    return
                }
            }
            let finalPresence = self.mountPresence(at: mountPath)
            guard finalPresence == .none else {
                self.mountStateKnown = finalPresence != .unknown
                self.hasActiveMount = finalPresence == .quark
                self.mountNeedsRecovery = finalPresence == .quark
                self.status = .failed("引擎已停止，但挂载状态仍需处理；请重新检查后安全卸载")
                return
            }
            self.activeMountPath = nil
            self.hasActiveMount = false
            self.mountNeedsRecovery = false
            self.status = .notMounted
            self.refreshMountStatus()
        }
    }

    func clearCache() async {
        guard canClearCache else {
            status = .failed("请先卸载，再清理磁盘缓存")
            return
        }
        isBusy = true
        defer { isBusy = false }
        let restartBridge = infuseBridgeProcess?.isRunning == true
        guard await stopInfuseBridge() else { return }
        do {
            let manager = SafeCacheManager(
                cacheRoot: paths.cacheDirectory,
                allowedParent: paths.supportDirectory
            )
            try await Task.detached { try manager.clear() }.value
            try paths.prepare()
            defaults.removeObject(forKey: bridgeCacheCleanupKey)
            bridgeCacheCleanupIssue = nil
            cacheUsageRefresh.cleared()
            appendLog("QuarkFS 磁盘缓存已清理")
        } catch {
            status = .failed(error.localizedDescription)
        }
        if restartBridge { await startInfuseBridge() }
    }

    func refreshCacheUsage() {
        cacheUsageRefresh.request()
    }

    func openMountFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: activeMountPath ?? settings.mountPath))
    }

    func openMacFUSEWebsite() {
        NSWorkspace.shared.open(URL(string: "https://macfuse.github.io/")!)
    }

    func restartInfuseBridge() async {
        guard !isBusy, !isShuttingDown else { return }
        isBusy = true
        defer { isBusy = false }
        guard await stopInfuseBridge() else { return }
        await startInfuseBridge()
    }

    private func startInfuseBridge() async {
        guard infuseBridgeProcess?.isRunning != true else { return }
        guard await recoverPreviousInfuseBridge() else { return }

        await refreshPreflight()
        guard preflight.hasCredential,
              preflight.engine.isQuarkCapable,
              let enginePath = preflight.engine.path else {
            infuseBridgeRunning = false
            infuseBridgeDetail = preflight.hasCredential ? "未找到可用引擎" : "请先登录夸克账号"
            return
        }

        guard WebDAVHealth.isPortAvailable(settings.infusePort) else {
            infuseBridgeDetail = "端口 \(settings.infusePort) 不可用或已被占用，请确认没有运行另一份 QuarkFS.app，或更换端口"
            appendLog(infuseBridgeDetail)
            return
        }

        do {
            let engine = URL(fileURLWithPath: enginePath)
            try await prepareRuntimeConfig(engine: engine)
            let credentials = try webDAVCredentials()
            let process = Process()
            process.executableURL = engine
            let bridgeSettings = settings
            process.arguments = InfusePlanBuilder.make(settings: bridgeSettings, paths: paths)
            process.environment = RuntimeConfiguration.engineEnvironment(inheriting: ProcessInfo.processInfo.environment)
                .merging(credentials.engineEnvironment) { _, required in required }
            let logTail = EngineLogTail(url: paths.webDAVLogFile)

            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] terminated in
                Task { @MainActor [weak self] in
                    guard let self, self.infuseBridgeProcess === terminated,
                          self.bridgeStopTask == nil else { return }
                    _ = await self.stopInfuseBridge(terminated, unexpectedExit: true)
                }
            }

            try process.run()
            infuseBridgeProcess = process
            infuseBridgeActive = true
            infuseBridgeSettings = bridgeSettings
            let record: EngineProcessRecord
            do {
                guard let observed = EngineProcessRecord(runningProcess: process.processIdentifier,
                                                         cacheProfile: bridgeSettings.profile,
                                                         listenerPort: bridgeSettings.infusePort, version: runningVersion) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try observed.save(to: paths.webDAVEngineRecord)
                record = observed
            } catch {
                // A player must not send a credential when it cannot identify this
                // listener. Keep the normal stop/cleanup path, not a half-ready bridge.
                guard await stopInfuseBridge() else { return }
                infuseBridgeDetail = "无法保存本机连接的进程记录；已停止连接，请检查运行目录能否写入"
                appendLog(infuseBridgeDetail)
                return
            }
            if bridgeCacheCleanupIssue != nil {
                let expiry = bridgeSettings.profile == .zeroResidual ? "，引擎仍按 60 秒最大闲置时间清理缓存" : ""
                appendLog("本机连接缓存重试清理失败，已启动连接\(expiry)")
            }
            infuseBridgeDetail = "正在检查本机连接…"
            readIssue = nil
            bridgeLogMonitor?.cancel()
            bridgeLogMonitor = monitorEngineLog(logTail, source: "Infuse 连接") { [weak self] in
                self?.infuseBridgeProcess === process
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            // Connection refusals return immediately. Use a monotonic startup budget,
            // not an attempt count that gives a cold engine only ~2 seconds to bind.
            func ownsListener() async -> Bool {
                // Large FD tables should not be walked on the UI thread.
                let owns = await Task.detached {
                    record.ownsLoopbackListener(port: bridgeSettings.infusePort)
                }.value
                return owns && infuseBridgeProcess === process && process.isRunning && !Task.isCancelled
            }
            let clock = ContinuousClock()
            let bindDeadline = clock.now.advanced(by: .seconds(10))
            var healthDeadline: ContinuousClock.Instant?
            while clock.now < (healthDeadline ?? bindDeadline), !Task.isCancelled {
                guard infuseBridgeProcess === process, process.isRunning else { return }
                // Do not send credentials until the exact recorded PID/start time owns
                // this listening socket. A connect/port-available test cannot prove that.
                if await ownsListener() {
                    if healthDeadline == nil {
                        // Preserve the previous allowance for a bound but slow upstream:
                        // ten two-second HTTP attempts plus the retry intervals.
                        healthDeadline = clock.now.advanced(by: .seconds(22))
                    }
                    let health = await WebDAVHealth.check(
                        url: URL(string: "http://127.0.0.1:\(bridgeSettings.infusePort)/")!, session: session,
                        authorization: credentials.authorization
                    )
                    guard infuseBridgeProcess === process, process.isRunning, !Task.isCancelled else { break }
                    if await ownsListener() {
                        if health == .ready {
                            infuseBridgeRunning = true
                            infuseBridgeDetail = "已就绪 · 127.0.0.1:\(bridgeSettings.infusePort)"
                            appendLog("Infuse 本机连接已通过目录读取检查")
                            return
                        }
                        if case .failed(let detail) = health {
                            guard await stopInfuseBridge() else { return }
                            infuseBridgeDetail = detail
                            appendLog(detail)
                            return
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { break }
            }
            guard infuseBridgeProcess === process, process.isRunning, await stopInfuseBridge() else { return }
            infuseBridgeDetail = Task.isCancelled ? "本机连接启动已取消"
                : (healthDeadline == nil ? "无法确认本机引擎已监听 \(bridgeSettings.infusePort) 端口，已停止连接，请检查端口后重试"
                   : "启动超时，请检查 \(bridgeSettings.infusePort) 端口和夸克登录状态后重试")
            appendLog(infuseBridgeDetail)
        } catch {
            infuseBridgeRunning = false
            infuseBridgeDetail = "启动失败：\(error.localizedDescription)"
            appendLog("Infuse 本机连接\(infuseBridgeDetail)")
        }
    }

    private func stopInfuseBridge() async -> Bool {
        if let bridgeStopTask { return await bridgeStopTask.value }
        guard let process = infuseBridgeProcess else {
            infuseBridgeRunning = false
            infuseBridgeActive = false
            return true
        }
        return await stopInfuseBridge(process, unexpectedExit: false)
    }

    private func stopInfuseBridge(_ process: Process, unexpectedExit: Bool) async -> Bool {
        let task = Task { @MainActor in
            defer { bridgeStopTask = nil }
            if !unexpectedExit {
                infuseBridgeDetail = "正在停止本机连接…"
                guard await ProcessRunner.stop(process) else {
                    infuseBridgeDetail = "无法停止本机连接，已保留缓存，请重试"
                    appendLog(infuseBridgeDetail)
                    return false
                }
            }

            infuseBridgeRunning = false
            bridgeLogMonitor?.cancel()
            bridgeLogMonitor = nil
            if infuseBridgeSettings?.profile == .zeroResidual {
                await clearStoppedBridgeCache()
            }
            guard infuseBridgeProcess === process else { return false }
            EngineProcessRecord.remove(at: paths.webDAVEngineRecord)
            infuseBridgeProcess = nil
            infuseBridgeSettings = nil
            infuseBridgeActive = false
            if unexpectedExit {
                infuseBridgeDetail = "连接已停止（代码 \(process.terminationStatus)），请重新启动并检查端口或登录状态"
                appendLog(infuseBridgeDetail)
            } else {
                infuseBridgeDetail = "尚未运行"
            }
            return true
        }
        bridgeStopTask = task
        return await task.value
    }

    private func recoverPreviousInfuseBridge() async -> Bool {
        // Stop a recorded leftover before clearing its cache, even when signed out.
        if let previousEngine = EngineProcessRecord.load(from: paths.webDAVEngineRecord) {
            switch await previousEngine.stopIfOrphan(requiredArgument: paths.runtimeConfig.path) {
            case .stopped:
                appendLog("已停止上次异常退出后遗留的 Infuse 连接引擎")
            case .stillRunning:
                infuseBridgeDetail = "上次的 Infuse 连接引擎尚未停止，已保留缓存，请重试"
                appendLog(infuseBridgeDetail)
                return false
            case .inactive:
                break
            }
            // Older records lack a profile. Use the current selection for them.
            if (previousEngine.cacheProfile ?? settings.profile) == .zeroResidual {
                defaults.set(true, forKey: bridgeCacheCleanupKey)
            }
        }
        if defaults.bool(forKey: bridgeCacheCleanupKey) {
            await clearStoppedBridgeCache()
        }
        EngineProcessRecord.remove(at: paths.webDAVEngineRecord)
        return true
    }

    private func clearStoppedBridgeCache() async {
        // The retry must outlive this engine record and a normal app quit.
        defaults.set(true, forKey: bridgeCacheCleanupKey)
        let manager = SafeCacheManager(cacheRoot: paths.infuseCacheDirectory, allowedParent: paths.supportDirectory)
        do {
            try await Task.detached { try manager.clear() }.value
            defaults.removeObject(forKey: bridgeCacheCleanupKey)
            bridgeCacheCleanupIssue = nil
            refreshCacheUsage()
        } catch {
            let issue = "无法清理本机连接缓存：\(error.localizedDescription)"
            bridgeCacheCleanupIssue = issue
            appendLog(issue)
        }
    }

    private func prepareMountDirectory() throws {
        let url = try MountDirectory.validate(path: settings.mountPath, supportDirectory: paths.supportDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        settings.mountPath = url.path
    }

    private func prepareRuntimeConfig(engine: URL) async throws {
        let obscured = try await obscuredCookie(engine: engine)
        try paths.prepare()
        try RuntimeConfiguration.write(obscuredCookie: obscured, to: paths.runtimeConfig)
    }

    private func obscuredCookie(engine: URL) async throws -> String {
        if let cachedObscuredCookie {
            return cachedObscuredCookie
        }
        guard let cookie = try credentialStore.load(), !cookie.isEmpty else {
            throw QuarkLoginError.missingCookie
        }
        let result = try await Task.detached {
            try ProcessRunner.run(
                executable: engine,
                arguments: ["obscure", "-"],
                input: Data((cookie + "\n").utf8)
            )
        }.value
        guard result.status == 0 else {
            throw CocoaError(.executableLoad, userInfo: [
                NSLocalizedDescriptionKey: result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
        }
        let obscured = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedObscuredCookie = obscured
        return obscured
    }

    func shutdownNow() async -> Bool {
        guard !isBusy, !isShuttingDown else {
            appendLog("操作正在进行，请完成后再退出")
            return false
        }
        isShuttingDown = true
        isBusy = true
        mountRetryTask?.cancel()
        mountRetryTask = nil
        defer { isBusy = false; isShuttingDown = false }
        // The WebDAV bridge is independent of the mount. Stop it only once the
        // quit can no longer be cancelled by the mount, so a cancelled quit
        // keeps Infuse playing.
        let mountPath = activeMountPath ?? settings.mountPath
        let presence = mountPresence(at: mountPath)
        guard presence != .unknown else {
            status = .failed("无法确认系统挂载状态，退出已取消；请重新检查")
            return false
        }
        if presence == .quark {
            let unmountTool = system.unmount
            let result = await Task.detached {
                try? ProcessRunner.run(executable: unmountTool, arguments: [mountPath], timeout: 8)
            }.value
            // The disk may have already been released by Finder or the engine.
            // Only the mount table decides whether proceeding is safe, not an exit code.
            let remaining = mountPresence(at: mountPath)
            guard remaining == .none else {
                mountStateKnown = remaining != .unknown
                if remaining != .unknown { hasActiveMount = remaining == .quark }
                let detail: String
                switch remaining {
                case .unknown: detail = "无法确认卸载结果，退出已取消；请重新检查"
                case .conflict: detail = "卸载期间目标位置被其他磁盘占用，退出已取消；请重新检查"
                default: detail = result == nil ? "无法执行卸载命令，退出已取消；请重新检查后安全卸载"
                    : "磁盘未能卸载，退出已取消；请关闭播放器后重试"
                }
                status = .failed(detail)
                appendLog(detail)
                return false
            }
        }

        if let process = engineProcess, process.isRunning {
            intentionallyStoppedEngine = process
            guard await ProcessRunner.stop(process) else {
                intentionallyStoppedEngine = nil
                return false
            }
        }
        // A mount can finish between the first presence check and stopping a
        // starting engine. Do not exit or clear its cache on stale evidence.
        let finalPresence = mountPresence(at: mountPath)
        guard finalPresence == .none || finalPresence == .conflict else {
            mountStateKnown = finalPresence != .unknown
            hasActiveMount = finalPresence == .quark
            mountNeedsRecovery = finalPresence == .quark
            status = .failed("挂载状态仍需处理，退出已取消；请重新检查后安全卸载")
            return false
        }
        guard await stopInfuseBridge() else { return false }
        RuntimeConfiguration.remove(at: paths.runtimeConfig)
        // Keep the existing quit policy for the app's whole cache, separate
        // from the zero-residual WebDAV cleanup when its engine stops.
        if settings.profile == .zeroResidual || settings.autoCleanup {
            let manager = SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory)
            try? await Task.detached { try manager.clear() }.value
        }
        stopAutomaticUpdateSchedule()
        return true
    }

    private func confirmMount(process: Process, path: String, openFinder: Bool) async {
        for _ in 0..<120 {
            try? await Task.sleep(for: .milliseconds(250))
            guard engineProcess === process, process.isRunning, status == .mounting else { return }
            switch mountPresence(at: path) {
            case .unknown:
                // A transient mount-table read failure must not be treated as
                // success or trigger cleanup of a possibly active filesystem.
                continue
            case .quark:
                hasActiveMount = true
                activeMountPath = path
                status = .mounted
                appendLog("Quark 已作为本地磁盘挂载")
                if openFinder {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
                return
            case .conflict:
                hasActiveMount = false
                status = .failed("挂载位置被其他磁盘占用，请更换目录")
                appendLog("挂载失败：目标位置被非 Quark 磁盘占用")
                if process.isRunning { process.terminate() }
                return
            case .none:
                continue
            }
        }

        guard engineProcess === process, process.isRunning, status == .mounting else { return }
        let presence = mountPresence(at: path)
        if presence == .quark {
            hasActiveMount = true
            activeMountPath = path
            status = .mounted
            appendLog("Quark 已作为本地磁盘挂载")
            if openFinder { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            return
        }
        guard presence == .none else {
            mountStateKnown = presence != .unknown
            status = .failed("无法确认挂载是否完成，已保留文件系统引擎；请重新检查")
            return
        }
        status = .failed("挂载未在 30 秒内完成，请查看运行记录")
        appendLog("挂载超时，正在停止未完成的文件系统引擎")
        _ = await ProcessRunner.stop(process)
    }

    private func handleTermination(process: Process, status terminationStatus: Int32) {
        guard engineProcess === process else { return }
        let intendedStop = intentionallyStoppedEngine === process
        if intendedStop { intentionallyStoppedEngine = nil }
        let wasUnmounting = self.status == .unmounting || intendedStop
        let failedDuringStartup = self.status == .mounting
        let mountPath = activeMountPath ?? settings.mountPath
        let diagnosticOutput = mountDiagnostics?.text ?? ""
        outputPipe = nil
        errorPipe = nil
        mountDiagnostics = nil
        engineProcess = nil
        let presence = mountPresence(at: mountPath)
        mountStateKnown = presence != .unknown
        if infuseBridgeProcess?.isRunning != true {
            RuntimeConfiguration.remove(at: paths.runtimeConfig)
        }

        if presence == .none, settings.profile == .zeroResidual || settings.autoCleanup {
            try? SafeCacheManager(
                cacheRoot: paths.mountCacheDirectory,
                allowedParent: paths.supportDirectory
            ).clear()
            try? paths.prepare()
        }
        refreshCacheUsage()

        if presence == .none, failedDuringStartup, terminationStatus != 0,
           mayRetryBusyMount, !isShuttingDown,
           MountAttemptDiagnostics.isBusyFailure(output: diagnosticOutput) {
            hasActiveMount = false
            activeMountPath = nil
            appendLog("macFUSE 暂时忙碌；已确认旧引擎退出且没有挂载，稍候自动重试一次")
            mountRetryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.mountRetryTask = nil
                guard !self.isShuttingDown, !self.isBusy, !self.isChecking,
                      self.engineProcess == nil, self.settings.mountPath == mountPath,
                      self.mountPresence(at: mountPath) == .none else {
                    self.status = .failed("挂载资源仍需检查，自动重试已暂停；请重新检查后挂载")
                    self.refreshMountStatus()
                    return
                }
                self.status = .notMounted
                await self.mount(retryBusyMount: false)
            }
            return
        }

        if presence == .quark {
            hasActiveMount = true
            activeMountPath = mountPath
            mountNeedsRecovery = true
            self.status = .failed("文件系统引擎已停止，但 Quark 挂载仍在；请先卸载后重新挂载")
            appendLog("检测到残留 Quark 挂载，已保留缓存并等待安全卸载")
        } else if presence == .unknown {
            self.status = .failed("文件系统引擎已停止，无法确认挂载状态；已保留缓存，请重新检查")
        } else if presence == .conflict {
            hasActiveMount = false
            activeMountPath = nil
            self.status = .failed("挂载位置被其他磁盘占用，QuarkFS 不会卸载它")
        } else if wasUnmounting {
            hasActiveMount = false
            activeMountPath = nil
            self.status = .notMounted
        } else if terminationStatus == 0 {
            hasActiveMount = false
            activeMountPath = nil
            self.status = .notMounted
        } else if case .failed = self.status {
            hasActiveMount = false
            activeMountPath = nil
        } else {
            hasActiveMount = false
            activeMountPath = nil
            self.status = .failed(MountAttemptDiagnostics.failureMessage(status: terminationStatus, output: diagnosticOutput))
        }
        if case .failed(let detail) = self.status { appendLog(detail) }
        appendLog("文件系统引擎已停止")
    }

    private func refreshMountStatus() {
        let mountPath = activeMountPath ?? settings.mountPath
        let presence = mountPresence(at: mountPath)
        mountStateKnown = presence != .unknown
        switch presence {
        case .unknown:
            status = .failed("无法读取系统挂载状态，请重新检查；挂载和缓存清理已暂停")
        case .quark:
            let newlyAdopted = !hasActiveMount
            hasActiveMount = true
            activeMountPath = mountPath
            if mountNeedsRecovery {
                status = .failed("文件系统引擎已停止，但 Quark 挂载仍在；请先卸载后重新挂载")
            } else if status != .mounting && status != .unmounting {
                status = .mounted
            }
            if newlyAdopted {
                appendLog("检测到已有 Quark 挂载点，已接管状态")
            }
        case .conflict:
            hasActiveMount = false
            activeMountPath = nil
            if !mountOperationInProgress {
                status = .failed("挂载位置被其他磁盘占用，请更换目录")
            }
        case .none:
            hasActiveMount = false
            mountNeedsRecovery = false
            if status == .mounted || status == .unmounting {
                activeMountPath = nil
                status = .notMounted
            }
        }
    }

    private func mountPresence(at path: String) -> MountPresence {
        guard let result = try? ProcessRunner.run(
            executable: system.mountTable,
            arguments: []
        ), result.status == 0 else {
            return .unknown
        }
        return MountDetector.presence(
            output: result.standardOutput + result.standardError,
            path: path
        )
    }

    /// Engines write read failures only to their log files. Follow the log
    /// while the engine is current and report each distinct issue once.
    func monitorEngineLog(
        _ tail: EngineLogTail,
        source: String,
        interval: Duration = .seconds(1),
        read: @escaping @Sendable (EngineLogTail) async -> [EngineIssue] = { tail in
            await Task.detached(priority: .utility) { tail.readNewLines().compactMap(EngineIssue.classify) }.value
        },
        isCurrent: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            var reported: Set<EngineIssue> = []
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, isCurrent() else { return }
                // A quit can be declined. Keep monitoring the surviving engine.
                if self.isShuttingDown { continue }
                let issues = await read(tail)
                // A replacement, stop, or quit can run on MainActor while the file is read.
                // The detached I/O can finish after its owning task has been cancelled.
                guard !Task.isCancelled, isCurrent() else { return }
                if self.isShuttingDown { continue }
                // The cap bounds per-file reports; an expired login is reported once
                // however many other issues came first.
                for issue in issues where reported.count < 20 || issue == .loginExpired {
                    guard reported.insert(issue).inserted else { continue }
                    // "Too many errors" follows the actual cause; keep showing the cause.
                    if !reported.contains(.loginExpired) || issue == .loginExpired {
                        if case .repeatedReadFailures(let file) = issue,
                           reported.contains(.downloadSizeLimit(file: file)) ||
                           reported.contains(.incompleteRead(file: file)) {
                            // Only a known cause for the same file takes precedence.
                        } else {
                            self.readIssue = issue.message
                        }
                    }
                    self.appendLog("\(source)：\(issue.message)")
                    if issue == .loginExpired, source == "Infuse 连接", self.infuseBridgeRunning {
                        self.infuseBridgeDetail = issue.message
                    }
                }
            }
        }
    }

    private static let activityLogLimit = 120
    // DateFormatter is confined to MainActor; follow the user's locale and time zone.
    private static let activityLogClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func appendEngineOutput(_ text: String) {
        let lines = text.split(whereSeparator: \.isNewline).suffix(Self.activityLogLimit)
        guard !lines.isEmpty else { return }
        // A pipe read is one arrival. Publish once and never timestamp lines already
        // outside the visible window. Keep each line's text and original order.
        let prefix = Self.activityLogClock.string(from: Date()) + "  "
        var visible = Array(logs.suffix(Self.activityLogLimit - lines.count))
        visible.append(contentsOf: lines.map { prefix + $0 })
        logs = visible
    }

    private func appendLog(_ line: String) {
        let entry = Self.activityLogClock.string(from: Date()) + "  " + line
        if logs.count < Self.activityLogLimit {
            logs.append(entry)
        } else {
            logs = Array(logs.suffix(Self.activityLogLimit - 1)) + [entry]
        }
    }
}

#if QUARKFS_SNAPSHOTS
extension AppModel {
    /// Prepares a deterministic offline state for README window snapshots.
    /// Runs real preflight against injected SystemServices without starting a
    /// live WebDAV listener on port 8686 or touching any real mount folder.
    func bootstrapReadmeFixture(cacheBytes: Int64, logs: [String]) async {
        hasBootstrapped = true
        try? paths.prepare()
        await refreshPreflight()
        infuseBridgeRunning = true
        infuseBridgeActive = true
        infuseBridgeDetail = "已就绪 · 127.0.0.1:\(settings.infusePort)"
        self.cacheBytes = cacheBytes
        self.logs = logs
        readIssue = nil
    }
}
#endif
