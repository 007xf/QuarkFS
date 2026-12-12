# QuarkFS engineering guide
- Native macOS 14+ on Apple Silicon. SwiftUI/AppKit control process, QuarkFSCore for testable policy, independent pinned rclone engine. Keep the Finder mount and local WebDAV service read-only.
- Keep the bundle identifier, settings keys, Keychain service/account, mount/data paths and public update origin compatible. A provider refusal is final for that operation. Never publish real credentials, personal logs, private media, or independent scratch history.
- Use generated media and temporary accounts/settings for tests. Do not stop the installed app or change live mounts for verification. Keep short control commands separate from media streaming.
- Build with the compatibility SDK selected by the scripts. Start with the commands in [Architecture and verification](docs/architecture.md). Complete the core, lifecycle, release and archive checks. State clearly which outside services or macOS versions were not tested.
- Keep scoped commits; record any external contract or toolchain migration in an ADR before implementing it. Packaging, replacing the installed app and publishing a release are separate operations.
