# Architecture and verification (1.3.0)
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
| Account and persisted state | Retain Keychain/settings keys, old optional records and cache paths. Identify as QuarkFS, and surface service refusals | Offline request identity, migration/record fixtures; never real credentials |
| Go engine, packages, updates | Keep the pinned upstream and native identity, validate ranges and resume conditionally; verify checksums/profile/license | Engine profile checks, Mach-O + codesign, extract/verify final ZIP |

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

The app owns the direct child lifetime and private configuration, and the engine owns transfer/VFS state. Their stable boundary is process status, narrow command text, a private on-disk config and a private backward-compatible JSON process record. Clients speak standard HTTP/WebDAV; a record is never sufficient to trust a listener. No new FFI, daemon, language runtime, on-disk schema migration or cross-account state store was introduced. The update checker stays limited to its configured public origin; it does not install updates. Extend the core and fixtures first, then connect the small UI-facing result to AppModel.

Swift/Foundation/AppKit/Security keep native event delivery, Keychain and process ownership in one toolchain. The pinned Go engine supplies both mature adapters without a second Swift implementation. The existing Python and zsh scripts are build/test tools, not application daemons. A speculative C/Rust buffer rewrite, separate JS service or new FFI would add safety, distribution and compatibility obligations without addressing the measured work. The hot diagnostic path uses one main-actor publication per valid batch; standard control commands cap each stream and report an error, while ordinary media transfers remain unbounded by this control budget.

## Reproduce on a Mac
Use an isolated writable checkout and test home. Do not mount the user's drive or run the install script for these checks.
1. `python3 Tests/QuarkFSCoreTests/ReleaseContractChecks.py`; `python3 Tests/QuarkFSCoreTests/EngineProfileChecks.py`.
2. `swift run --disable-sandbox --build-system native QuarkFSSmokeTests`; focused options: `--identity-only`, `--process-only`, `--interop-only`, `--cache-policy-only`.
3. `zsh "Scripts/04 检查应用行为.command"` (use `--login-only` or `--diagnostics-only` to isolate a failure; `--diagnostics-metrics` prints measured activity). Then `zsh "Scripts/06 检查单实例.command"` and `zsh Tests/QuarkFSCoreTests/ScriptChecks.zsh`.
4. `zsh "Scripts/03 生成发布包.command"` builds the pinned engine and runs the app packaging gates. Verify the ZIP's separately generated checksum, extract into a new directory and run `codesign --verify --deep --strict` plus `python3 Tests/QuarkFSCoreTests/ReleaseContractChecks.py /path/to/QuarkFS.app`. Test the packaged engine using `python3 Tests/QuarkFSCoreTests/EngineIntegration.py /path/to/QuarkFS.app/Contents/Resources/Engine/rclone` (synthetic local files).
5. Benchmark cold and warm states separately. Local service timing and HTTP body size are not cloud transfer speed. An ad hoc signature is not Developer ID/notarization.
See [ADR 0001](decisions/0001-keep-native-control-and-engine.md), [ADR 0002](decisions/0002-bound-provider-media-reads.md) and [engine provenance](ENGINE-PROFILE.md).
