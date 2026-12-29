# Architecture and verification (2.1.1)
## File requests and connection management

The dashboard presents two independent states: Finder mount and authenticated local WebDAV. Finder and WebDAV use the same pinned upstream revision as 1.3.0 with the 1.2.2 file request headers, bounded 23018 cached link retries ([ADR 0004](decisions/0004-cached-link-requests.md)), and the 2.0.2 in-memory download-link cache, resilient transient CDN recovery, and multi-stream VFS read-ahead ([ADR 0005](decisions/0005-link-cache-and-multistream-readahead.md)). The Swift control process owns status, orchestration and cancellation; it does not proxy media bytes.

* **Finder.** A serial `MountTableProbe` moves the mount command off the main actor. Only overlapping, same-generation preflight checks can share work. The command has a 15-second cap, and the 30-second confirmation budget includes time spent waiting for a probe. Cancellation and late replies cannot update a newer operation. An incomplete mount table is unknown, not proof of an empty path. Cleanup checks ownership again and validates the pinned cache directory before removal.
* **WebDAV.** Before the listener is bound, `WebDAVReadiness` checks ownership again after 20, 30, 60 and 120 ms, then every 150 ms. These shorter delays do not send more HTTP requests. Binding has a 10-second budget; the health phase gets a separate 22 seconds. Verify ownership before and after the authenticated Depth:1 probe, accept only a successful listing of the intended root, and do not replay a rejected request.
* **Player handoff.** The existing service record is only a hint. Keep the same address, credentials, single-stream hint, PID/start checks and byte-range contract. A quicker local start is not a change in network bandwidth or provider policy.
* **Save-share entry (since 2.1.0, off by default).** With the switch on, the control process listens on the private Unix socket `Runtime/save.sock` and sends its own allow-listed requests to Quark for a local player: list folders, inspect a share, create a folder, save a share ([ADR 0006](decisions/0006-save-share-entry.md), [contract](save-share-channel.md)). It keeps `SaveShare-Salt.json`, `SaveShare-Journal.json` and `SaveShare-Records.jsonl` in the support directory. Both engines stay read-only and are not involved in a save; afterwards QuarkFS asks the WebDAV engine to read its folders again.
* **Login renewal (since 2.1.1).** The engine saves a login that Quark renews to its own configuration at once: `rclone.conf` for WebDAV, `rclone-mount.conf` for Finder. The app reads the file once a second and once more after the engine has stopped, merges what changed, and updates the existing Keychain item. Engines are not restarted ([ADR 0007](decisions/0007-keep-renewed-logins.md)).
* **Release.** The archive check validates a supplied SHA-256, extracts regular files in isolation, checks architecture, deployment target, signatures, bundled notices and version, and can exercise the known engine against local files. It is not Apple notarization.

## Dependency map: before and after
Before: SwiftUI/AppKit → MainActor AppModel → Swift core (process, cache, settings, update, credentials) → separate native filesystem engine. Finder → macFUSE → engine, or player → authenticated loopback WebDAV → engine. Only the engine reads media from the service.

After: the same process boundaries and public interfaces. Log file → background tail/classify → generation/cancellation gate → MainActor display; raw process output → concurrently drained bounded streams → complete control result or explicit error. Provider identity is checked in the Swift request and in the pinned engine build. Local DAV readiness checks the complete response for its own root collection. The player's optional single-stream hint does not authenticate a process or promise upstream throughput.

| Area | Decision and reason | Regression gate |
| --- | --- | --- |
| Native window/menu, shortcuts and update UI | Retain AppKit/SwiftUI, bundle identity and native updater contract | App behavior and release-contract checks |
| AppModel/lifecycle | Guard QR commit/cancellation, late diagnostic publication, batched activity lines and engine startup boundaries | Injected delayed read, actual subprocess/bridge lifecycle and controlled recovery |
| Command transport | Refactor bounded independent pipe drains; keep complete values for normal calls and explicit oversize failure. This is not used for media data | `--process-only`, including real process adoption/exit and exact output boundaries |
| Local WebDAV health/owner hints | Refactor precise status/namespace/root checks. Retain auth, loopback and conservative per-player concurrency | `--interop-only`, full behavior and synthetic engine HTTP |
| Cache manager/mount options | Retain sparse/hard-link accounting, distinct policies and safe path validation | `--cache-policy-only`, script checks, three-engine-profile fixture |
| Account and persisted state | Retain Keychain/settings keys, old optional records and cache paths. Keep QR login as QuarkFS and surface service refusals | Offline request identity, migration/record fixtures; never real credentials |
| Save-share entry | Swift only: one closed request list, a journal against saving twice, records without names or links | Smoke tests with a synthetic provider, `Tests/QuarkFSCoreTests/SaveShareAppChecks.swift` in the app behavior checks |
| Go engine, packages, updates | Use the 1.2.2 file profile on the pinned engine, validate ranges and resume conditionally | Engine profile checks, Mach-O + codesign, extract/verify final ZIP |

### Boundaries and ownership

```text
BEFORE                                 AFTER (same native processes)
MainActor AppModel                     MainActor AppModel
 ├─ process/data/status policy           ├─ generation check ← background diagnostics
 ├─ cache + read-only mount policy       ├─ complete text or bounded failure ← short CLI
 └─ local DAV + engine child             ├─ Keychain / settings / read-only mount policy
     └─ provider / local file            └─ authenticated loopback DAV / Finder → engine child
                                               └─ native request → file, denial or temporary error
```

The app owns the direct child lifetime and private configuration, and the engine owns transfer/VFS state. Their stable boundary is process status, narrow command text, a private on-disk config and a private backward-compatible JSON process record. Media clients speak standard HTTP/WebDAV; a record is never sufficient to trust a listener. For the read path, no new FFI, daemon, language runtime, on-disk schema migration or cross-account state store was introduced. The update checker stays limited to its configured public origin; it does not install updates. Extend the core and fixtures first, then connect the small UI-facing result to AppModel.

Swift/Foundation/AppKit/Security keep native event delivery, Keychain and process ownership in one toolchain. The pinned Go engine supplies both mature adapters without a second Swift implementation. The existing Python and zsh scripts are build/test tools, not application daemons. A speculative C/Rust buffer rewrite, separate JS service or new FFI would add safety, distribution and compatibility obligations without addressing the measured work. The hot diagnostic path uses one main-actor publication per valid batch; standard control commands cap each stream and report an error, while ordinary media transfers remain unbounded by this control budget.

## Reproduce on a Mac
Use an isolated writable checkout and test home. Do not mount the user's drive or run the install script for these checks.
1. `python3 Tests/QuarkFSCoreTests/ReleaseContractChecks.py`; `python3 Tests/QuarkFSCoreTests/EngineProfileChecks.py`.
2. `swift run --disable-sandbox --build-system native QuarkFSSmokeTests`; focused options: `--identity-only`, `--process-only`, `--interop-only`, `--cache-policy-only`.
3. `zsh "Scripts/04 检查应用行为.command"` (use `--login-only` or `--diagnostics-only` to isolate a failure; `--diagnostics-metrics` prints measured activity). Then `zsh "Scripts/06 检查单实例.command"` and `zsh Tests/QuarkFSCoreTests/ScriptChecks.zsh`.
4. `zsh "Scripts/03 生成发布包.command"` builds the pinned engine and runs the app packaging gates. Verify the ZIP's separately generated checksum, extract into a new directory and run `codesign --verify --deep --strict` plus `python3 Tests/QuarkFSCoreTests/ReleaseContractChecks.py /path/to/QuarkFS.app`. Test the packaged engine using `python3 Tests/QuarkFSCoreTests/EngineIntegration.py /path/to/QuarkFS.app/Contents/Resources/Engine/rclone` (synthetic local files).
5. Run `zsh "Scripts/04 检查应用行为.command" --mount-deadline` for the real-clock deadline case. The default behavior suite already covers mount races, path changes and the heartbeat check. The core interop tests exercise the WebDAV readiness clock and cancellation.
6. Run `python3 -I -B Tests/QuarkFSCoreTests/ReleaseArchiveChecks.py /path/to/QuarkFS-2.1.1-macOS-arm64.zip "$ZIP_SHA256" --exercise-engine "$ENGINE_SHA256"` using trusted release and engine digests. Omit the last two arguments for a static check without running the engine.
7. Benchmark cold and warm states separately. Local service timing and HTTP body size are not cloud transfer speed. An ad hoc signature is not Developer ID/notarization.
See [ADR 0001](decisions/0001-keep-native-control-and-engine.md), [ADR 0002](decisions/0002-bound-provider-media-reads.md), [ADR 0003](decisions/0003-drive-request-compatibility.md), [ADR 0004](decisions/0004-cached-link-requests.md), [ADR 0005](decisions/0005-link-cache-and-multistream-readahead.md), [ADR 0006](decisions/0006-save-share-entry.md), [ADR 0007](decisions/0007-keep-renewed-logins.md) and [engine provenance](ENGINE-PROFILE.md).
