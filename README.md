# QuarkFS for macOS

English | [简体中文](README.zh-CN.md)

Browse Quark Drive in Finder or play files through a local WebDAV connection. QuarkFS is an unofficial menu-bar app for **Apple Silicon Macs running macOS 14 or later**. The Finder disk and WebDAV are **read-only**, and QuarkFS never deletes, moves or renames cloud files. An optional switch, off by default, lets a player on this Mac save Quark shares to your drive and create folders.

[Download 2.1.1 for Apple Silicon](https://github.com/007xf/QuarkFS/releases/tag/v2.1.1) · [Installation](#quick-start) · [Infuse](#infuse-setup) · [Flayer](#flayer) · [Saving shares](#saving-shares-from-a-player) · [Troubleshooting](#troubleshooting)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/window-dark.png">
  <img alt="QuarkFS 2.1.1 showing the Finder disk mounted at /Users/you/Quark and the local WebDAV service ready on 127.0.0.1:8686" src="docs/images/window-light.png" width="826">
</picture>

_Connection overview, rendered from the native window with sample data. The interface is in Simplified Chinese; the labels below match the app._

## What's new in 2.1.1 (build 1)

> If you encounter a bug, please revert to [version 2.1.0](https://github.com/007xf/QuarkFS/releases/tag/v2.1.0).

- **A login that Quark renews is kept.** QuarkFS used to drop the renewed parts and went back to the login of the last sign-in at the next start. They are now merged into the existing Keychain item. Connections are not restarted for this. If saving fails, QuarkFS says so and keeps the old login.
- **When to scan the QR code again.** The sidebar and the menu bar say so when Quark refuses the login. QuarkFS also suggests it when reads stay below 200 KB/s. That hint looks at the speed only, so a slow network can cause it too.
- **Scan again without signing out.** Use `重新扫码` under `组件与账号`.
- **Not tried with a real account.** This was tested offline with a simulated Quark service and local files. It may not solve every case of slow reading.

Version 2.1.0 added [saving shares from a player](#saving-shares-from-a-player), which is off by default. For the changes of each version see [05 更新记录.md](05%20更新记录.md) (Chinese).

Use only files you are authorised to read. QuarkFS reports provider limits, including size restrictions. A healthy local connection does not mean the provider will allow every file. See [large files](#large-files).

> **Security notice:** versions 1.0.0 to 1.1.2 served the local WebDAV without authentication. Upgrade to 1.1.3 or later. See [GHSA-vv59-62m4-xmr6](https://github.com/007xf/QuarkFS/security/advisories/GHSA-vv59-62m4-xmr6).

## Quick start

### Use the release package

1. From [v2.1.1](https://github.com/007xf/QuarkFS/releases/tag/v2.1.1), download `QuarkFS-2.1.1-macOS-arm64.zip` and its `.sha256` file into the same folder. Run `shasum -a 256 -c QuarkFS-2.1.0-macOS-arm64.zip.sha256` there before installing. Stop if the checksum does not match.
2. Upgrading? Stop playback, unmount in QuarkFS, then **quit** the app. Unzip and move `QuarkFS.app` into Applications, replacing the old copy. Keep backups zipped so Spotlight finds only one app.
3. The app is **ad-hoc signed, not Developer ID signed or notarized**. If you trust and have verified the release but Gatekeeper blocks it, try opening once. On macOS 15 or later, use System Settings → Privacy & Security → **Open Anyway** if offered. On macOS 14, Control-click the app in Finder and choose Open.
4. Open `连接概览` → `扫码登录` and confirm in the Quark app on your phone. For other login options, see `组件与账号`. Login information is stored in the macOS Keychain. Do not share your login Cookie or copied connection details.
5. Pick either or both paths below. QuarkFS must remain running.

| To use | What to do |
| --- | --- |
| Finder or a local-file player | Install [macFUSE](https://macfuse.github.io/) and follow the macOS extension approval and restart prompts. Recheck `组件与账号`, then choose `连接概览` → `挂载 Quark` → `在 Finder 中打开`. The default folder is `~/Quark`. To change it, unmount, expand `挂载设置` and select an empty folder or enter one and click `应用`. |
| Infuse, Flayer or a WebDAV player on the same Mac | **No macFUSE required.** WebDAV starts after login. Wait for `Infuse 本机连接` → `已就绪`. If stopped, click `启动连接`. Stopping this service does not unmount the Finder disk. |

Both paths use the bundled rclone engine. WebDAV listens only on the Mac's loopback address, requires authentication and is not a LAN share. After a crash QuarkFS checks its private process record before stopping a leftover bridge at the next launch. [Architecture and verification](docs/architecture.md)

### Menu bar and keyboard

The monochrome menu-bar icon indicates mount state and read problems by shape. The menu also shows the separate WebDAV status. From the window, use `自定义快捷键` to record new combinations (Esc cancels, Delete clears). Shortcuts apply only when QuarkFS is active: `⌥⌘O` show window, `⌥⌘E` mount/unmount, `⌥⌘F` open Finder, `⌥⌘R` recheck, `⌥⌘K` clear cache.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-dark.png">
  <img alt="Magnified glyph illustrations for idle, working, mounted and attention states" src="docs/images/menubar-light.png" width="660">
</picture>

### Build from source

Requirements:

- macOS 14 or later;
- Xcode Command Line Tools (for the Swift 6 toolchain);
- Go 1.25 or later (only to build the bundled engine);
- macFUSE (only for the Finder mount; the WebDAV path builds and runs without it).

Double-click these in Finder, in order, or run them in a terminal:

1. `Scripts/01 构建引擎.command` downloads the pinned, checksum-verified rclone source and builds the Apple Silicon engine.
2. `Scripts/02 打包应用.command` runs the core smoke tests, compiles the app, signs it and produces `.build/QuarkFS.app`.
3. `Scripts/03 生成发布包.command` produces `QuarkFS-macOS-arm64.zip` and its SHA-256 file. Published builds add the version to the archive name and regenerate its checksum.

To install or upgrade on your own Mac, run `Scripts/05 安全安装升级.command`. It checks that the app has quit, verifies the new package, saves the old version as a ZIP that is compared after extraction, and then replaces `/Applications/QuarkFS.app`. Do not keep an unpacked old copy such as `QuarkFS 1.x.app` in Documents, Downloads or a backup folder, because Spotlight will index it as a second launch target. The ZIPs in `01 升级备份` at the project root can be used to roll back. They survive build cleaning and are not committed to Git. Your account and settings stay where they were.

Only Apple Silicon is supported. Intel builds are no longer produced.

## Infuse setup

Once QuarkFS is running and logged in, the read-only WebDAV starts automatically. Fill in Infuse as follows:

| Field | Value |
| --- | --- |
| Type | WebDAV |
| Address | `127.0.0.1` |
| Port | `8686` |
| Path | `/` |
| HTTPS | Off |
| User name / password | `quarkfs` / from "Copy connection info" (generated at random on first launch on each Mac, and unchanged afterwards) |

The connection area has "Copy connection info" and "Open Infuse" buttons. The copied text contains the user name and the password. The password is stored only in `~/Library/Application Support/com.holmes.QuarkFS/WebDAV-Credentials.json`, readable by the current user only. It is passed to the engine through environment variables, so it does not appear in the process arguments.

If the port is taken, open "Connection settings" (连接设置), enter another port between 1024 and 65535, click "Apply port" (应用端口), and change the port in Infuse to match. A port already used by another program is refused before the running connection is touched. "Stop" (停止) closes only the Infuse connection and leaves the Finder mount alone. Reopening the window keeps the stopped state for the current run. The connection starts again the next time the app launches.

If Infuse shows no folders, check that "Infuse local connection" in QuarkFS says "Ready", then expand 连接设置 and click "Restart" (重新启动). Do not enter `~/Quark` as a network address in Infuse.

## Flayer

In a Flayer version with the dedicated QuarkFS source, first sign in to QuarkFS on the same Mac and wait for `Infuse 本机连接` → `已就绪`. In Flayer open **File → NAS & Media Library…** (`文件 → NAS 与媒体库…`, ⇧⌘N), then `网盘 → 夸克网盘（QuarkFS）`. The source discovers the local port and credentials; you do not enter your Quark account password or install macFUSE. Retry in Flayer after changing the port or restarting WebDAV. If that source is absent, use a compatible player's authenticated WebDAV option as described above.

## Saving shares from a player

Off by default, and it needs a player that supports it. Flayer 0.7.2 and earlier do not.

1. Sign in to QuarkFS, then turn on `允许本机播放器把夸克分享存到我的网盘` in the `播放器转存` card under `组件与账号`. macOS may ask whether QuarkFS may read the Keychain.
2. Choose the share and the folder in the player and confirm there. The player shows the confirmation; QuarkFS does not ask again.
3. The player shows the result. `运行记录` lists finished saves and saves with an unknown result, not refused ones. After a save, the local WebDAV reads its folders again. In the Finder disk, or in WebDAV while something is playing, a new file can take up to 30 minutes to appear.

Before you use it:

- **Other programs can use it too.** While the switch is on, any program running as you on this Mac can list folders, create folders and save shares through this entry, and it may not ask you first. Turn the switch off when you do not need it.
- **Shares are saved whole.** You cannot save part of a share. At most 6 saves per minute are allowed.
- **Quark does not document these interfaces.** It can change or refuse them at any time, and may restrict an account. Save only content you are entitled to use.
- **What was tested.** On macOS 27.3 with one real Quark account: creating a folder, saving two public shares with one small file each, being refused when saving the same share again because the folder already had a file of that name, and being unable to save with the switch off. Not tried: large shares, shares with several files or a passcode, whether the local WebDAV shows and plays a saved file, a full drive, and use after a new sign-in. macOS 14 was not tested at all. Other behaviour was only tested offline with made-up data and local files.

## Troubleshooting

- **Connection problems:** click `重新检查` and inspect `组件与账号`. Expand `连接设置` under WebDAV for port changes and restart controls. Try `运行记录` to search recent errors. Redact personal paths, filenames and secrets before sharing logs.
- **Cache controls disabled:** stop playback, unmount the Finder disk, and wait for current operations to finish. `空间与缓存` shows disk usage and options. Clearing the cache interrupts a running WebDAV connection briefly.
- **Updates:** `版本与更新` shows the latest check and the switch for automatic checks. Use `查看发行页面` to open GitHub; QuarkFS does not download or install updates itself.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/update-dark.png">
  <img alt="Example update notice from 2.0.0 to 2.0.1, including plain-text notes and the link to the release" src="docs/images/update-light.png" width="680">
</picture>

### Large files

In 2.0.1, file requests use the Quark desktop user agent from 1.2.2. QR login still identifies as QuarkFS. Quark determines which files your account can read.

Direct reads and Finder mounts in No residue mode request a size-limited link once. If Quark still returns code 23018, the connection area, menu bar and activity log show its name and the reason. Check the official Quark app for supported ways to open it. If the error says your login has expired, choose `重新扫码` (scan again) under `组件与账号`.

### Mount failures

Since 1.1.1, a failed mount is explained from the engine's output and the new log lines. On a macFUSE "Resource busy / error 16", QuarkFS retries once after a short wait, and only when it has confirmed that the engine has exited and nothing is mounted at the target. If that fails as well, the message stays on screen. If the engine has exited but the Quark mount is still present, the app says that action is needed: close the windows or players using the disk, click "Unmount Quark" (卸载 Quark), then mount again. Unmounting waits until the system confirms the mount is gone and the engine has exited. While the mount state cannot be read, mounting, cache cleaning and quitting are paused. The app never force-unmounts other disks and never deletes files in the mount folder.

Since 1.1.1, a second QuarkFS instance is blocked before any connection is set up; opening the app again only activates the running one. A macFUSE "resource busy" error can also be a temporary system state. If it persists after re-checking and retrying, quit the app and restart the Mac.

## Cache and security boundaries

Both the mount and the WebDAV server are read-only and refuse writes to the drive. They use separate cache folders.

The only part that can write to the drive is [saving shares from a player](#saving-shares-from-a-player), which is off by default and can only create folders and save shares. While it is on, QuarkFS accepts requests on a local socket that only the current user can access (`Runtime/save.sock`); no network port is opened. Your sign-in is read from the Keychain and kept in the memory of QuarkFS. Turning the switch off stops new requests; a save that was already sent is followed to its end. For a save, QuarkFS sends Quark the share ID, the passcode, the IDs of the items in the share and the ID of the target folder; to create a folder, its name and the ID of its parent folder. Both go with your Cookie and the Quark desktop user agent.

| Policy | Finder mount | WebDAV |
| --- | --- | --- |
| No residue (default) | No video data written to disk. 256 MiB of memory read-ahead per open file. | About 2 GiB of short-lived disk cache and a 16 MiB memory buffer per open file. |
| Balanced | About 5 GiB of disk cache, a 16 MiB memory buffer per open file, and 256 MiB of disk read-ahead. | About 5 GiB of disk cache and a 16 MiB memory buffer per open file. |
| High performance | About 20 GiB of disk cache, a 16 MiB memory buffer per open file, and 512 MiB of disk read-ahead. | About 20 GiB of disk cache and a 16 MiB memory buffer per open file. |

All three WebDAV policies cache the ranges the player asks for without adding disk read-ahead. The cache size limits apply to each service separately. A file being read can exceed the soft limit. Changing the cache policy restarts a running WebDAV service with the new settings. Choosing No residue while WebDAV is stopped clears its cache.

```text
~/Library/Application Support/com.holmes.QuarkFS
├── Cache
│   ├── Mount
│   └── Infuse
├── Runtime
│   ├── rclone.conf               # local WebDAV, while it runs
│   ├── rclone-mount.conf         # Finder disk, while it is mounted
│   ├── SaveShare-channel.json     # tells players whether saving is on
│   ├── SaveShare-credential.json  # local access token, only while it is on
│   └── save.sock                  # only while it is on
├── SaveShare-Journal.json         # prevents saving twice; entries are kept for 24 hours
├── SaveShare-Records.jsonl        # save records
└── SaveShare-Salt.json            # random number for the account and share codes
```

- Save records hold the time, operation, result, file count and size, Quark's ID of the folder, and codes for the account and the share. They hold no links, passcodes, file names or folder names. The three `SaveShare` files outside `Runtime` stay after you turn the switch off or sign out. `清除保存记录…` deletes the save records only, not the file that prevents saving twice.

- The runtime configuration is kept in a folder only the current user can access. It is deleted on a normal quit, and on the next launch after a crash.
- No residue clears WebDAV video data about a minute after the file closes, regardless of the automatic cleaning setting. QuarkFS empties that WebDAV cache on stop, restart, sign-out or quit. After a crash or forced quit, it uses the process record to recover and clean the cache the next time you open QuarkFS. If cleaning fails, QuarkFS reports and logs the error and retries the next time WebDAV starts.
- Balanced and High performance keep the WebDAV cache when the service stops. Cached files expire after the configured delay with automatic cleaning enabled, or after 24 hours with it disabled. QuarkFS also clears its disk caches on quit when automatic cleaning is enabled.
- The cache cleaner refuses symbolic links at the root or in intermediate folders, so it cannot delete outside its own directory.
- If the mounted disk is in use and cannot be unmounted, the app cancels quitting and keeps the connection.
- During QR login the cookies are held in a separate in-memory store. They are saved to the Keychain only after the drive session has been verified.
- Update checks contact only `api.github.com` for the public release information of `007xf/QuarkFS`. When "Automatic update check" (自动检查更新) is on (enabled by default), it checks at most once every 24 hours after startup and while running; an automatic check that fails because the Mac is offline is tried again an hour later, at most three times, then waits 24 hours (manual checks, successful checks, rate-limited responses, and other failures restart the 24-hour interval). You can also check on request via "Check for updates" (检查更新 / 检查更新…). Requests use an ephemeral session with cookies, cache, stored credentials and redirects disabled, and send nothing except the running app version in `User-Agent` — no account data, file names or identifiers (as with any web request, GitHub sees the request's IP address). QuarkFS never downloads or installs updates automatically; clicking "View release page" (查看发行页面) opens only the validated `https://github.com/007xf/QuarkFS` page in your default browser. Turn off automatic checks at any time on the "Version & updates" (版本与更新) page.
- Engine logs record NOTICE level and above. Each log rotates at 10 MB and keeps one backup. Logs can contain network errors and file paths, so check and redact them before attaching them to an issue.

The first time the Keychain asks, enter your Mac login password and choose "Always Allow". The app reuses the converted credential for the rest of the run, so mounting, unmounting and remounting do not read the Keychain again. Turning on saving from a player reads it once more. When Quark renews the login, QuarkFS updates the same item, and macOS may ask again. After an upgrade, macOS may treat an ad-hoc signed build as a new app and ask once more.

## Project layout

```text
Package.swift                 Swift Package entry point
Sources/QuarkFS               SwiftUI window, menu bar, shortcuts, lifecycle
Sources/QuarkFSCore           Mount plans, Keychain, cache, engine lookup
Sources/QuarkFSSmokeTests     Core smoke tests that need no account
Resources/                    App icon, Info.plist
Scripts/01 构建引擎.command   Download, verify and build rclone (arm64)
Scripts/02 打包应用.command   Test, compile and sign the app
Scripts/03 生成发布包.command Produce the ZIP and SHA-256
.github/workflows/ci.yml      Apple Silicon build check on GitHub
```

## Acknowledgements

The SwiftUI control panel, cache boundaries, Keychain wrapper, Infuse WebDAV lifecycle and packaging scripts are original code in this repository. Mounting and drive access come from a separately built rclone engine. QuarkFS is not an official project of Quark, Infuse, rclone or macFUSE.

- [rclone/rclone](https://github.com/rclone/rclone): the command-line sync tool and its VFS, FUSE and WebDAV features.
- [Quark Drive backend PR #9662](https://github.com/rclone/rclone/pull/9662): the public discussion and source of the Quark backend. The PR was still a draft when this project pinned it.
- [zly2006/rclone@47a62e1](https://github.com/zly2006/rclone/tree/47a62e1b6081b5b65664e5e8f2fa7477eba9bd6f): the exact commit this project builds. The build script also verifies the archive's SHA-256, so it never follows a moving branch.
- [Cgofuse](https://github.com/winfsp/cgofuse): the FUSE binding rclone uses on macOS, under its MIT license.
- [macFUSE](https://github.com/macfuse/macfuse): a system extension you install yourself. This project does not redistribute it and does not bypass the macOS system-extension security policy.

Component details and license links are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) (Chinese). The original code is under the [MIT License](LICENSE). Risks and responsibilities are described in the [disclaimer](04%20免责声明.md) (Chinese).

## Development checks

- `zsh Tests/QuarkFSCoreTests/RenderUpdateSnapshots.zsh --readme .build/readme-preview` renders the native window, update notice, menu glyphs and compact-layout checks using sample state. No screenshots of the desktop are taken.
- `swift run --disable-sandbox --build-system native QuarkFSSmokeTests`: large process output and timeouts, cache symbolic links, mount paths, migration of old settings, WebDAV responses and login-failure regressions.
- `Scripts/04 检查应用行为.command`: uses a local test server to check start, stop, port change, cache cleaning, logout and app quit. No real account is used.
- `Scripts/06 检查单实例.command`: uses separate processes to check the simultaneous-launch guard, lock recovery after a crash, normal release and refusal of symbolic links.
- `zsh Tests/QuarkFSCoreTests/ScriptChecks.zsh`: in a temporary folder, checks that the test scripts link only current sources, that the release script refuses an engine without `cmount`, the installer's validation messages and interrupt recovery, and the Gatekeeper instructions. It runs a copy of the installer against disposable test apps, not your installed copy.
- After building the engine, `python3 Tests/QuarkFSCoreTests/EngineIntegration.py .build/engine/rclone --mount` uses temporary files to check runtime-configuration parsing, WebDAV authentication, ranged reads, read-only protection, log options and the macFUSE mount.
- On a Mac with macFUSE installed and allowed, you can also run `QUARKFS_TEST_REAL_ENGINE_PATH="$PWD/.build/engine/rclone" QUARKFS_TEST_BUSY_FIRST=1 "Scripts/04 检查应用行为.command"`. It mounts temporary local files with the real engine through AppModel and checks reading, unmounting, remounting, repeated-click exclusion, the single EBUSY retry, and error capture across six quick failures in a row. It does not read a real Quark account, mounts only the temporary folder it created, and tries a normal exit first on failure.
- GitHub CI runs the account-free regression checks and compiles the Apple Silicon build.

Changes are listed in the [changelog](05%20更新记录.md) (Chinese).

## Known limitations

- Quark may deny access to a large file. QuarkFS reports that decision instead of changing its identity. See [Large files](#large-files).
- Saving shares from a player depends on interfaces that Quark does not document and can stop working at any time. See [Saving shares from a player](#saving-shares-from-a-player).
- The Quark Drive backend depends on Quark's web interface and a full browser Cookie. Changes to the interface, to risk control or to account policy can force a new login or make the drive unavailable for a while.
- The upstream Quark backend is still a draft PR, which is why the version is pinned. Re-read the upstream license and changes before updating it.
- Approval of the macFUSE system extension is controlled by macOS. QuarkFS cannot approve it for you, and it is not a substitute for Apple Developer ID signing and notarization.
- Shortcuts are in-app menu shortcuts. No global event monitor is registered, so they work only while QuarkFS is the active app and never take over another app's global shortcuts.

## License

The original code is under the MIT License. The rclone engine in the release package is a separate component, copyright its authors and under rclone's own MIT license. Keep its copyright and permission notice when you redistribute the package. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).