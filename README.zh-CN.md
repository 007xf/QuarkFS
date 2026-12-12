# QuarkFS for macOS

[English](README.md) | 简体中文

QuarkFS 是一个非官方的 macOS 菜单栏工具，把夸克网盘以只读方式提供给 Finder、Infuse 和其他支持本地文件的播放器。它包含两条互相独立的读取路径：

```text
Finder / 其他本地文件应用 ──► macFUSE 挂载 ──► QuarkFS 内置 rclone 引擎 ──► 夸克
Infuse ───────────────────► 127.0.0.1:8686 只读 WebDAV ──► 同一个引擎 ──► 夸克
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/window-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/window-light.png">
  <img alt="QuarkFS 主窗口界面：Finder 本地磁盘已挂载在 /Users/you/Quark，Infuse 本机 WebDAV 连接在 127.0.0.1:8686 就绪" src="docs/images/window-light.png" width="780">
</picture>

_主窗口界面：Finder 本地磁盘已挂载，Infuse 本机连接就绪。_

第二条路径解决了 Infuse 不接受 macFUSE 本地目录作为媒体来源的问题。WebDAV 只绑定到本机回环地址，不对局域网开放，并要求本机生成的用户名和密码，其他用户、沙盒应用和网页无法匿名读取。QuarkFS 退出时会关闭桥接进程。异常退出后，再次打开 QuarkFS 时会根据上次的进程记录停止遗留的桥接进程。

> **安全公告：** 1.0.0 至 1.1.2 版本的本机 WebDAV 未开启身份认证，请升级至 1.1.3 或更高版本。详见 [GHSA-vv59-62m4-xmr6](https://github.com/007xf/QuarkFS/security/advisories/GHSA-vv59-62m4-xmr6)。

## 1.3.0（构建 9）的新内容

- 授权文件遇到临时断流时，每个内容分段最多额外请求两次。已读出部分数据时，只有原地址、强 ETag 和剩余字节范围都能核实时才续读；否则停止并提示重新打开。服务拒绝、登录失效或限流不触发这种重试。连续分段也核对版本，读取失败后不拼接旧文件的只读缓存。
- 扫码成功后关闭弹窗不再中断新连接；保存前取消不会覆盖原账号。避免把影片文件名误当成登录失效或大小限制。
- 无法确认 QuarkFS 已退出时，升级程序保留原应用并停止；发行 ZIP 只含应用，不带构建机元数据旁文件。
- 停止或切换引擎后，不再把旧诊断显示成当前错误。一次到达的多行活动日志合并更新，保留最近 120 行。短命令的标准输出或错误输出单独超过 4 MiB 时明确报错，不把不完整文本当作系统状态；此限制不适用于媒体或缓存。
- 登录和文件请求统一使用 QuarkFS 自身标识，保留原有账号凭据、缓存偏好、挂载目录和 WebDAV 端口。[大文件读取与限制](#大文件读取与限制)列出这项兼容性变化。
- 就绪检查仍要验证完整 DAV XML 和所请求的根目录；遇到限流或临时服务故障会明确提示，不再误报为登录失败。
- 本机进程记录可选字段 `maxConcurrentStreams: 1` 建议播放器一次只读一个文件流；旧记录没有该字段时也按单流处理。该值不代表上游吞吐能力，也不代替对进程、端口和认证的核验。

## 1.2.2 的新内容

- 首次生成或修复本机 WebDAV 凭据时，并发调用会取得同一份密码；临时读取失败不会擅自换密。凭据和引擎进程记录均以仅当前用户可读写的权限原子发布。
- 引擎记录新增可选应用版本和监听端口，供播放器发现服务，不代替对进程和端口归属的验证。无法写出记录时会停掉刚启动的服务并说明原因，不再报告已就绪。
- 启动时仍做目录读取检查，但只请求资源类型，不再取一整目录的大小、时间等无关属性；子目录成功不再掩盖根目录失败。引擎日志轮转后不再漏报新日志开头或拼接上一次的半行。
- 传输引擎、缓存策略和上游限制均未变。这次减少的是启动检查的元数据量，不是网盘播放速度实测。

## 1.2.1 的新内容

- WebDAV 缩小向网盘请求的分段范围和内存缓冲。平衡和高性能模式的磁盘挂载也缩小内存缓冲，并将预读移到磁盘。这些改动旨在减少播放器跳播时需要等待读取的数据。在一个账号上实测过一次（高性能模式，本机 WebDAV）：在已打开的文件里向前跳约 96 MiB，1.2.0 在 75 秒内没有返回数据，1.2.1 在 1.2 到 1.7 秒后返回第一个字节；首次打开文件和跳到从未读过的位置所需的时间没有变化，网盘自身的限速也不受影响。其他模式和其他播放器尚未实测。
- **默认模式启用短时缓存。** 零残留模式现在会短暂缓存 WebDAV 读取的视频数据，文件关闭约一分钟后清理，服务停止时清空。

## 1.2.0 的新内容

- 旧版对部分大文件的处理不同，升级前请看[当前读取限制](#大文件读取与限制)。
- **版本更新检查。** QuarkFS 默认每 24 小时最多自动检查一次本仓库在 GitHub 上的公开发行信息，也可在主窗口“版本与更新”卡片、菜单栏或应用菜单中随时手动检查，并可随时关闭自动检查。发现新版本时仅提示并打开官方发行页面，不会自动下载或安装。

  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/update-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/update-light.png">
    <img alt="版本与更新卡片：显示发现新版本 1.2.0、更新说明以及查看发行页面按钮" src="docs/images/update-light.png" width="780">
  </picture>

- **新菜单栏图标。** 菜单栏图标改为单色模板形状（云、水流、硬盘），通过四种不同形状区分未挂载、正在挂载 / 卸载、已挂载和需要处理状态，不依赖颜色。

  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/menubar-light.png">
    <img alt="菜单栏图标四种状态示意图：未挂载、正在挂载 / 卸载、已挂载、需要处理" src="docs/images/menubar-light.png" width="780">
  </picture>

  _以上为放大绘制的四种菜单栏图标状态示意图，用于展示形状区别，并非真实 macOS 菜单栏截图。_

## 现在能做什么

- 菜单栏常驻入口，使用单色模板图标（云、水流、硬盘），以未挂载、挂载/卸载中、已挂载、需要处理四种不同形状呈现状态，不依赖颜色区分。
- 只读 macFUSE 挂载，默认目录为 `~/Quark`。
- 自动启动本机只读 WebDAV，默认 `http://127.0.0.1:8686`；支持独立启动/停止、自定义端口、复制连接信息及打开 Infuse。
- 连接会先完成真实 WebDAV 目录检查，再显示“已就绪”；端口占用和登录失败会显示错误。播放时夸克拒绝下载（如代码 23018 下载大小限制）、登录失效或连续读取失败，会显示在连接区域、菜单栏和运行记录中。
- 挂载目录支持选择器和显式应用，拒绝包含文件或覆盖应用数据的位置；输入过程不创建文件夹。
- “首次设置”仅在组件或账号尚未就绪时显示；全部正常后自动隐藏，右上角“组件与账号”可随时展开查看或退出登录。
- 扫码登录或粘贴 Cookie；登录信息只存储在 macOS 钥匙串，不写入仓库或普通明文配置。
- “零残留 / 平衡 / 高性能”三档缓存策略，以及专用缓存清理。
- 版本更新检查（仅提示，不自动下载或安装）：默认开启后每 24 小时最多自动检查一次本仓库的 GitHub 公开发行信息，也可在主窗口“版本与更新”卡片、菜单栏或应用菜单中随时手动检查。
- 默认快捷键：`⌥⌘O` 显示窗口、`⌥⌘E` 挂载/卸载、`⌥⌘F` 打开 Finder、`⌥⌘R` 重新检查、`⌥⌘K` 清理缓存。
- Bob 风格的快捷键录制页：点击组合框后直接按键，修饰键高亮；Esc 取消、Delete 清除、重复组合拒绝保存。
- 应用和内置引擎均可生成 Apple Silicon（arm64）版本。

## 最快开始

### 直接使用发布包

1. 使用 Apple Silicon（M 系列芯片）Mac，系统为 macOS 14 或更高版本。
2. 如果需要 Finder 本地磁盘挂载，安装 [macFUSE](https://macfuse.github.io/)，按系统提示允许扩展并重启；只使用 Infuse 本机连接可以跳过。
3. 从 [GitHub Releases](https://github.com/007xf/QuarkFS/releases/latest) 下载 `QuarkFS-macOS-arm64.zip`，解压后把 `QuarkFS.app` 拖入“应用程序”。
4. 当前包为本地 ad-hoc 签名，尚未使用 Apple Developer ID 公证，第一次打开会被 Gatekeeper 拦截。macOS 15 及以后：先双击打开一次，再到“系统设置 → 隐私与安全性”底部点击“仍要打开”并确认（右键“打开”在 macOS 15 起不再能放行）；macOS 14：在 Finder 中右键 App，选择“打开”。
5. 打开 QuarkFS，扫码登录夸克。Infuse 连接会自动启动；使用 Finder 时，待运行条件通过后点击“挂载 Quark”。
6. 在 Infuse 中添加 WebDAV：服务器 `127.0.0.1`，端口 `8686`，路径 `/`，用户名 `quarkfs`，密码在 QuarkFS 中点“复制连接信息”获取。也可以只使用 Finder 中的 `~/Quark`。

### 从源码构建

源码构建需要：

- macOS 14 或更高版本；
- Xcode Command Line Tools（提供 Swift 6 工具链）；
- Go 1.25 或更高版本（只在构建内置引擎时需要）；
- macFUSE（要使用 Finder/macFUSE 挂载时需要；没有它仍可构建和运行 WebDAV 读取路径）。

在 Finder 中按顺序双击：

1. `Scripts/01 构建引擎.command`：下载已锁定并校验的 rclone 源码，构建Apple Silicon 引擎；
2. `Scripts/02 打包应用.command`：运行核心冒烟测试，编译 Apple Silicon 版本，签名并生成 `.build/QuarkFS.app`；
3. `Scripts/03 生成发布包.command`：生成Apple Silicon ZIP 和 SHA-256 校验文件。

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

在连接区域可以点击“复制连接信息”和“打开 Infuse”。复制的内容包含用户名和密码；密码只保存在仅当前用户可读的 `~/Library/Application Support/com.holmes.QuarkFS/WebDAV-Credentials.json`，以环境变量传给引擎，不出现在进程参数中。端口被占用时，输入 1024–65535 之间的新端口并点击“应用端口”，随后同步修改 Infuse 的连接设置；已被其他程序占用的端口会直接拒绝，不会先停止正在使用的连接。点击“停止”仅关闭 Infuse 连接，不影响 Finder 挂载。重新打开窗口会保留本次运行中的停止状态；重新启动 App 后会自动连接。

如果 Infuse 看不到目录，先回到 QuarkFS 确认“Infuse 本机连接”显示“已就绪”，再点“重新启动”；不要把 `~/Quark` 当作 Infuse 的网络地址。

### 大文件读取与限制

QuarkFS 使用自己的应用标识。服务方按账号及此客户端允许的范围提供文件；旧版能打开的部分大文件，升级后可能无法通过 QuarkFS 打开。

若夸克拒绝读取（代码 23018），连接区域、菜单栏与运行记录会显示原因和文件名。请在夸克官方应用确认可用的读取方式。如果提示登录过期，则应在“组件与账号”中退出后重新扫码。

### 挂载失败处理

1.1.1 起，挂载失败会结合本次引擎输出与新增日志说明原因。遇到 macFUSE “Resource busy / 错误 16”时，只有确认本次引擎已退出、目标位置没有挂载，才会等待片刻自动重试一次；仍失败时会保留明确提示。若引擎已退出但 Quark 挂载仍在，会显示需要处理，请关闭使用磁盘的窗口或播放器，再点“卸载 Quark”后重新挂载。卸载会等待系统确认挂载消失且本次引擎退出；无法读取系统挂载状态时，暂停挂载、清理缓存和退出。应用不会强制卸载其他磁盘，也不会删除挂载目录中的文件。

1.1.1 还会在初始化连接之前阻止第二个 QuarkFS 实例，重复打开只激活已运行的应用。macFUSE 资源忙碌也可能来自系统暂时状态；若重新检查与重试后仍失败，可在关闭应用后重启 Mac。

## 缓存与安全边界

QuarkFS 的只读挂载与 WebDAV 都会拒绝写入网盘，两条读取路径使用独立的缓存目录。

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
└── Runtime
    └── rclone.conf
```

零残留模式下，WebDAV 文件关闭约一分钟后清理缓存，不受自动清理开关影响。停止、重启、退出登录或退出应用时，QuarkFS 会清空该 WebDAV 缓存。异常退出后，再次打开 QuarkFS 时会根据上次的进程记录恢复清理。如果清理失败，QuarkFS 会显示并记录错误，在下次启动 WebDAV 时重试。

平衡和高性能模式在 WebDAV 停止后保留缓存。开启自动清理时，缓存按设置的等待时间过期，退出应用时清空磁盘缓存。关闭自动清理时，有效期为 24 小时。

运行期配置保存在仅当前用户可访问的目录中，正常退出后删除，异常退出后在下次启动时删除。缓存清理器会拒绝根目录或中间目录上的符号链接，避免越界删除。挂载磁盘仍在使用、无法卸载时，App 会取消退出并保留连接。扫码期间使用独立的内存 Cookie 存储，完成网盘会话校验后才保存到 macOS 钥匙串。引擎日志只记录 NOTICE 及以上级别，每个日志超过 10 MB 时轮换并只保留一个备份。日志可能包含网络错误和文件路径，请在提交 Issue 前自行检查并脱敏。

更新检查仅访问 `api.github.com` 上 `007xf/QuarkFS` 仓库的公开发行信息：在“自动检查更新”开启时（默认开启），启动后和运行期间每 24 小时最多自动检查一次；因设备离线失败的自动检查会在 1 小时后重试，最多 3 次，之后等待 24 小时（手动检查、成功、被限流或非离线失败会重新计时 24 小时）；也可随时手动点击“检查更新”或菜单中的“检查更新…”。请求使用临时会话，禁用 Cookie、缓存、凭据存储和重定向，除 `User-Agent` 中的当前 QuarkFS 版本号外不发送任何账号、文件名或设备标识（与任何网络请求一样，GitHub 会看到请求的 IP 地址）。QuarkFS 绝不自动下载或安装更新，点击“查看发行页面”仅在默认浏览器中打开经校验的 `https://github.com/007xf/QuarkFS` 页面。如不需要自动检查，可在主窗口“版本与更新”卡片中关闭“自动检查更新”。

钥匙串第一次询问时，请输入 Mac 登录密码并选择“始终允许”。应用会在同一次运行中复用已转换的凭据，挂载、卸载、重新挂载不会重复读取钥匙串。ad-hoc 签名的开发包在升级后可能被 macOS 视为新应用并再次询问一次。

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
- `Scripts/04 检查应用行为.command`：使用本机测试服务验证启动、停止、端口切换、清理缓存、退出登录和 App 退出；不使用真实账号。
- `Scripts/06 检查单实例.command`：用独立进程验证同时启动保护、崩溃后的锁恢复、正常释放与符号链接拒绝。
- `zsh Tests/QuarkFSCoreTests/ScriptChecks.zsh`：在临时目录中检查测试脚本只链接当前源码、发布脚本拒绝缺少 cmount 的引擎、安装脚本的校验提示与中断恢复，以及 Gatekeeper 说明；不会运行安装脚本本身。
- 构建引擎后可运行 `python3 Tests/QuarkFSCoreTests/EngineIntegration.py .build/engine/rclone --mount`，使用临时文件检查运行配置解析、WebDAV 认证、分段读取、只读保护、日志参数及 macFUSE 挂载。
- 已安装并允许 macFUSE 的 Mac 可额外运行 `QUARKFS_TEST_REAL_ENGINE_PATH="$PWD/.build/engine/rclone" QUARKFS_TEST_BUSY_FIRST=1 "Scripts/04 检查应用行为.command"`：通过 AppModel 使用真实引擎挂载临时本地文件，检查读取、卸载、重新挂载、重复点击互斥与一次性 EBUSY 重试，并连续验证六次快速失败的错误捕获；不读取真实夸克账号。测试仅挂载本次创建的临时目录，失败时先尝试正常退出。
- GitHub CI 同时执行无账号回归检查并编译 Apple Silicon 版本。

更新内容见 [05 更新记录.md](05%20更新记录.md)。

## 已知限制

- 大文件可能被夸克拒绝；QuarkFS 提示原因，不更换身份反复请求。详见[大文件读取与限制](#大文件读取与限制)。
- Quark Drive 后端依赖夸克网页端接口和完整浏览器 Cookie；接口、风控或账号策略变化可能导致重新登录或暂时不可用。
- 上游 Quark 后端仍处于 Draft PR 讨论阶段，因此版本被固定；更新前应重新阅读上游许可证和变更。
- macFUSE 的系统扩展审批由 macOS 控制。QuarkFS 无法替用户批准扩展，也不能替代 Apple 的 Developer ID 签名和公证。
- 快捷键是 App 内菜单快捷键，不注册全局事件监听；只有 QuarkFS 处于前台/激活状态时生效，因此不会抢占其他 App 的全局快捷键。

## 许可证

原创代码采用 MIT。发布包中的 rclone 引擎是独立组件，版权归 rclone 的作者所有，采用 rclone 自己的 MIT 许可证；重新分发时请保留其版权声明和许可声明。详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
