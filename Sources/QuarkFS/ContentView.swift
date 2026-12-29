import AppKit
import QuarkFSCore
import SwiftUI

struct ContentView: View {
    enum Page: String, CaseIterable {
        case overview = "连接概览"
        case cache = "空间与缓存"
        case components = "组件与账号"
        case activity = "运行记录"
        case updates = "版本与更新"

        var symbol: String {
            switch self {
            case .overview: "rectangle.connected.to.line.below"
            case .cache: "internaldrive"
            case .components: "person.crop.circle"
            case .activity: "waveform.path.ecg"
            case .updates: "arrow.down.circle"
            }
        }
    }

    // The menu bar says the same.
    static let expiredLoginNotice = "登录已失效，请重新扫码"
    static let slowReadNotice = "读取持续很慢。如果夸克官方应用速度正常，请重新扫码登录。"

    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var appearance
    @State private var page: Page
    @State private var mountPathInput: String
    @State private var portInput: String
    @State private var showMountSettings = false
    @State private var showBridgeSettings = false
    @State private var activityQuery = ""
    @State private var confirmClearSaveRecords = false
    @FocusState private var searching: Bool

    init(model: AppModel, initialPage: Page = .overview) {
        self.model = model
        _page = State(initialValue: initialPage)
        _mountPathInput = State(initialValue: model.settings.mountPath)
        _portInput = State(initialValue: String(model.settings.infusePort))
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(.secondary.opacity(0.20)).frame(width: 0.5)
            VStack(spacing: 0) {
                pageHeader
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if case .failed(let message) = model.status { warning(message) }
                        if let issue = model.bridgeCacheCleanupIssue { warning(issue) }
                        if let issue = model.readIssue { warning(issue) }
                        if model.isReadingSlowly, !model.isLoginExpired { warning(Self.slowReadNotice) }
                        if let release = model.automaticUpdateBanner { updateBanner(release) }
                        switch page {
                        case .overview: overview
                        case .cache: cache
                        case .components: components
                        case .activity: activity
                        case .updates: updateCard
                        }
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
                .id(page)
            }
            .background {
                Color(nsColor: .windowBackgroundColor)
                    .overlay(Color.primary.opacity(appearance == .dark ? 0 : 0.024))
            }
        }
        .frame(minWidth: 700, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await model.bootstrap() }
        .onChange(of: model.pendingUpdateCardFocus, initial: true) { _, pending in
            if pending, model.consumeUpdateCardFocus() { page = .updates }
        }
        .onChange(of: model.settings) { _, _ in Task { await model.persistSettings() } }
        .onChange(of: model.settings.mountPath) { _, path in mountPathInput = path }
        .onChange(of: model.settings.infusePort) { _, port in portInput = String(port) }
        .sheet(isPresented: $model.showingLogin) {
            QRLoginView { cookie in await model.saveCookieFromQR(cookie) }
        }
    }

    // MARK: - Navigation

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 42, height: 42)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("QuarkFS").font(.system(size: 17, weight: .bold, design: .rounded))
                    Text(model.displayVersion).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 7)
            .padding(.bottom, 23)
            .accessibilityElement(children: .combine)

            ForEach(Page.allCases, id: \.self) { item in
                if item == .activity { Divider().padding(.horizontal, 9).padding(.vertical, 8) }
                let selected = page == item
                Button {
                    page = item
                    if item == .components, !model.isChecking { Task { await model.refreshPreflight() } }
                    if item == .cache { model.refreshCacheUsage() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 19)
                            .accessibilityHidden(true)
                        Text(item.rawValue).fontWeight(selected ? .semibold : .regular)
                        Spacer(minLength: 0)
                        if item == .updates && model.availableUpdate != nil {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(Color.accentColor).accessibilityLabel("有新版本")
                        }
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 35)
                    .background(Color.accentColor.opacity(selected ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("page.\(item.symbol)")
            }
            Spacer(minLength: 12)
            SettingsLink {
                Label("自定义快捷键", systemImage: "keyboard")
                    .padding(.vertical, 7).padding(.horizontal, 10)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            Divider().padding(.horizontal, 9)
            accountState.padding(.leading, 11).padding(.top, 9)
        }
        .padding(.horizontal, 11).padding(.top, 32).padding(.bottom, 19)
        .frame(width: 180)
        .background(.regularMaterial)
        .background(Color.accentColor.opacity(0.045))
    }

    @ViewBuilder
    private var accountState: some View {
        if model.isLoginExpired {
            inlineNotice(Self.expiredLoginNotice)
        } else if model.loginSaveIssue != nil {
            inlineNotice("登录更新未保存")
        } else {
            HStack(spacing: 8) {
                Image(systemName: model.preflight.hasCredential ? "checkmark.shield.fill" : "person.crop.circle")
                    .foregroundStyle(model.preflight.hasCredential ? Color.green : .secondary)
                    .accessibilityHidden(true)
                Text(!model.preflight.hasCompletedCheck ? "正在检查账号" :
                    (model.preflight.hasCredential ? "夸克账号已登录" : "夸克账号未登录"))
                    .font(.callout)
            }
        }
    }

    private var pageHeader: some View {
        HStack(spacing: 10) {
            Text(page.rawValue).font(.system(size: 23, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            if page == .overview {
                Label(model.settings.allowPlayerSaveShare ? "只读 · 允许转存" : "只读", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if model.isBusy || model.isChecking {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(model.isChecking ? "正在检查" : "正在处理")
            }
            switch page {
            case .overview, .components:
                Button {
                    Task { await model.refreshPreflight() }
                    model.refreshCacheUsage()
                } label: {
                    Label(model.isChecking ? "检查中…" : "重新检查", systemImage: "arrow.clockwise")
                }
                .disabled(model.isChecking || model.isBusy)
            case .cache:
                Button { model.refreshCacheUsage() } label: {
                    Label("刷新用量", systemImage: "arrow.clockwise")
                }
            case .activity:
                Text("\(model.logs.count) 条").font(.callout).foregroundStyle(.secondary)
            case .updates:
                EmptyView()
            }
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 24).padding(.top, 25).padding(.bottom, 20)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Connections

    @ViewBuilder
    private var overview: some View {
        if model.preflight.hasCompletedCheck && !model.preflight.hasCredential {
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder").font(.title).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("登录夸克网盘").font(.headline)
                    Button("其他登录方式") { page = .components }.buttonStyle(.link)
                }
                Spacer()
                loginButton
            }
            .padding(15)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
        }
        finderPanel
        bridgePanel
        VStack(spacing: 0) {
            jumpRow(to: .cache, summary: "\(model.settings.profile.title)模式 · \(cacheSize)")
            Divider().padding(.leading, 29)
            jumpRow(to: .activity, summary: model.logs.last ?? "暂无记录")
        }
        .padding(.horizontal, 16).padding(.vertical, 3)
        .panelSurface()
    }

    private func jumpRow(to target: Page, summary: String) -> some View {
        Button {
            page = target
            if target == .cache { model.refreshCacheUsage() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: target.symbol).font(.body.weight(.medium))
                    .foregroundStyle(.secondary).frame(width: 19).accessibilityHidden(true)
                Text(target.rawValue).fontWeight(.medium).fixedSize()
                Spacer(minLength: 3)
                Text(verbatim: summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var finderPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ConnectionMark(kind: .finder)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Finder 本地磁盘").font(.system(size: 16, weight: .semibold))
                    Text(verbatim: model.settings.mountPath)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .foregroundStyle(.secondary).help(model.settings.mountPath)
                }
                Spacer(minLength: 4)
                StateLabel(title: model.status.title, symbol: model.status.symbol, color: statusColor)
            }
            if let problem = model.preflight.mountDirectoryProblem {
                inlineNotice(problem)
            }
            if model.preflight.hasCompletedCheck && !model.preflight.setupReady &&
                (!model.preflight.macFUSEReady || !model.preflight.engine.isQuarkCapable ||
                 model.preflight.engine.mountCommand != "cmount") {
                HStack {
                    Text("挂载前需要完成组件设置。").foregroundStyle(.secondary)
                    Button("检查组件") { page = .components }.buttonStyle(.link)
                }.font(.callout)
            }
            Divider()
            HStack(spacing: 8) {
                detailsButton("挂载设置", expanded: $showMountSettings)
                Spacer(minLength: 4)
                if model.shouldOfferUnmount {
                    Button("卸载", role: .destructive) { model.unmount() }
                        .disabled(model.status == .unmounting || model.isBusy)
                    openFinderButton.buttonStyle(.borderedProminent)
                } else {
                    openFinderButton
                    Button("挂载 Quark") { Task { await model.mount() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.preflight.ready || model.mountOperationInProgress || model.isBusy || model.isChecking)
                }
            }
            if showMountSettings {
                HStack {
                    TextField("挂载目录", text: $mountPathInput)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("挂载目录")
                        .onSubmit { applyMountPath() }
                    Button("选择…") { model.chooseMountFolder() }
                    Button("应用", action: applyMountPath)
                        .disabled(mountPathInput == model.settings.mountPath)
                }
                .disabled(!model.canEditMountPath)
                if model.shouldOfferUnmount { hint("卸载后可更改挂载目录。") }
                Toggle("挂载后自动打开 Finder", isOn: $model.settings.openFinderAfterMount)
                    .disabled(model.isBusy)
            }
        }
        .padding(17).panelSurface()
    }

    private var openFinderButton: some View {
        Button("在 Finder 中打开") { model.openMountFolder() }
            .disabled(!model.preflight.mountDirectoryReady)
    }

    private func applyMountPath() {
        let input = mountPathInput
        guard model.canEditMountPath, input != model.settings.mountPath else { return }
        Task { await model.applyMountPath(input) }
    }

    private var bridgePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ConnectionMark(kind: .bridge)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Infuse 本机连接").font(.system(size: 16, weight: .semibold))
                    Text(verbatim: "WebDAV · 127.0.0.1:\(model.settings.infusePort)")
                        .monospacedDigit().textSelection(.enabled).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                bridgeState
            }
            if model.infuseBridgeDetail != "已就绪 · 127.0.0.1:\(model.settings.infusePort)",
               model.infuseBridgeDetail != "尚未运行", model.infuseBridgeDetail != model.readIssue,
               model.preflight.hasCredential || model.infuseBridgeDetail != "请先登录夸克账号" {
                if model.isBusy {
                    hint(model.infuseBridgeDetail).textSelection(.enabled)
                } else {
                    inlineNotice(model.infuseBridgeDetail)
                }
            }
            Divider()
            HStack(spacing: 8) {
                detailsButton("连接设置", expanded: $showBridgeSettings)
                Spacer(minLength: 4)
                if model.infuseBridgeActive {
                    Button("停止") { Task { await model.disconnectInfuseBridge() } }
                        .disabled(model.isBusy)
                        .accessibilityLabel("停止 Infuse 连接")
                }
                if !model.infuseBridgeRunning { restartButton }
                Button("复制连接信息") { model.copyInfuseConnection() }
                    .help("复制本机 WebDAV 地址、用户名和密码")
                if model.infuseBridgeRunning { openInfuseButton }
            }
            if showBridgeSettings {
                HStack {
                    Text("端口")
                    TextField("8686", text: $portInput)
                        .frame(width: 74).accessibilityLabel("WebDAV 端口")
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.isBusy)
                        .onSubmit { applyPort() }
                    Button("应用端口", action: applyPort)
                        .disabled(model.isBusy || portInput == String(model.settings.infusePort))
                    Spacer(minLength: 4)
                    if model.infuseBridgeRunning { restartButton } else { openInfuseButton }
                }
                hint("无需挂载磁盘。用户名为 \(WebDAVCredentials.defaultUsername)，点“复制连接信息”可取得本机密码。更改端口后，请同步更新播放器中的设置。")
            }
        }
        .padding(17).panelSurface()
    }

    @ViewBuilder
    private var bridgeState: some View {
        if model.infuseBridgeRunning {
            StateLabel(title: "已就绪", symbol: "checkmark.circle.fill", color: .green)
        } else if model.infuseBridgeActive {
            if model.isBusy {
                StateLabel(title: "处理中", symbol: "clock", color: .blue)
            } else {
                StateLabel(title: "待检查", symbol: "exclamationmark.triangle", color: .orange)
            }
        } else {
            StateLabel(title: "未连接", symbol: "pause.circle", color: .secondary)
        }
    }

    private var restartButton: some View {
        Button(model.infuseBridgeActive ? "重新启动" : "启动连接") {
            Task { await model.restartInfuseBridge() }
        }
        .disabled(!model.preflight.hasCredential || !model.preflight.engine.isQuarkCapable ||
                  model.isBusy || model.isChecking)
    }

    private var openInfuseButton: some View {
        Button("打开 Infuse") { model.openInfuse() }
    }

    private func applyPort() {
        let input = portInput
        guard !model.isBusy, input != String(model.settings.infusePort) else { return }
        Task { await model.applyInfusePort(input) }
    }

    private func detailsButton(_ title: String, expanded: Binding<Bool>) -> some View {
        Button { expanded.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.bold)).frame(width: 10).accessibilityHidden(true)
                Text(title)
            }
            .padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.tint)
        .accessibilityValue(expanded.wrappedValue ? "已展开" : "已收起")
    }

    // MARK: - Settings & activity

    private var loginButton: some View {
        Button("扫码登录") { model.showingLogin = true }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canEditMountPath)
    }

    private var components: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 33)).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("夸克账号").font(.headline)
                        hint(model.preflight.hasCredential ? "登录信息保存在 macOS 钥匙串中。" : "用夸克 App 扫码，在手机上确认登录。")
                    }
                    Spacer()
                    if model.preflight.hasCredential {
                        Button("重新扫码") { model.showingLogin = true }
                            .disabled(!model.canEditMountPath)
                        Button("退出登录", role: .destructive) { Task { await model.forgetCredential() } }
                            .disabled(!model.canEditMountPath)
                    } else {
                        loginButton
                    }
                }
                if model.loginSaveIssue != nil {
                    HStack(spacing: 12) {
                        inlineNotice("登录更新未能保存，下次打开后可能变慢")
                        Spacer(minLength: 0)
                        Button("重试") { model.retryLoginSave() }
                            .accessibilityLabel("重试保存登录信息")
                    }
                }
                if !model.preflight.hasCredential {
                    Divider()
                    DisclosureGroup("无法扫码？使用 Cookie 登录") {
                        HStack {
                            SecureField("粘贴完整 Cookie", text: $model.cookieInput)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("夸克 Cookie")
                            Button("保存到钥匙串") { Task { await model.saveCookie() } }
                                .disabled(!model.canEditMountPath || model.cookieInput.isEmpty)
                        }
                        .padding(.top, 8)
                    }
                } else if model.shouldOfferUnmount {
                    hint("请先卸载磁盘，再重新扫码或退出登录。")
                }
            }
            .padding(17).panelSurface()

            saveShareCard

            VStack(alignment: .leading, spacing: 18) {
                checkRow(
                    title: "QuarkFS 引擎", detail: engineDetail,
                    passed: model.preflight.engine.isQuarkCapable && model.preflight.engine.mountCommand == "cmount"
                )
                Divider()
                checkRow(
                    title: "macFUSE 文件系统", detail: macFUSEDetail,
                    passed: model.preflight.macFUSEReady,
                    actionTitle: model.preflight.macFUSEReady ? nil : (model.preflight.macFUSEInstalled ? "重新检查" : "获取 macFUSE"),
                    action: {
                        if model.preflight.macFUSEInstalled { Task { await model.refreshPreflight() } }
                        else { model.openMacFUSEWebsite() }
                    }
                )
                Divider()
                hint("只有在 Finder 中挂载磁盘才需要 macFUSE。只使用本机 WebDAV 时，登录后即可在“连接概览”中启动连接。")
            }
            .padding(17).panelSurface()
            Button("返回连接概览") { page = .overview }.buttonStyle(.link)
        }
    }

    private var saveShareCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 12) {
                Text("播放器转存").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                saveShareState
            }
            Toggle("允许本机播放器把夸克分享存到我的网盘", isOn: $model.settings.allowPlayerSaveShare)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let notice = model.saveShareStatus.notice {
                HStack(spacing: 12) {
                    inlineNotice(notice)
                    if model.saveShareStatus.canRetry {
                        Spacer(minLength: 0)
                        Button("重试") { Task { await model.retrySaveShare() } }
                            .accessibilityLabel("重试播放器转存")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("只能保存分享和新建文件夹，不会删除、移动或改名你的文件。开启时，macOS 可能会询问是否允许读取钥匙串。")
                Text("以你的身份在这台 Mac 上运行的其他程序也能使用这个入口，而且不一定会先问你，不用时请关闭。")
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("保存记录")
                    Text("记录时间、文件数量、结果和文件夹编号，以及账号和分享的代号，不含链接、提取码和文件名。关闭开关或退出登录后仍会保留。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("清除保存记录…") { confirmClearSaveRecords = true }
            }
        }
        .padding(17).panelSurface()
        .alert("要清除保存记录吗？", isPresented: $confirmClearSaveRecords) {
            Button("清除", role: .destructive) { model.clearSaveRecords() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后不能恢复。网盘里的文件不受影响。")
        }
    }

    @ViewBuilder
    private var saveShareState: some View {
        switch model.saveShareStatus {
        case .off: EmptyView()
        case .on: StateLabel(title: "已开启", symbol: "checkmark.circle.fill", color: .green)
        case .paused: StateLabel(title: "已暂停", symbol: "pause.circle", color: .orange)
        case .failed, .unreadableCredential:
            StateLabel(title: "未能开启", symbol: "exclamationmark.triangle", color: .orange)
        }
    }

    private var cacheSize: String {
        model.cacheBytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: model.cacheBytes, countStyle: .file)
    }

    private var cache: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("当前磁盘缓存", systemImage: "internaldrive")
                            .font(.callout).foregroundStyle(.secondary)
                        Text(cacheSize)
                            .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                    }
                    Spacer()
                    Button("清理全部缓存", role: .destructive) { Task { await model.clearCache() } }
                        .disabled(!model.canClearCache)
                }
                hint("播放中的文件可能超过缓存上限。清理缓存会短暂中断 Infuse 连接。")
            }
            .padding(17).panelSurface()

            VStack(alignment: .leading, spacing: 14) {
                Text("缓存策略").font(.headline)
                Picker("缓存策略", selection: $model.settings.profile) {
                    ForEach(CacheProfile.allCases) { profile in
                        Text(profile.title).tag(profile)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().disabled(!model.canClearCache)
                hint(model.settings.profile.summary)
                Divider()
                HStack {
                    Toggle("关闭影片后自动清理", isOn: $model.settings.autoCleanup)
                    Spacer()
                    Stepper("等待 \(model.settings.cleanupDelaySeconds) 秒",
                            value: $model.settings.cleanupDelaySeconds, in: 15...600, step: 15)
                        .disabled(!model.settings.autoCleanup)
                }
                .disabled(model.settings.profile == .zeroResidual || !model.canClearCache)
            }
            .padding(17).panelSurface()
            if model.shouldOfferUnmount {
                Label("请先卸载磁盘，再更改缓存策略或清理缓存。", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var activity: some View {
        let matches = model.logs.reversed().filter { activityQuery.isEmpty || $0.localizedCaseInsensitiveContains(activityQuery) }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("搜索运行记录", text: $activityQuery)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .accessibilityLabel("搜索运行记录")
                    .onExitCommand {
                        if activityQuery.isEmpty { searching = false } else { activityQuery = "" }
                    }
                if !activityQuery.isEmpty {
                    Button { activityQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
                }
            }
            .padding(11).panelSurface()
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(searching ? Color.accentColor : .clear, lineWidth: 2))
            if matches.isEmpty {
                ContentUnavailableView(
                    model.logs.isEmpty ? "暂无记录" : "没有匹配的记录",
                    systemImage: model.logs.isEmpty ? "waveform.path.ecg" : "magnifyingglass"
                ).padding(.top, 30)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(matches.enumerated()), id: \.offset) { index, entry in
                        if index > 0 { Divider() }
                        Text(verbatim: entry).textSelection(.enabled)
                            .font(.system(.callout, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 11)
                    }
                }
                .padding(.horizontal, 15).padding(.vertical, 3).panelSurface()
            }
        }
    }

    private func hint(_ message: String) -> some View {
        Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func inlineNotice(_ message: String) -> some View {
        Label {
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }

    private func warning(_ message: String) -> some View {
        HStack(spacing: 12) {
            inlineNotice(message)
            Spacer(minLength: 0)
            if page != .overview && page != .components {
                Button("重新检查") { Task { await model.refreshPreflight() } }
                    .disabled(model.isChecking || model.isBusy)
            }
        }
        .padding(13)
        .background(.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Updates

    var updateCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .center, spacing: 12) {
                updateStatusView
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    if let release = model.availableUpdate {
                        Button("查看发行页面") {
                            model.openReleasePage(release)
                        }
                    }
                    Button("检查更新") {
                        Task { await model.checkForUpdatesManually() }
                    }
                    .disabled(model.isCheckingForUpdates)
                }
            }

            if let release = model.availableUpdate {
                let trimmedNotes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("更新说明")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: trimmedNotes)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineLimit(8)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            Divider()

            Toggle("自动检查更新", isOn: $model.settings.automaticUpdateCheck)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 3) {
                Text(Self.lastCheckCaption(model.lastUpdateCheck))
                Text("检查时只访问 GitHub 上的公开发行信息，不发送账号和文件信息。")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(17).panelSurface()
    }

    @ViewBuilder
    private var updateStatusView: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.isCheckingForUpdates {
                ProgressView()
                    .controlSize(.small)
                Text("正在检查更新")
                    .font(.headline)
            } else if let result = model.updateResult {
                switch result {
                case .upToDate:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已是最新版本")
                            .font(.headline)
                        Text("当前版本 \(model.displayVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .newerAvailable(let release):
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("发现新版本 \(release.version)")
                            .font(.headline)
                        Text("发布于 \(Self.releaseDateString(release.publishedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .couldNotCheck(.noPublicRelease):
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("无法检查更新")
                            .font(.headline)
                        Text(result.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .couldNotCheck(let failure):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("无法检查更新")
                            .font(.headline)
                        Text(failure.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("QuarkFS \(model.displayVersion)")
                    .font(.headline)
            }
        }
        .frame(minHeight: 36, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func updateBanner(_ release: UpdateChecker.Release) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text("QuarkFS \(release.version) 已发布")
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button("查看发行页面") {
                model.openReleasePage(release)
            }
            Button {
                model.dismissAutomaticUpdateBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("关闭")
            .help("关闭")
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func checkRow(
        title: String,
        detail: String,
        passed: Bool,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: passed ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(passed ? .green : .secondary)
                .accessibilityLabel(passed ? "已就绪" : "待设置")
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action).disabled(model.isChecking)
            }
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .mounted: .green
        case .failed: .orange
        case .mounting, .unmounting: .blue
        case .notMounted: .secondary
        }
    }

    private var macFUSEDetail: String {
        if model.preflight.macFUSEReady { return "已安装，系统扩展已加载" }
        if model.preflight.macFUSEInstalled { return "已安装，但系统扩展尚未加载；请在隐私与安全性中允许后重启" }
        return "需要安装并在系统设置中允许"
    }

    private var engineDetail: String {
        if model.preflight.engine.isQuarkCapable && model.preflight.engine.mountCommand != "cmount" {
            return "当前引擎缺少本地磁盘挂载功能，请重新安装 QuarkFS"
        }
        return model.preflight.engine.version ?? model.preflight.engine.problem ?? "未找到"
    }

    private static func releaseDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private static func lastCheckCaption(_ date: Date?) -> String {
        guard let date else { return "尚未检查" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "上次检查：\(formatter.string(from: date))"
    }
}

private extension View {
    func panelSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return self
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.035), in: shape)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.62), lineWidth: 0.7))
    }
}

private struct StateLabel: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(title).font(.callout.weight(.medium))
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .fixedSize()
        .padding(.vertical, 5).padding(.horizontal, 9)
        .background(color.opacity(0.11), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// Small, scalable channel illustrations. The adjacent text names each endpoint.
private struct ConnectionMark: View {
    enum Kind { case finder, bridge }
    let kind: Kind

    var body: some View {
        ZStack {
            if kind == .finder {
                Image(systemName: "folder.fill")
                    .font(.system(size: 43))
                    .foregroundStyle(LinearGradient(colors: [Color(red: 0.31, green: 0.83, blue: 1),
                                                            Color(red: 0.03, green: 0.43, blue: 0.95)],
                                                     startPoint: .top, endPoint: .bottom))
                    .shadow(color: .blue.opacity(0.15), radius: 2, y: 2)
                Image(systemName: "cloud.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.95))
                    .offset(y: 4)
            } else {
                let tile = RoundedRectangle(cornerRadius: 13, style: .continuous)
                tile.fill(LinearGradient(colors: [Color(red: 1, green: 0.76, blue: 0.22),
                                                   Color(red: 1, green: 0.38, blue: 0.08)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 41, height: 41)
                    .shadow(color: .orange.opacity(0.17), radius: 2, y: 2)
                Image(systemName: "play.fill")
                    .font(.system(size: 19)).foregroundStyle(.white)
                    .offset(x: 1)
            }
        }
        .frame(width: 46, height: 47)
        .accessibilityHidden(true)
    }
}
