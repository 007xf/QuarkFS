# QuarkFS for macOS

[English](README.md) | 简体中文

在 Finder 里浏览夸克网盘，或让同一台 Mac 上的播放器通过 WebDAV 读取文件。QuarkFS 是非官方的菜单栏工具，支持 **macOS 14 及以上的 Apple Silicon Mac**。Finder 磁盘和 WebDAV 都是**只读**的，QuarkFS 不会删除、移动或改名网盘里的文件。另有一个默认关闭的开关，打开后本机播放器可以把夸克分享存进你的网盘、新建文件夹。

[下载 2.1.1](https://github.com/007xf/QuarkFS/releases/tag/v2.1.1) · [安装与登录](#最快开始) · [Infuse](#infuse-配置) · [Flayer](#flayer) · [播放器转存](#播放器转存) · [常见问题](#常见问题)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/window-dark.png">
  <img alt="QuarkFS 2.1.1 连接概览：Finder 已挂载至 /Users/you/Quark，本机 WebDAV 已在 127.0.0.1:8686 就绪" src="docs/images/window-light.png" width="826">
</picture>

_连接概览。用示例数据在原生窗口中离屏渲染，未使用真实网盘账号。_

## 2.1.1（构建 1）的新内容

> 如果有 bug，请退回 [2.1.0 版本](https://github.com/007xf/QuarkFS/releases/tag/v2.1.0)。

- **夸克换发的登录信息会保存下来。** 以前 QuarkFS 不保存换发的部分，下次启动又用回上次扫码时的那一份。现在合并进钥匙串里原有的那一项。换发时不重启连接。没存成会提示，并保留旧的一份。
- **什么时候需要重新扫码。** 夸克答复登录已失效时，侧栏和菜单栏会提示重新扫码。读取持续低于 200 KB/s 时也会提示；这条只看速度，网络慢时也会出现。
- **可以直接重新扫码。** 在“组件与账号”点“重新扫码”，不用先退出登录。
- **没有用真实账号验证。** 只用模拟的夸克服务和本机文件离线测试过，不能保证这个版本能解决所有变慢的情况。

2.1.0 新增了默认关闭的[播放器转存](#播放器转存)。各版本的变化见 [05 更新记录.md](05%20更新记录.md)。

请只读取你有权访问的文件。本机连接就绪不代表网盘允许读取所有文件。遇到服务端限制时，QuarkFS 会显示原因，详见[大文件读取与限制](#大文件读取与限制)。

> **安全公告：** 1.0.0 至 1.1.2 版本的本机 WebDAV 未开启身份认证，请升级至 1.1.3 或更高版本。详见 [GHSA-vv59-62m4-xmr6](https://github.com/007xf/QuarkFS/security/advisories/GHSA-vv59-62m4-xmr6)。

## 最快开始

### 直接使用发布包

1. 从 [v2.1.1 发行页](https://github.com/007xf/QuarkFS/releases/tag/v2.1.1) 下载 `QuarkFS-2.1.1-macOS-arm64.zip` 和同名 `.sha256` 文件，在同一目录执行 `shasum -a 256 -c QuarkFS-2.1.0-macOS-arm64.zip.sha256`。校验不一致时不要安装。
2. 如果是升级，先停止播放、在 QuarkFS 中卸载磁盘并**退出应用**。解压后将 `QuarkFS.app` 拖进“应用程序”，替换同名旧版。旧版只保留 ZIP，避免 Spotlight 出现多个入口。
3. 本包为 **ad-hoc 签名，未使用 Apple Developer ID 签名或公证**。仅在确认来源可信、校验通过后操作：若首次打开被系统阻止，macOS 15 及以后可到“系统设置 → 隐私与安全性”查看是否有“仍要打开”；macOS 14 可在 Finder 中按住 Control 点按应用，选择“打开”。
4. 在“连接概览”点“扫码登录”，用夸克 App 扫码并确认。其他登录方式在“组件与账号”。登录凭据保存在 macOS 钥匙串中，请勿分享 Cookie 或复制出的连接信息。
5. 按需要选择下列一种或两种方式。使用期间保持 QuarkFS 运行。

| 使用方式 | 操作 |
| --- | --- |
| Finder 或读取本地文件的播放器 | 安装 [macFUSE](https://macfuse.github.io/)，按系统提示批准扩展并重启。在“组件与账号”重新检查，然后点“连接概览 → 挂载 Quark → 在 Finder 中打开”。默认目录为 `~/Quark`。要修改目录，先卸载，在“挂载设置”中选择空目录，或手动输入后点“应用”。 |
| 同一台 Mac 上的 Infuse、Flayer 或 WebDAV 播放器 | **无需 macFUSE。** 登录后自动启动 WebDAV，等“Infuse 本机连接”显示“已就绪”。若曾停止，点“启动连接”。停止这条连接不会卸载 Finder 磁盘。 |

两条路径都使用内置 rclone 引擎。WebDAV 只监听本机回环地址，需要用户名和密码，不向局域网开放。若应用异常退出，下次启动时会先核对本机进程记录，再清理遗留的连接进程。详见[架构与验证](docs/architecture.md)。

### 菜单栏与快捷键

菜单栏图标以形状区分挂载状态和读取问题；菜单另列出本机 WebDAV 状态。点侧栏的“自定义快捷键”即可录制新组合，Esc 取消、Delete 清除。快捷键仅在 QuarkFS 激活时生效：`⌥⌘O` 显示窗口，`⌥⌘E` 挂载或卸载，`⌥⌘F` 打开 Finder，`⌥⌘R` 重新检查，`⌥⌘K` 清理缓存。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-dark.png">
  <img alt="菜单栏图标放大示意：未挂载、处理中、已挂载、需要处理" src="docs/images/menubar-light.png" width="660">
</picture>

### 从源码构建

源码构建需要：

- macOS 14 或更高版本；
- Xcode Command Line Tools（提供 Swift 6 工具链）；
- Go 1.25 或更高版本（只在构建内置引擎时需要）；
- macFUSE（要使用 Finder/macFUSE 挂载时需要；没有它仍可构建和运行 WebDAV 读取路径）。

在 Finder 中按顺序双击：

1. `Scripts/01 构建引擎.command`：下载已锁定并校验的 rclone 源码，构建 Apple Silicon 引擎；
2. `Scripts/02 打包应用.command`：运行核心冒烟测试，编译 Apple Silicon 版本，签名并生成 `.build/QuarkFS.app`；
3. `Scripts/03 生成发布包.command`：生成 `QuarkFS-macOS-arm64.zip` 和 SHA-256 校验文件。对外发布时在包名中加入版本号，并重新生成校验文件。

本机安装或升级请运行 `Scripts/05 安全安装升级.command`。脚本会检查应用已经退出，验证新包，并把旧版保存为经过解压比对的 ZIP 后替换 `/Applications/QuarkFS.app`。不要把旧版展开为 `QuarkFS 1.x.app` 放在文稿、下载或备份目录；这会被 Spotlight 收录为另一个启动入口。项目根目录 `01 升级备份` 中保留的 ZIP 可用于恢复，不随构建清理删除，也不提交到 Git；账号与设置仍使用原有位置。

也可以在终端运行同名脚本。当前版本仅支持 Apple Silicon（M 系列芯片），不再构建 Intel 包。

## Infuse 配置

QuarkFS 运行并完成登录后，会自动启动只读 WebDAV。Infuse 的字段填写如下：

| 字段 | 值 |
| --- | --- |
| 类型 | WebDAV |
| 地址 | `127.0.0.1` |
| 端口 | `8686` |
| 路径 | `/` |
| HTTPS | 关闭 |
| 用户名 / 密码 | `quarkfs` / 点“复制连接信息”获取（每台 Mac 首次启动时随机生成，之后保持不变） |

在连接区域可以点击“复制连接信息”和“打开 Infuse”。复制的内容包含用户名和密码；密码只保存在仅当前用户可读的 `~/Library/Application Support/com.holmes.QuarkFS/WebDAV-Credentials.json`，以环境变量传给引擎，不出现在进程参数中。端口被占用时，展开“连接设置”，输入 1024–65535 之间的新端口并点击“应用端口”，随后同步修改 Infuse 的连接设置；已被其他程序占用的端口会直接拒绝，不会先停止正在使用的连接。点击“停止”仅关闭 Infuse 连接，不影响 Finder 挂载。重新打开窗口会保留本次运行中的停止状态；重新启动 App 后会自动连接。

如果 Infuse 看不到目录，先回到 QuarkFS 确认“Infuse 本机连接”显示“已就绪”，再展开“连接设置”，点“重新启动”；不要把 `~/Quark` 当作 Infuse 的网络地址。

## Flayer

使用带有 QuarkFS 专用来源的 Flayer 时，先在同一台 Mac 上登录 QuarkFS，等“Infuse 本机连接”显示“已就绪”。在 Flayer 中打开 **文件 → NAS 与媒体库…**（⇧⌘N），选择“网盘 → 夸克网盘（QuarkFS）”。专用来源自动读取本机端口和连接凭据，不必填写夸克账号密码，也不依赖 macFUSE。修改端口或重启 WebDAV 后，在 Flayer 重试。若当前版本没有此入口，可在支持 WebDAV 的播放器里按上表添加。

## 播放器转存

默认关闭，需要支持这个功能的播放器。Flayer 0.7.2 及更早的版本没有这个功能。

1. 登录 QuarkFS，在“组件与账号”的“播放器转存”里打开“允许本机播放器把夸克分享存到我的网盘”。macOS 可能会询问是否允许读取钥匙串。
2. 在播放器里选好分享和保存位置，然后确认。确认窗口由播放器显示，QuarkFS 不会再问一次。
3. 结果由播放器显示。“运行记录”只记已完成和结果未知的保存，不记被拒绝的。存好后，本机 WebDAV 会重新读取目录；在 Finder 磁盘里，或 WebDAV 正在播放时，最长可能要等 30 分钟才出现新文件。

使用前请留意：

- **其他程序也能用。** 开关打开时，以你的身份在这台 Mac 上运行的任何程序都能通过这个入口列出文件夹、新建文件夹和保存分享，而且不一定会先问你。不用时请关闭。
- **整份保存。** 不能只存分享里的一部分。每分钟最多保存 6 次。
- **接口没有公开。** 夸克可能随时改变或拒绝这些请求，也可能对账号采取限制。请只保存你有权使用的内容。
- **测试范围。** 在 macOS 27.3 上用一个真实夸克账号试过：新建一个文件夹，保存两份各含一个小文件的公开分享；重复保存同一份分享时，因目标文件夹里已有同名文件而被拒绝；关闭开关后，播放器不能保存。没有试过大分享、含多个文件或带提取码的分享、保存后在本机 WebDAV 里显示和播放、空间不足，以及重新登录后的情况；也完全没有在 macOS 14 上试过。其他情况只用模拟数据和本机文件做过离线测试。

## 常见问题

- **连接异常：** 点“重新检查”，在“组件与账号”确认状态。WebDAV 端口和重启操作在“连接设置”。“运行记录”支持搜索近期错误，分享前先移除个人路径、文件名和凭据。
- **缓存选项不可用：** 先停止播放、卸载 Finder 磁盘，等待操作完成。在“空间与缓存”查看用量和策略。清理缓存会短暂中断正在运行的 WebDAV 连接。
- **检查更新：** 在“版本与更新”查看上次检查时间、开关自动检查。发现新版后点“查看发行页面”打开 GitHub，QuarkFS 不会自动下载安装。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/update-dark.png">
  <img alt="升级提示示例：从 2.0.0 检测到 2.0.1，显示纯文本说明和发行页入口" src="docs/images/update-light.png" width="680">
</picture>

### 大文件读取与限制

2.0.1 在获取下载链接和读取文件时沿用 1.2.2 的夸克桌面版标识，扫码登录仍使用 QuarkFS 标识。实际可读范围由夸克按账号和文件决定。

直接读取和零残留模式下的 Finder 挂载不重复请求受限链接。缓存读取若重试后仍收到大小限制（代码 23018），连接区域、菜单栏与运行记录会显示原因和文件名。请在夸克官方应用确认可用的读取方式。如果提示登录过期，请在“组件与账号”点“重新扫码”。

### 挂载失败处理

1.1.1 起，挂载失败会结合本次引擎输出与新增日志说明原因。遇到 macFUSE “Resource busy / 错误 16”时，只有确认本次引擎已退出、目标位置没有挂载，才会等待片刻自动重试一次；仍失败时会保留明确提示。若引擎已退出但 Quark 挂载仍在，会显示需要处理，请关闭使用磁盘的窗口或播放器，再点“卸载 Quark”后重新挂载。卸载会等待系统确认挂载消失且本次引擎退出；无法读取系统挂载状态时，暂停挂载、清理缓存和退出。应用不会强制卸载其他磁盘，也不会删除挂载目录中的文件。

1.1.1 还会在初始化连接之前阻止第二个 QuarkFS 实例，重复打开只激活已运行的应用。macFUSE 资源忙碌也可能来自系统暂时状态；若重新检查与重试后仍失败，可在关闭应用后重启 Mac。

## 缓存与安全边界

QuarkFS 的只读挂载与 WebDAV 都会拒绝写入网盘，两条读取路径使用独立的缓存目录。

唯一能写入网盘的是默认关闭的[播放器转存](#播放器转存)，它只能新建文件夹和保存分享。打开后，QuarkFS 在仅当前用户可访问的本机套接字 `Runtime/save.sock` 上接受请求，不开网络端口。登录信息从钥匙串读出后留在 QuarkFS 的内存里。关闭开关后不再接受新请求，已经发出的保存会跟踪到结束。转存时，QuarkFS 向夸克发送分享编号、提取码、分享内项目的编号和目标文件夹编号；新建文件夹时发送文件夹名和上级文件夹编号。两者都带上你的 Cookie 和夸克桌面版标识。

| 模式 | Finder 磁盘挂载 | WebDAV |
| --- | --- | --- |
| 零残留（默认） | 视频数据不落盘，每个打开文件最多使用 256 MiB 内存预读 | 约 2 GiB 短时磁盘缓存，每个打开文件使用 16 MiB 内存缓冲 |
| 平衡 | 约 5 GiB 磁盘缓存，每个打开文件使用 16 MiB 内存缓冲，256 MiB 磁盘预读 | 约 5 GiB 磁盘缓存，每个打开文件使用 16 MiB 内存缓冲 |
| 高性能 | 约 20 GiB 磁盘缓存，每个打开文件使用 16 MiB 内存缓冲，512 MiB 磁盘预读 | 约 20 GiB 磁盘缓存，每个打开文件使用 16 MiB 内存缓冲 |

三种模式的 WebDAV 均缓存播放器请求的数据范围，不额外进行磁盘预读。两条服务各自计算磁盘缓存软上限，正在读取的文件可能超过软上限。修改缓存策略时，正在运行的 WebDAV 会自动重启并应用新设置。WebDAV 已停止时，切换到零残留会清空 WebDAV 缓存。

```text
~/Library/Application Support/com.holmes.QuarkFS
├── Cache
│   ├── Mount
│   └── Infuse
├── Runtime
│   ├── rclone.conf               # 本机 WebDAV，运行时存在
│   ├── rclone-mount.conf         # Finder 磁盘，挂载时存在
│   ├── SaveShare-channel.json     # 告诉播放器转存是否打开
│   ├── SaveShare-credential.json  # 本机访问令牌，仅在打开时存在
│   └── save.sock                  # 仅在打开时存在
├── SaveShare-Journal.json         # 防止重复保存，每条保留 24 小时
├── SaveShare-Records.jsonl        # 保存记录
└── SaveShare-Salt.json            # 生成账号和分享代号用的随机数
```

保存记录包含时间、操作、结果、文件数量和大小，夸克的文件夹编号，以及账号和分享的代号，不含链接、提取码、文件名和文件夹名。关闭开关或退出登录后，`Runtime` 以外的三个 `SaveShare` 文件仍会保留。“清除保存记录…”只删除保存记录，不影响防止重复保存的文件。

零残留模式下，WebDAV 文件关闭约一分钟后清理缓存，不受自动清理开关影响。停止、重启、退出登录或退出应用时，QuarkFS 会清空该 WebDAV 缓存。异常退出后，再次打开 QuarkFS 时会根据上次的进程记录恢复清理。如果清理失败，QuarkFS 会显示并记录错误，在下次启动 WebDAV 时重试。

平衡和高性能模式在 WebDAV 停止后保留缓存。开启自动清理时，缓存按设置的等待时间过期，退出应用时清空磁盘缓存。关闭自动清理时，有效期为 24 小时。

运行期配置保存在仅当前用户可访问的目录中，正常退出后删除，异常退出后在下次启动时删除。缓存清理器会拒绝根目录或中间目录上的符号链接，避免越界删除。挂载磁盘仍在使用、无法卸载时，App 会取消退出并保留连接。扫码期间使用独立的内存 Cookie 存储，完成网盘会话校验后才保存到 macOS 钥匙串。引擎日志只记录 NOTICE 及以上级别，每个日志超过 10 MB 时轮换并只保留一个备份。日志可能包含网络错误和文件路径，请在提交 Issue 前自行检查并脱敏。

更新检查仅访问 `api.github.com` 上 `007xf/QuarkFS` 仓库的公开发行信息：在“自动检查更新”开启时（默认开启），启动后和运行期间每 24 小时最多自动检查一次；因设备离线失败的自动检查会在 1 小时后重试，最多 3 次，之后等待 24 小时（手动检查、成功、被限流或非离线失败会重新计时 24 小时）；也可随时手动点击“检查更新”或菜单中的“检查更新…”。请求使用临时会话，禁用 Cookie、缓存、凭据存储和重定向，除 `User-Agent` 中的当前 QuarkFS 版本号外不发送任何账号、文件名或设备标识（与任何网络请求一样，GitHub 会看到请求的 IP 地址）。QuarkFS 绝不自动下载或安装更新，点击“查看发行页面”仅在默认浏览器中打开经校验的 `https://github.com/007xf/QuarkFS` 页面。如不需要自动检查，可在侧栏“版本与更新”页面中关闭“自动检查更新”。

钥匙串第一次询问时，请输入 Mac 登录密码并选择“始终允许”。应用会在同一次运行中复用已转换的凭据，挂载、卸载、重新挂载不会重复读取钥匙串。打开播放器转存时会再读取一次。夸克换发登录信息时，QuarkFS 会更新钥匙串里的同一项，macOS 可能会再询问。ad-hoc 签名的开发包在升级后可能被 macOS 视为新应用并再次询问一次。

## 项目结构

```text
Package.swift                 Swift Package 入口
Sources/QuarkFS               SwiftUI 窗口、菜单栏、快捷键与生命周期
Sources/QuarkFSCore           挂载计划、钥匙串、缓存、引擎定位
Sources/QuarkFSSmokeTests     不依赖账号的核心冒烟测试
Resources/                    App 图标、Info.plist
Scripts/01 构建引擎.command   下载校验并构建 rclone（arm64）
Scripts/02 打包应用.command   测试、编译、签名 App
Scripts/03 生成发布包.command 生成 ZIP 与 SHA-256
.github/workflows/ci.yml      GitHub 上的Apple Silicon编译检查
```

## 开源致谢

本项目的 SwiftUI 控制面板、缓存边界、钥匙串封装、Infuse WebDAV 生命周期和打包脚本是本仓库原创代码；挂载和网盘访问能力来自独立的 rclone 引擎构建。QuarkFS 不属于 Quark、Infuse、rclone 或 macFUSE 官方项目。

- [rclone/rclone](https://github.com/rclone/rclone)：命令行文件同步工具及其通用 VFS/FUSE/WebDAV 能力。
- [Quark Drive backend PR #9662](https://github.com/rclone/rclone/pull/9662)：夸克后端的公开讨论和实现来源；该 PR 在本项目锁定时仍为 Draft。
- [zly2006/rclone@47a62e1](https://github.com/zly2006/rclone/tree/47a62e1b6081b5b65664e5e8f2fa7477eba9bd6f)：本项目实际构建的固定提交。构建脚本同时校验归档 SHA-256，避免无意跟随变化的分支。
- [Cgofuse](https://github.com/winfsp/cgofuse)：rclone 在 macOS 上使用的 FUSE 绑定，遵循其 MIT 许可证。
- [macFUSE](https://github.com/macfuse/macfuse)：用户自行安装的系统扩展，本项目不重新分发，也不绕过 macOS 的系统扩展安全策略。

完整组件说明和许可证链接见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)；本仓库原创代码采用 [MIT License](LICENSE)；风险与责任边界见 [04 免责声明.md](04%20免责声明.md)。

## 开发验证

- `swift run --disable-sandbox --build-system native QuarkFSSmokeTests`：进程大输出/超时、缓存符号链接、挂载路径、旧设置迁移、WebDAV 响应与登录失败回归。
- `zsh Tests/QuarkFSCoreTests/RenderUpdateSnapshots.zsh --readme .build/readme-preview`：用示例状态离屏渲染原生主窗口、更新提示、菜单栏图标和小窗口测试，不截取桌面。
- `Scripts/04 检查应用行为.command`：使用本机测试服务验证启动、停止、端口切换、清理缓存、退出登录和 App 退出；不使用真实账号。
- `Scripts/06 检查单实例.command`：用独立进程验证同时启动保护、崩溃后的锁恢复、正常释放与符号链接拒绝。
- `zsh Tests/QuarkFSCoreTests/ScriptChecks.zsh`：在临时目录中检查测试脚本只链接当前源码、发布脚本拒绝缺少 cmount 的引擎、安装脚本的校验提示与中断恢复，以及 Gatekeeper 说明。只对临时测试应用运行隔离的安装脚本副本，不替换已安装的应用。
- 构建引擎后可运行 `python3 Tests/QuarkFSCoreTests/EngineIntegration.py .build/engine/rclone --mount`，使用临时文件检查运行配置解析、WebDAV 认证、分段读取、只读保护、日志参数及 macFUSE 挂载。
- 已安装并允许 macFUSE 的 Mac 可额外运行 `QUARKFS_TEST_REAL_ENGINE_PATH="$PWD/.build/engine/rclone" QUARKFS_TEST_BUSY_FIRST=1 "Scripts/04 检查应用行为.command"`：通过 AppModel 使用真实引擎挂载临时本地文件，检查读取、卸载、重新挂载、重复点击互斥与一次性 EBUSY 重试，并连续验证六次快速失败的错误捕获；不读取真实夸克账号。测试仅挂载本次创建的临时目录，失败时先尝试正常退出。
- GitHub CI 同时执行无账号回归检查并编译 Apple Silicon 版本。

更新内容见 [05 更新记录.md](05%20更新记录.md)。

## 已知限制

- 大文件可能被夸克拒绝；QuarkFS 提示原因，不更换身份反复请求。详见[大文件读取与限制](#大文件读取与限制)。
- 播放器转存依赖夸克没有公开的分享接口，随时可能失效。详见[播放器转存](#播放器转存)。
- Quark Drive 后端依赖夸克网页端接口和完整浏览器 Cookie；接口、风控或账号策略变化可能导致重新登录或暂时不可用。
- 上游 Quark 后端仍处于 Draft PR 讨论阶段，因此版本被固定；更新前应重新阅读上游许可证和变更。
- macFUSE 的系统扩展审批由 macOS 控制。QuarkFS 无法替用户批准扩展，也不能替代 Apple 的 Developer ID 签名和公证。
- 快捷键是 App 内菜单快捷键，不注册全局事件监听；只有 QuarkFS 处于前台/激活状态时生效，因此不会抢占其他 App 的全局快捷键。

## 许可证

原创代码采用 MIT。发布包中的 rclone 引擎是独立组件，版权归 rclone 的作者所有，采用 rclone 自己的 MIT 许可证；重新分发时请保留其版权声明和许可声明。详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。