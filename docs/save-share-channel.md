# QuarkFS Save-Share Local Channel Contract

**Status:** version 1, in QuarkFS since 2.1.0, behind a switch that is off by default; the provider's answers were measured on 2026-12-22 with the requests of its web page (`pan.quark.cn`), and tried on 2026-12-23 with QuarkFS and one real account; what was not measured is listed in [ADR 0006 Section 11](decisions/0006-save-share-entry.md#11-not-verified).  
**Normative scope:** This document is normative for all wire values (frame sizes, timeouts, limits, field names, path rules, and error kinds). Policy background and rejected alternatives live in [ADR 0006](decisions/0006-save-share-entry.md). Throughout this contract and ADR 0006, **Owner decision** marks a rule decided by the owner (changeable only by the owner), and **Engineering default** marks a rule chosen by the maintainers of the implementation and reported to the owner (changeable later by an ordinary documentation change).

All paths below live under the current user's QuarkFS private support directory (`0700`):

```text
~/Library/Application Support/com.holmes.QuarkFS/
├── Runtime/                        (0700)
│   ├── SaveShare-channel.json      (0600, PrivateStateFile.publish; present while QuarkFS runs)
│   ├── SaveShare-credential.json   (0600, PrivateStateFile.publish; present ONLY when switch is on & started)
│   └── save.sock                   (0600; present ONLY when switch is on & started)
├── SaveShare-Salt.json             (0600, QuarkFS internal only; 32-byte random secret; never read by clients)
├── SaveShare-Journal.json          (0600, QuarkFS internal only; dedicated atomic writer, 1 MiB cap)
└── SaveShare-Records.jsonl         (0600, QuarkFS internal only; O_APPEND regular file, 256 KiB rotate)
```

---

## 1. Discovery and fallback states

A local player must distinguish **not installed**, **too old**, **version not supported**, **not running**, **restart required**, **disabled**, **enabled but unavailable**, and **available** without opening a socket when the entry is off, falling back to manual hand-off (copy link and open the Quark app) whenever the channel is unavailable.

### 1.1 Static bundle capability (`Info.plist`)

A QuarkFS build implementing this contract includes in `QuarkFS.app/Contents/Info.plist`:

| Key | Type | Value (version 1) |
| --- | --- | --- |
| `QuarkFSSaveShareProtocolVersions` | Array of Integer | `[1]` |

QuarkFS releases ≤ 2.0.2 omit this key.

### 1.2 Runtime channel record (`Runtime/SaveShare-channel.json`)

Published via `PrivateStateFile.publish` (`0600`, atomic temp file + `fsync` + `rename`) on QuarkFS startup (regardless of sign-in state or WebDAV state) and whenever the 「播放器转存」 switch toggles. Unlinked on clean quit.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `schemaVersion` | Integer | Yes | Always `1` for this record format. |
| `pid` | Integer (`Int32`) | Yes | PID of the running QuarkFS Swift app process (not an engine child). |
| `startSeconds` | Unsigned Integer (`UInt64`) | Yes | `proc_bsdinfo.pbi_start_tvsec` of `pid`. |
| `startMicroseconds` | Unsigned Integer (`UInt64`) | Yes | `proc_bsdinfo.pbi_start_tvusec` of `pid`. |
| `appVersion` | String | Yes | `CFBundleShortVersionString` of the running QuarkFS bundle. |
| `supportedProtocolVersions` | Array of Integer | Yes | Sorted ascending list of supported major protocol versions (`[1]`). |
| `enabled` | Boolean | Yes | `true` only when the switch is on and socket + credential are ready; `false` otherwise. |
| `unavailableReason` | String | Only when switch is on and channel is not yet ready or failed to start | Closed set: `"starting"`, `"socket_path_too_long"`, or `"start_failed"`. Present only with `enabled: false` so a starting or failed channel is never mistaken for switch-off. `enabled: false` without `unavailableReason` is never published while the switch is on. |
| `socketName` | String | Only when `enabled == true` | Fixed literal `"save.sock"` inside `Runtime/`. Omitted when `enabled == false`. |
| `credentialName` | String | Only when `enabled == true` | Fixed literal `"SaveShare-credential.json"` inside `Runtime/`. Omitted when `enabled == false`. |

Example — switch off:

```json
{
  "schemaVersion": 1,
  "pid": 48210,
  "startSeconds": 1768478400,
  "startMicroseconds": 120450,
  "appVersion": "2.1.0",
  "supportedProtocolVersions": [1],
  "enabled": false
}
```

Example — switch on, channel starting:

```json
{
  "schemaVersion": 1,
  "pid": 48210,
  "startSeconds": 1768478400,
  "startMicroseconds": 120450,
  "appVersion": "2.1.0",
  "supportedProtocolVersions": [1],
  "enabled": false,
  "unavailableReason": "starting"
}
```

Example — switch on, channel unavailable:

```json
{
  "schemaVersion": 1,
  "pid": 48210,
  "startSeconds": 1768478400,
  "startMicroseconds": 120450,
  "appVersion": "2.1.0",
  "supportedProtocolVersions": [1],
  "enabled": false,
  "unavailableReason": "socket_path_too_long"
}
```

Example — switch on, ready:

```json
{
  "schemaVersion": 1,
  "pid": 48210,
  "startSeconds": 1768478400,
  "startMicroseconds": 120450,
  "appVersion": "2.1.0",
  "supportedProtocolVersions": [1],
  "enabled": true,
  "socketName": "save.sock",
  "credentialName": "SaveShare-credential.json"
}
```

### 1.3 Client discovery procedure

QuarkFS supports copies of `QuarkFS.app` at arbitrary paths sharing one per-user instance lock (`Application.lock`). Clients must ignore unknown optional JSON fields in `SaveShare-channel.json` and evaluate states in this order:

1. **Try live runtime record first:** Open `Runtime/SaveShare-channel.json` with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and verify via `fstat`:
   - regular file (`S_IFREG`), `st_uid == geteuid()`, `st_nlink <= 1` (rejects hard links while permitting an old generation concurrently replaced by atomic `rename`, matching `PrivateStateFile.read`), `(st_mode & 0o077) == 0`, size `1...16_384` bytes.
   - **A client must reject a file with an unexpected mode and must never repair (`chmod`/`fchmod`) it.**
   - Parse JSON and verify `schemaVersion == 1`, `pid > 1`, `proc_pidinfo(pid, PROC_PIDTBSDINFO, ...)` succeeds, process is not a zombie (`SZOMB`), `pbi_start_tvsec == startSeconds`, and `pbi_start_tvusec == startMicroseconds`.
   - Resolve the running executable path via `proc_pidpath(pid, ...)` (symlinks resolved), derive its enclosing `.app` bundle path, verify `Contents/Info.plist` has `CFBundleIdentifier == "com.holmes.QuarkFS"`, and read `QuarkFSSaveShareProtocolVersions` from **that** bundle's `Contents/Info.plist`.
   - If the record is valid and live, skip to step 3.
2. **Fallback when no valid live record is present:** Use a Launch Services lookup for `com.holmes.QuarkFS` only to distinguish the non-live cases:
   - **Not installed (`not_installed`):** no `com.holmes.QuarkFS` bundle exists and no running `com.holmes.QuarkFS` process exists. Fall back to manual hand-off (hint: install QuarkFS).
   - **Not running (`not_running`):** a `com.holmes.QuarkFS` bundle exists, but no `com.holmes.QuarkFS` process is running. Check that bundle's `Contents/Info.plist` → `QuarkFSSaveShareProtocolVersions`: if absent, report **`too_old`** (hint: update QuarkFS); if present with no overlap with client-supported versions, report **`version_not_supported`**; otherwise report **`not_running`**. Do not trust leftover files in `Runtime/` and do **not** read `QuarkFS.settings.v1` (internal preference format); show a generic "open QuarkFS" hint or fall back to manual hand-off.
   - **Running without a valid live record (`too_old` / `restart_required`):** if a `com.holmes.QuarkFS` process is running, derive its enclosing `.app` bundle from `proc_pidpath` (falling back to the Launch Services bundle if unavailable) and read its `Contents/Info.plist` → `QuarkFSSaveShareProtocolVersions`. If absent → **`too_old`** (≤ 2.0.2; hint: update QuarkFS). If present with no version overlap → **`version_not_supported`**. If compatible, wait up to **3 seconds** for a valid live `SaveShare-channel.json` to appear; if none appears (for example, the bundle on disk was upgraded while an older QuarkFS process is still running), report **`restart_required`** (hint: restart QuarkFS) and fall back to manual hand-off.
3. **Check protocol overlap and enabled flag (from the verified live record):**
   - Compute `negotiatedVersion = max(supportedProtocolVersions ∩ clientSupportedVersions)`. If empty → **`version_not_supported`**.
   - If `enabled == false` and `unavailableReason == "starting"`: wait and re-read `SaveShare-channel.json` up to **3 seconds** for startup to finish; if still `"starting"` after 3 seconds, treat as **`enabled_unavailable`**.
   - If `enabled == false` and `unavailableReason` is `"socket_path_too_long"` or `"start_failed"` → **`enabled_unavailable`** (do not open socket or credential; show a hint to check QuarkFS for the channel error — never say "turn on the switch" — and fall back to manual hand-off).
   - If `enabled == false` and `unavailableReason` is absent → **`disabled`** (do not open socket or credential; show a hint to turn on 「播放器转存」 in QuarkFS and fall back to manual hand-off).
4. **Ready to connect (`available`):** Verify `socketName == "save.sock"` and `credentialName == "SaveShare-credential.json"`. Load `Runtime/SaveShare-credential.json` with the exact same private-file checks (`O_NOFOLLOW`, `S_IFREG`, `st_uid == geteuid()`, `st_nlink <= 1`, `(st_mode & 0o077) == 0`, no mode repair) and verify its `pid`/`startSeconds`/`startMicroseconds` match `SaveShare-channel.json`. Verify `lstat("Runtime/save.sock")` reports `S_IFSOCK`, `st_uid == geteuid()`, and `(st_mode & 0o077) == 0`. Connect to `Runtime/save.sock`.

**Server-authentication caveat:** A same-user process owns `Runtime/` and can forge both JSON files with QuarkFS's real PID/start time and bind its own socket. File checks therefore do not authenticate the server against a hostile same-user process. After `connect()` and before sending any byte, clients are recommended to read the socket's peer PID (`getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, ...)`) and repeat the PID, start-time, and bundle-identifier/executable-path checks against it (client-side behavior of `LOCAL_PEERPID` on connected Unix sockets is to be confirmed during implementation; this check becomes mandatory once its behavior is measured).

---

## 2. Transport, lifecycle, credential, framing, limits, and timeouts

### 2.1 Transport and start/stop sequence

- **Transport:** POSIX Unix domain stream socket (`AF_UNIX`, `SOCK_STREAM`) at `Runtime/save.sock` (`0600`, inside `0700` `Runtime/`).
- **Path-length bound:** Darwin `sockaddr_un.sun_path` holds at most 104 bytes including NUL (`103` UTF-8 bytes). If the resolved path exceeds 103 bytes, QuarkFS publishes `enabled: false` with `unavailableReason: "socket_path_too_long"` and never falls back to `/tmp` or TCP.

**Launch cleanup (runs on every launch, regardless of switch state, before publishing the first channel record):**
1. The app's single-instance lock (`Application.lock`, acquired in `QuarkFSApp.init` before `AppModel` initializes) is already held.
2. Verify `supportDirectory` and `Runtime/` are real directories (not symlinks), owned by `geteuid()`, with mode `0700`.
3. `lstat` `Runtime/save.sock`: if present and `S_IFSOCK` owned by `geteuid()`, unlink it; if present with any other file type or owner, leave it untouched (startup below fails with `start_failed` if the switch is on).
4. `lstat` `Runtime/SaveShare-credential.json`: if present and `S_IFREG`, owned by `geteuid()`, `st_nlink <= 1`, unlink it.
5. If the switch is off, publish `Runtime/SaveShare-channel.json` via `PrivateStateFile.publish` with `enabled: false` (no `unavailableReason`, `socketName`, or `credentialName`).

**Startup sequence (when switch is on — at launch after launch cleanup, or on off-to-on toggle):**
1. Publish `Runtime/SaveShare-channel.json` with `enabled: false` and `unavailableReason: "starting"` (`enabled: false` without an `unavailableReason` is never published while the switch is on).
2. Verify `supportDirectory` and `Runtime/` are real directories (not symlinks), owned by `geteuid()`, mode `0700`. If this directory check fails while the switch is on, publish `unavailableReason: "start_failed"` if the record path is writable; otherwise write no channel record and show the error in the QuarkFS window, then stop.
3. Verify `Runtime/save.sock` is absent (or if a leftover user-owned `S_IFSOCK`, unlink it); if any non-socket file exists at that path, publish `unavailableReason: "start_failed"` and stop.
4. Verify socket path ≤ 103 UTF-8 bytes (else publish `unavailableReason: "socket_path_too_long"` and stop). Create socket with `FD_CLOEXEC` and `SO_NOSIGPIPE`, `bind`, and `chmod(path, 0o600)` **before** `listen`.
5. Generate the per-launch token and publish `Runtime/SaveShare-credential.json` via `PrivateStateFile.publish`.
6. Call `listen` (and set `FD_CLOEXEC` and `SO_NOSIGPIPE` on every accepted client descriptor).
7. If any step after `bind` fails (including `chmod(path, 0o600)` in step 4, credential publish in step 5, or `listen` in step 6), unlink `Runtime/save.sock` and `Runtime/SaveShare-credential.json`, discard the in-memory token, publish `enabled: false` with `unavailableReason: "start_failed"`, and stop.
8. Publish `Runtime/SaveShare-channel.json` via `PrivateStateFile.publish` with `enabled: true`, `socketName: "save.sock"`, and `credentialName: "SaveShare-credential.json"`.

**Stop sequence (switch turned off, or clean quit):**
1. Publish `Runtime/SaveShare-channel.json` with `enabled: false` (omitting `socketName`, `credentialName`, and `unavailableReason`), or unlink it on clean app quit.
2. Stop accepting new connections and close idle connections ("idle" means **no frame started**; a connection with a started frame at switch-off is answered `entry_disabled` once the frame completes, or closed after the `5 s` frame-in-progress timeout).
3. Unlink `Runtime/save.sock` and `Runtime/SaveShare-credential.json`, and discard the in-memory token.

### 2.2 Per-launch credential (`Runtime/SaveShare-credential.json`)

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `schemaVersion` | Integer | Yes | Always `1`. |
| `pid` | Integer (`Int32`) | Yes | Must match `SaveShare-channel.json`. |
| `startSeconds` | Unsigned Integer (`UInt64`) | Yes | Must match `SaveShare-channel.json`. |
| `startMicroseconds` | Unsigned Integer (`UInt64`) | Yes | Must match `SaveShare-channel.json`. |
| `token` | String | Yes | 43-character URL-safe Base64 string (`[A-Za-z0-9_-]`, no padding) from 32 random bytes (`SecRandomCopyBytes`). |

- Generated fresh on every launch when enabled and on every off-to-on toggle; never reuses `WebDAV-Credentials.json`.
- Clients read `SaveShare-credential.json` on demand, never persist `token` to disk/preferences/Keychain/logs, and compare/re-read on `unauthorized`.
- QuarkFS compares `token` in constant time on every request.

### 2.3 Peer check and trust boundary

- On every `accept`, QuarkFS calls `getpeereid(clientFD, &uid, &gid)` (or `getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERCRED, ...)`). If the check fails or `uid != geteuid()`, QuarkFS closes the descriptor immediately without reading or writing any bytes.
- Because QuarkFS is ad-hoc signed and unsandboxed, `getpeereid` proves only same-UID execution, not caller identity or UI confirmation (see [ADR 0006 Section 4](decisions/0006-save-share-entry.md#4-local-channel-and-residual-risk)). Client-side `LOCAL_PEERPID` verification (Section 1.3) is to be confirmed during implementation.

### 2.4 Framing and connection lifecycle

Every message on the stream socket is one length-prefixed frame:

```text
+-----------------------------------+-----------------------------------+
| payload_length (4 bytes, uint32   | UTF-8 JSON payload                |
| big-endian, network byte order)   | (exact payload_length bytes)      |
+-----------------------------------+-----------------------------------+
```

- **Sequential per connection:** A reusable connection for read-only calls processes one request-then-response at a time (no pipelining).
- **Bad frame length:** If `payload_length == 0` or `payload_length > 65_536`, QuarkFS writes an `invalid_request` error frame (`requestId: ""`) when writable and closes the connection.
- **Connection limit:** Open connections are counted from `accept` before reading `token`. A fifth connection receives a `busy` error frame (`requestId: ""`) before QuarkFS closes it.
- **Half-close before closing (robustness recommendation):** On answer-then-close paths (bad frame length, connection over limit), QuarkFS should call `shutdown(fd, SHUT_WR)` and briefly drain before `close(fd)` so the peer does not lose the error frame to a reset.
- **Frame vs. idle timeouts:** Once the first byte of a frame is read, the entire frame must arrive within **5 s** (else close). An idle connection (no frame started and no request executing) closes after **60 s**. QuarkFS **never** closes a connection while a request on it is executing. Writing a response frame has a **10 s** total write timeout.
- **Fresh connection per write & pre-dispatch boundary:** A client **must** open a fresh connection for every write (`create_folder`, `save_share`). A failed `connect()`, or an I/O error occurring **before the last byte** of the write request frame was accepted by `write()`, is a **definitive pre-dispatch failure** (not `outcome_unknown`). Once the last byte of the write frame has been accepted by `write()`, any subsequent disconnect, reset, or read timeout before a complete response frame arrives **must** be treated as `outcome_unknown` and never auto-retried.
- If a response frame header declares length `0` or `> 2_097_152`, the client closes the connection (treating an active write as `outcome_unknown`).
- An error frame with an empty `requestId` and kind `busy` or `invalid_request` is a definitive pre-dispatch ("not dispatched") answer and is handled as that error kind; every other complete response to a written write request that is not valid UTF-8 JSON, is not a well-formed envelope, or carries a missing or different `requestId` must be treated by the client as `outcome_unknown`, and any client-side verification check that fails on an `ok: true` write result must be shown to the user as unconfirmed, never as "not saved", and must never be retried automatically.

### 2.5 Limits, concurrency, and timeouts

| Parameter | Limit |
| --- | --- |
| Max request frame size | `65_536` bytes (64 KiB) |
| Max response frame size | `2_097_152` bytes (2 MiB) |
| Max upstream provider HTTP body (inside QuarkFS) | `4_194_304` bytes (4 MiB) per HTTP response |
| Max concurrent open connections | `4` (5th answered `busy` before close) |
| Max concurrent read-only ops (`status`, `list_folders`, `inspect_share`) | `2` (3rd answered `busy` immediately, never queued; a running write does **not** occupy a read slot; `refresh_cache` occupies neither a read slot nor the write slot) |
| Max concurrent write ops (`create_folder`, `save_share`) | `1` (2nd answered `busy` immediately, never queued; deduplicated replays bypass this slot) |
| Read-side rate limit *(Engineering default)* | `30` provider-backed requests per `60 s` across the channel (`rate_limited`); every request that makes at least one provider call counts once, including write requests (for their pre-dispatch reads). This limit counts QuarkFS requests, not wire attempts (measured on macOS 27.3 over cleartext HTTP/1.1 on loopback: when a connection closes without an answer, `URLSession` sent a `GET` up to three times for one task, and a `POST` only once in every case tried). `status` serves from an in-memory cache up to `5 s` old (invalidated on sign-out, credential change, or completed write); a cached `status` response does not count. |
| Write rate limit: `save_share` | `6` dispatches per `60 s` (owner decision) |
| Write rate limit: `create_folder` *(Engineering default)* | `12` dispatches per `60 s` |
| Local refresh rate limit: `refresh_cache` *(Engineering default)* | `10` per `60 s` (`rate_limited` with `retryAfterSeconds`), separate from the read-side cap and write caps; occupies neither a read slot nor the write slot because it completes locally. The `SIGHUP` QuarkFS sends by itself after `save_share` or `create_folder` is never limited and does not count. |
| Frame-in-progress read timeout | `5 s` from first byte of frame |
| Idle connection timeout (no frame started / no request active) | `60 s` |
| Response frame write timeout | `10 s` total |
| Server op timeout: `refresh_cache` *(Engineering default)* | `5 s` (for the client's read timeout; QuarkFS runs no timer, because the operation only sends one local signal and never waits) |
| Server op timeout: `status` | `15 s` |
| Server op timeout: `list_folders` | `20 s` |
| Server op timeout: `inspect_share` | `30 s` |
| Server op timeout: `create_folder` | `20 s` total — fixed non-carrying phases: `10 s` pre-dispatch + `10 s` POST & visibility poll |
| Server op timeout: `save_share` *(Engineering default)* | `150 s` total — fixed non-carrying phases: `30 s` pre-dispatch + `90 s` POST & task polling + `30 s` post-save listing & refresh |
| Recommended client read timeout | Server op timeout + `10 s` (`160 s` for `save_share`) |

**Fixed-phase timeout outcomes (unused time never carries over between phases):**

| Operation and phase that expired | Wire response |
| --- | --- |
| Read ops (`status`, `list_folders`, `inspect_share`) | `unknown_cause` (`reason: "timeout"`) |
| `create_folder` — Phase 1 (pre-dispatch, `10 s`) | `unknown_cause` (`reason: "timeout"`) |
| `create_folder` — Phase 2 (POST or visibility poll, `10 s`) | If POST did not return a valid `folderId`: `outcome_unknown` (`reason: "task_timeout"`). If POST returned a valid `folderId` and the visibility poll expired: `ok: true`, `created: true`, `dirCacheRefreshed: false`. |
| `save_share` — Phase 1 (pre-dispatch, `30 s`) | `unknown_cause` (`reason: "timeout"`) |
| `save_share` — Phase 2 (POST + task polling, `90 s`) | `outcome_unknown` (`reason: "task_timeout"`) |
| `save_share` — Phase 3 (post-save listing, `30 s`) | On expiry or any post-completion listing failure (Section 4.5): `ok: true` with `listing: "unavailable"` (or `"truncated"` if some returned IDs were already resolved); the success record is written and WebDAV `SIGHUP` is still sent |

---

## 3. Version negotiation, processing order, envelopes, and disable semantics

### 3.1 Version negotiation

1. Before connecting, the client picks `max(supportedProtocolVersions ∩ clientSupportedVersions)` (`1` in version 1).
2. Every request envelope carries `"protocolVersion": 1`.
3. An unsupported `protocolVersion` receives `ok: false`, `error.kind: "version_not_supported"`, and `error.supportedProtocolVersions: [1]`.
4. Within major version `1`, optional response fields may be added; clients must ignore unknown fields. Breaking changes increment `protocolVersion`.

### 3.2 Definition of dispatch and canonical request processing order

**Definition of dispatch (normative everywhere in ADR 0006 and this contract):**
- **Dispatch** is the moment QuarkFS hands the write request to the HTTP stack (the `URLSession` task for `POST .../share/sharepage/save` or `POST /1/clouddrive/file` is resumed). Dispatch occurs only after step 11 persistence succeeds. `POST .../share/sharepage/token` is a read-only call and is **never** a dispatch.
- **Before dispatch** (including any failure inside step 11): nothing was sent. QuarkFS returns the pre-dispatch error kind (a step-11 persistence failure returns `unknown_cause`), leaves no journal entry or record line claiming dispatch (cleaning up per step 11), leaves `idempotencyKey` reusable, and consumes no write rate-limit slot.
- **After dispatch (until confirmed completion):** every result other than confirmed success is `outcome_unknown` — including connection failure, TLS failure, refused redirect, timeout, `401`/`31001`, `429`, `5xx`, or exhausted/refused task polling, even when no byte may have left the machine. The write POST is never retried, and QuarkFS leaves the HTTP stack no copy of it that could be sent again: the body is a stream that is given out once, the connection is new, and a redirect, a challenge or an interim `104` answer ends the exchange (measured on macOS 27.3 on loopback: after `104` with a resumable-upload draft version, `URLSession` answered each broken connection with another `POST` without the body, and without end; when the connection breaks right after the `104`, one such request without a body can still leave before the exchange has ended). Read-only task polls follow the bounded rule in Section 4.5, and a post-dispatch `401` does not mark the user signed out. Once a `save_share` poll returns `data.status == 2` with a valid envelope (or `create_folder` returns a valid `folderId`), the write is confirmed and this `outcome_unknown` rule no longer applies: any subsequent listing failure returns `ok: true` per Section 4.5 (or Section 4.4).

QuarkFS evaluates every request strictly in this order (`refresh_cache` runs steps 1–5, then checks its own `10` per `60 s` rate limit, then sends `SIGHUP` if the WebDAV engine child is ready; steps 6–12 do not apply to it):

1. Frame length & UTF-8 JSON parse (`invalid_request`).
2. `protocolVersion` check (`version_not_supported`).
3. Entry switch state (`entry_disabled`).
4. Constant-time `token` check (`unauthorized` — never discloses account state).
5. `op` and parameter syntax validation (`invalid_request`, with fixed `field` name).
6. **Writes only — idempotency lookup (Section 6):** look up `(op, idempotencyKey)` locally (in-memory table and persisted journal; `expectedAccountId` is inside the HMAC fingerprint, so no provider or active-account call is needed here): replay stored result (`deduplicated: true`) or `outcome_unknown` even while another write is running (consuming no slot); return `busy` if the same key is in progress (the original write may already have been dispatched); return `invalid_request` (`field: "idempotencyKey"`) on fingerprint conflict.
7. **Concurrency slot:** write slot for writes (else `busy`), read slot for reads (else `busy`).
8. **Sign-in, account snapshot, and channel read-rate check:** verify Keychain/plaintext availability (Section 4.1; if credential exists in Keychain but plaintext was not loaded, `list_folders`/`inspect_share`/`create_folder`/`save_share` return `unknown_cause` with `reason: "credential_unavailable"` without triggering a Keychain read), snapshot the active cookie generation and `accountId` (`not_signed_in` or `account_mismatch`; for `status`, missing Keychain or `401`/`31001` returns `ok: true`, `signedIn: false`; if earlier provider answers have deleted every loaded cookie, each operation answers in the same way as signed out, without a provider call). Check the channel-wide read-side rate cap immediately before the request's first provider call (Section 2.5, **Engineering default**: every request making at least one provider call counts once, including write requests for their pre-dispatch reads; zero-network responses such as cached `status`, missing Keychain, or `credential_unavailable` do not count; excess returns `rate_limited`).
9. **Pre-dispatch checks** (Section 4.4 / 4.5: share token/detail, item count, authoritative destination path resolution, collision / existing-name check, lower-bound space check). For `create_folder`, if exactly one folder and no non-folder entry matches (Section 4.4, **Engineering default**), return `ok: true`, `created: false`, `dirCacheRefreshed: false` without proceeding to step 10; other existing-name matches are answered as in Section 4.4.
10. **Writes only — journal capacity and write rate-limit availability checks:**
    - First check `SaveShare-Journal.json` capacity (Section 6): if at its `1 MiB` cap and no entry is older than `24 h`, refuse with `rate_limited` (`retryAfterSeconds` = seconds until the oldest entry reaches `24 h`, minimum `1`). No write rate-limit slot is consumed.
    - Next verify the write rate-limit window has room (`6/min` `save_share`; **Engineering default:** `12/min` `create_folder`); if full, refuse with `rate_limited` and `retryAfterSeconds >= 1` without writing to journal or records.
11. **Writes only — pre-dispatch persistence (Section 6):** re-check that the switch is still on (else `entry_disabled`) and that the account snapshot has not been signed out or replaced (else `not_signed_in` or `account_mismatch`). Write the `dispatched_unknown` entry to `SaveShare-Journal.json` **first**, then append the `dispatched` line to `SaveShare-Records.jsonl`. If either write fails (or switch-off/account-change races before step 12), remove the journal entry (if the file cannot be written at that moment, the next request that uses the journal corrects it; if QuarkFS ends before that, the key stays bound as if the write had been sent), append a `not_sent` record line if the records file is writable, and return `unknown_cause` (or `entry_disabled`/`not_signed_in`/`account_mismatch`); no write rate-limit slot is consumed and `idempotencyKey` stays reusable.
12. **Writes only — consume write rate-limit slot and dispatch:** record the dispatch in the write rate-limit window (guaranteed available because step 7 serialized writes and step 10 checked capacity) and resume the provider POST task (**dispatch**), followed by task/visibility polling, final journal & record updates, and WebDAV `SIGHUP`.

### 3.3 Envelopes

**Request envelope:**

| Field | Type | Required | Constraints |
| --- | --- | --- | --- |
| `protocolVersion` | Integer | Yes | Negotiated major version (`1`). |
| `requestId` | String | Yes | Caller-generated opaque ID (`1...128` chars, `[A-Za-z0-9_-]`, e.g. UUID). Echoed in response. |
| `token` | String | Yes | Per-launch token from `Runtime/SaveShare-credential.json`. |
| `op` | String | Yes | One of `"status"`, `"list_folders"`, `"inspect_share"`, `"create_folder"`, `"save_share"`, `"refresh_cache"`. |
| `params` | Object | No (required for ops with inputs) | Omit or pass `{}` for `"status"` and `"refresh_cache"`. |

**Success response envelope:** `{ "protocolVersion": 1, "requestId": "<echo>", "ok": true, "result": { ... } }`.  
**Error response envelope:** `{ "protocolVersion": 1, "requestId": "<echo or empty>", "ok": false, "error": { "kind": "<wire kind>", ... } }` (see Section 5; error objects contain **no** `retryable` flag).

### 3.4 Switch turned off or app quitting mid-request

- Turning the switch off immediately stops accepting new connections and closes idle connections (no frame started). Any in-flight request that has **not** been dispatched (step 12) is answered `entry_disabled` (cleaning up any step-11 persistence per Section 3.2). Any write that **has** been dispatched finishes its POST, task polling, and listing within its budget using its private step-8 cookie copy (Section 4.0) and is answered normally (`ok: true` or `outcome_unknown`).
- On a normal app quit (or crash), QuarkFS does **not** wait for an already dispatched write to finish: it closes connections and exits, leaving the journal entry in `dispatched_unknown`. The client observes a dropped connection and treats the write as `outcome_unknown`; on next launch, QuarkFS resolves `dispatched_unknown` to `unknown_final` with one `outcome_unknown` record line (Section 6).

---

## 4. Operations

All byte sizes are non-negative `Int64` integers in **bytes**. Every name and path segment on the wire uses the **engine-normalized form** (Section 8).

### 4.0 Common identifier rules and recommended caller sequence

- **Account ID (`accountId`, `expectedAccountId`):** exact format `acct_` followed by 32 lowercase hex characters (`^acct_[0-9a-f]{32}$`, 37 ASCII chars) — first 32 hex chars of HMAC-SHA256 over the provider's `mobilekps` under the `account-id` subkey of `SaveShare-Salt.json`. `mobilekps` is the only value in the provider's account answer that is not a name, a picture or a setting; that it differs between any two accounts is assumed, not measured. It is opaque and may change, for example after a new sign-in; then `accountId` changes too, and a remembered destination fails with `account_mismatch` until the user picks a folder again.
- **Account and cookie snapshot invariant:** In every account-scoped operation (all operations except `refresh_cache`), `result.accountId` — when present — is the account snapshotted at Section 3.2 step 8. A sign-out, credential replacement, or account switch after step 8 and **before dispatch** aborts a write with `not_signed_in` or `account_mismatch`; **after dispatch**, the write finishes under its snapshot. An in-flight read returns the snapshot account's data or `not_signed_in`, never one account's data labelled with another account's `accountId`. A write takes a private in-memory copy of the cookie value at Section 3.2 step 8, uses only that copy for its own polling and listing after dispatch, and drops it when the write ends or its budget expires; `Set-Cookie` updates received by that write go into its private copy at once. Since 2.1.1 QuarkFS also merges them into the saved login ([ADR 0007](decisions/0007-keep-renewed-logins.md)), as long as the snapshotted cookie generation is still current. For any operation (read or write), a `Set-Cookie` header received when its snapshotted cookie generation is no longer current is never merged into the shared holder.
- **Folder ID (`parentFolderId`, `destinationFolderId`, `folders[].folderId`, `folderId`):** literal `"0"` (drive root) or `^[A-Za-z0-9_-]{1,128}$` *(character set to be confirmed against measured provider IDs)*.
- **Building a child folder path from `list_folders`:** root (`folderId == "0"`) has path `"/"`; a child folder with normalized `name` under `parentPath` has path `parentPath == "/" ? "/" + name : parentPath + "/" + name`.
- **Recommended caller sequence:**
  1. `status` (verify signed-in, `accountId`, free space, and `webdavRunning`);
  2. `list_folders` (first time only, or when changing destination; invoke `create_folder` only on an explicit "new folder" click);
  3. `inspect_share` (preview files, counts, `saveable`, and `hasEnoughSpace`);
  4. show the confirmation dialog in the player (QuarkFS shows no prompt);
  5. `save_share` (using the confirmation ticket ID as `idempotencyKey`);
  6. open the saved path over WebDAV (following Section 8 rule 4).

### 4.1 `status` (read-only)

Reports sign-in state, opaque `accountId`, drive capacity, and informational WebDAV readiness.

- **Provider response handling:** `signedIn: false` is decided via `CredentialStore.contains()` (zero network calls) or HTTP `401`/Drive code `31001` from `GET /1/clouddrive/member`. **Engineering default:** while the Keychain holds a credential (`contains() == true`) but no plaintext cookie is loaded (the eager load failed or was declined; see [ADR 0006 Section 6](decisions/0006-save-share-entry.md#6-request-identity-provider-responses-and-cookie-handling)), `status` still returns `ok: true` with `signedIn: true` and `credentialUnavailable: true` (omitting `accountId` and capacity bytes, never triggering a Keychain read), whereas every other operation that needs the cookie answers `unknown_cause` (`reason: "credential_unavailable"`), never `not_signed_in`. Drive API success follows the envelope rule in Section 5, requiring non-negative `total_capacity` and `use_capacity`. `pan.quark.cn/account/info` (`fr=pc&platform=pc`) uses a separate decoder (`success: Bool`, `data.mobilekps: String`; the measured answer also has `code`, `data.nickname`, `data.avatarUri` and `data.config`, and neither `msg` nor a user ID); `success != true`, or a missing or empty `mobilekps`, never means signed-out — **Engineering default:** any operation needing an uncached `accountId` returns `unknown_cause` with `reason: "identity_unavailable"` and never invents an `accountId`. `status` **never** returns error `not_signed_in`. **Known limit:** the system HTTP client withholds an answer until the first byte of its body has arrived, and longer if the `Content-Type` is missing or ambiguous. An answer that stalls before that, also a `401`, ends as `unknown_cause` with `reason: "timeout"`, and its `Set-Cookie` is lost.
- **Request `params`:** `{}` (or omitted).
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `busy`, `rate_limited`, `unknown_cause`.

**Response `result`:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `signedIn` | Boolean | Yes | `false` when no credential in Keychain or provider returned `401`/`31001`; `true` when signed in (including when Keychain holds a credential whose plaintext could not be loaded). |
| `credentialUnavailable` | Boolean | Only when `signedIn == true` and plaintext cookie is not loaded | *(Engineering default)* `true` when Keychain holds a credential whose plaintext was not loaded (omitted when the cookie is loaded or `signedIn == false`). |
| `accountId` | String | When `signedIn == true` and cookie is loaded | `^acct_[0-9a-f]{32}$`. Omitted otherwise. |
| `totalBytes` | Int64 | When `signedIn == true` and cookie is loaded | Total drive capacity in bytes. Omitted otherwise. |
| `usedBytes` | Int64 | When `signedIn == true` and cookie is loaded | Used drive capacity in bytes. Omitted otherwise. |
| `freeBytes` | Int64 | When `signedIn == true` and cookie is loaded | `max(0, totalBytes - usedBytes)` in bytes. Omitted otherwise. |
| `webdavRunning` | Boolean | Yes | Informational hint (`true` when QuarkFS's local WebDAV server is ready), allowing the player to warn the user before saving if the local playback connection is off. |
| `appVersion` | String | Yes | QuarkFS `CFBundleShortVersionString`. |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000001",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "status",
  "params": {}
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000001",
  "ok": true,
  "result": {
    "signedIn": true,
    "accountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "totalBytes": 1099511627776,
    "usedBytes": 214748364800,
    "freeBytes": 884763262976,
    "webdavRunning": true,
    "appVersion": "2.1.0"
  }
}
```

### 4.2 `list_folders` (read-only)

Lists direct child folders inside a folder of the signed-in user's Quark Drive.

- **Paging semantics:** `page` and `pageSize` address provider pages of **raw entries (files and folders combined)**; `folders` contains only the valid folder subset of that page and **may be empty while `hasMore` is `true`**. `hasMore` is `true` iff the provider returned a full raw page (`rawCount == pageSize`); clients keep paging until `hasMore == false`. Provider page-size limits are **not verified**.
- **Unrepresentable folder names:** any folder whose decoded/engine-normalized name cannot be determined with certainty (Section 8 rule 1) or fails Section 8 segment rules is omitted from `folders` and counted in `skippedFolderCount`; it is never guessed.
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `not_signed_in`, `account_mismatch`, `busy`, `rate_limited`, `unknown_cause` (an unrecognized provider answer for a missing parent maps to `unknown_cause`, not `destination_missing`).

**Request `params`:**

| Field | Type | Required | Constraints |
| --- | --- | --- | --- |
| `parentFolderId` | String | No (default `"0"`) | `"0"` or `^[A-Za-z0-9_-]{1,128}$`. |
| `expectedAccountId` | String | No | `^acct_[0-9a-f]{32}$`. Mismatch fails with `account_mismatch`. |
| `page` | Integer | No (default `1`) | `1...100`. |
| `pageSize` | Integer | No (default `100`) | `1...200`. |

**Response `result`:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `accountId` | String | Yes | Active `accountId`. |
| `parentFolderId` | String | Yes | Queried parent folder ID. |
| `folders` | Array of Object | Yes | Direct child folders with valid engine-normalized names (`[{ "folderId", "name" }]`). |
| `folders[].folderId` | String | Yes | `"0"` or `^[A-Za-z0-9_-]{1,128}$`. |
| `folders[].name` | String | Yes | Engine-normalized folder name (single valid path segment). |
| `skippedFolderCount` | Integer | Yes | Count of folders on this page omitted because their normalized name could not be determined with certainty or violated Section 8. |
| `page` | Integer | Yes | Current 1-based page number. |
| `hasMore` | Boolean | Yes | `true` iff the underlying raw provider page was full. |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000002",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "list_folders",
  "params": {
    "parentFolderId": "0",
    "expectedAccountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "page": 1,
    "pageSize": 100
  }
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000002",
  "ok": true,
  "result": {
    "accountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "parentFolderId": "0",
    "folders": [
      { "folderId": "fld_example_001", "name": "电影" },
      { "folderId": "fld_example_002", "name": "剧集" }
    ],
    "skippedFolderCount": 0,
    "page": 1,
    "hasMore": false
  }
}
```

### 4.3 `inspect_share` (read-only)

Inspects one Quark share link online before the player presents its confirmation dialog. Performs no drive write.

- **Link normalization:** The **client** strips query parameters, fragments, and trailing slashes and passes `passcode` separately. QuarkFS rejects any non-canonical `shareUrl` with `invalid_request` (`field: "shareUrl"`) and never cleans a URL. A link that originally pointed to a subfolder inside a share becomes a save of the **whole share**; the player must tell the user that the whole share will be saved.
- **Space reporting:** Insufficient space is reported via `hasEnoughSpace: false`, **never** via the `no_space` error.
- **Saveability (`saveable`, `notSaveableReason`) *(Owner decision)*:** `saveable` is `false` when `topLevelItemCount == 0` (`notSaveableReason: "empty_share"`) or `topLevelItemCount > 100` (`notSaveableReason: "too_many_top_level_items"`), and *(Engineering default)* whenever the provider says that the share was made by the signed-in account (`notSaveableReason: "own_share"`, which goes before the other two; the provider's web page was seen not to offer to save such a share either; a top level that cannot be read whole gives `unknown_cause` first, unless more than `100` entries are already known, Section 8 item 5), allowing the player to inform the user before confirmation and point the user to the Quark app.
- **Path rules and skipped entries:** Section 8 syntax rules apply to `items[].relativePath` in its relative form (no leading `/`; the `2048`-byte limit is measured on the relative form). Any entry whose normalized path fails Section 8 or cannot be determined with certainty (including every entry below such a directory) is omitted from `items` and counted in `skippedItemCount`; `fileCount`, `folderCount`, and `totalSizeBytes` count every entry the provider reported (including skipped entries).
- **Paging inside a share:** another page of a folder is read after a full page, and also after a shorter one as long as the total that the provider gives for the folder is larger than the number of entries read. A page without a new entry ends the folder.
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `not_signed_in`, `account_mismatch`, `link_invalid`, `passcode_required`, `passcode_wrong`, `busy`, `rate_limited`, `unknown_cause`.

**Request `params`:**

| Field | Type | Required | Constraints |
| --- | --- | --- | --- |
| `shareUrl` | String | Yes | Must equal `https://pan.quark.cn/s/<shareId>` byte for byte: lowercase scheme and host, no userinfo, no port, no trailing `/`, no query, no fragment, `<shareId>` matching `^[A-Za-z0-9_-]{1,128}$`. Anything else is rejected with `invalid_request` (`field: "shareUrl"`). |
| `passcode` | String | No | `1...64` UTF-8 bytes; must contain no Unicode `White_Space`, `Cc`, or `Cf` scalar. Memory only. |
| `expectedAccountId` | String | No | `^acct_[0-9a-f]{32}$`. Mismatch fails with `account_mismatch`. |

**Response `result`:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `accountId` | String | Yes | Active `accountId`. |
| `shareId` | String | Yes | `<shareId>` extracted from `shareUrl`. |
| `title` | String | No | Engine-normalized share title, if returned by provider. |
| `topLevelItemCount` | Integer | Yes | Count of top-level entries at the share root. Exact up to `100`, since `saveable` depends on it: if the root could not be listed to its end and no more than `100` entries are known, the answer is `unknown_cause`. Above `100` it is a lower bound if `truncated == true`. |
| `saveable` | Boolean | Yes | *(Owner decision)* `true` iff `1 <= topLevelItemCount <= 100` *(Engineering default)* and the share is not the account's own. |
| `notSaveableReason` | String | When `saveable == false` | *(Owner decision)* `"empty_share"` or `"too_many_top_level_items"`; *(Engineering default)* `"own_share"`. |
| `fileCount` | Integer | Yes | Total non-directory files reported by provider (including any skipped from `items`; lower bound if `truncated == true`). |
| `folderCount` | Integer | Yes | Total directories reported by provider (including any skipped from `items`; lower bound if `truncated == true`). |
| `totalSizeBytes` | Int64 | Yes | Sum of reported file sizes in bytes (including any skipped from `items`; lower bound if `truncated == true`). |
| `skippedItemCount` | Integer | Yes | Count of reported entries omitted from `items` because their normalized `relativePath` could not be determined with certainty or violated Section 8. |
| `truncated` | Boolean | Yes | `true` if anything of the share was left unread: traversal hit caps (max depth `8`, max `20` pages, max `500` items), a folder ended before the total the provider gives for it, or a folder has no usable provider ID. A folder at depth `8` is reported but not opened. An entry that the provider repeats within one folder counts once (Section 8, item 5). |
| `freeBytes` | Int64 | Yes | Current drive free space in bytes (`/1/clouddrive/member`). |
| `hasEnoughSpace` | Boolean or `null` | Yes | `false` if `freeBytes < totalSizeBytes`; `true` if `!truncated && freeBytes >= totalSizeBytes`; `null` if `truncated && freeBytes >= totalSizeBytes`. |
| `items` | Array of Object | Yes | Up to `500` inspected entries with valid relative paths (no provider file IDs or share tokens). |
| `items[].relativePath` | String | Yes | Engine-normalized logical path relative to share root (no leading `/`, validated per Section 8). |
| `items[].isDirectory` | Boolean | Yes | `true` for directories, `false` for files. |
| `items[].sizeBytes` | Int64 | Yes | Size in bytes (`0` for directories). |
| `items[].formatType` | String | No | Optional provider format/MIME string. |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000003",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "inspect_share",
  "params": {
    "shareUrl": "https://pan.quark.cn/s/example000001",
    "passcode": "a1b2",
    "expectedAccountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c"
  }
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000003",
  "ok": true,
  "result": {
    "accountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "shareId": "example000001",
    "title": "星环战记",
    "topLevelItemCount": 1,
    "saveable": true,
    "fileCount": 3,
    "folderCount": 1,
    "totalSizeBytes": 6442450944,
    "skippedItemCount": 0,
    "truncated": false,
    "freeBytes": 884763262976,
    "hasEnoughSpace": true,
    "items": [
      { "relativePath": "星环战记", "isDirectory": true, "sizeBytes": 0 },
      { "relativePath": "星环战记/星环战记.S01E01.mkv", "isDirectory": false, "sizeBytes": 3221225472, "formatType": "video/x-matroska" },
      { "relativePath": "星环战记/星环战记.S01E02.mkv", "isDirectory": false, "sizeBytes": 3221143552, "formatType": "video/x-matroska" },
      { "relativePath": "星环战记/星环战记.S01E01.srt", "isDirectory": false, "sizeBytes": 81920, "formatType": "application/x-subrip" }
    ]
  }
}
```

### 4.4 `create_folder` (write)

Creates one empty folder inside an existing folder when the user explicitly clicks "new folder" (never at confirmation time).

- **Authoritative parent resolution (Phase 1, `10 s` fixed pre-dispatch budget):** Before writing, QuarkFS resolves `parentFolderPath` from drive root `"0"` segment-by-segment via `/1/clouddrive/file/sort` (`pageSize = 200`; exact comparison on engine-normalized names with no case folding and no Unicode normalization; caps: depth `16`, `10` pages/segment, `20` total resolution pages). The resolved folder ID must equal `parentFolderId`; otherwise QuarkFS returns `destination_missing` with `reason` (`not_found`, `id_mismatch`, `ambiguous_name`, or `not_resolved_within_limits`) before consuming any write rate-limit slot. On success the resolved parent path equals `parentFolderPath`, and `folderPath` in the response is built from it.
- **Existing name handling *(Engineering default)* (Phase 1):** QuarkFS lists `parentFolderId` (`pageSize = 200`, cap `10` pages within the `10 s` pre-dispatch budget), comparing engine-normalized names after **Unicode NFC normalization and case-folding (case-insensitive)** and erring toward collision detection. If any matching entry is not a folder, QuarkFS returns `invalid_request` (`field: "name"`). If two or more folders match, QuarkFS returns `destination_missing` with `reason: "ambiguous_name"`. If exactly one folder matches, QuarkFS sends no POST (consuming no write rate-limit slot and writing no dispatch record or journal entry) and returns that existing folder's `folderId`, its engine-normalized `name`, and `folderPath` built from that existing name, with `created: false` and `dirCacheRefreshed: false`. If the listing hits the `10`-page cap without completing or is otherwise incomplete (Section 8, item 5), times out, or fails, QuarkFS refuses before dispatch (`unknown_cause` with `reason: "collision_check_incomplete"` on cap or incomplete listing, `unknown_cause` with `reason: "timeout"` on expiry, or the corresponding pre-dispatch error such as `not_signed_in`/`unknown_cause` on provider or transport failure) and never proceeds as "no existing folder". **Engineering default:** if no entry matches but an entry in `parentFolderId` has a name that cannot be decoded with certainty, refuse before dispatch (`unknown_cause`, `reason: "collision_check_incomplete"`).
- **Name encoding, confirmed creation, and WebDAV `SIGHUP` (Phase 2, `10 s` fixed budget):** QuarkFS encodes `name` and decodes listings per Section 8 rule 1 (`encodeFileName` / `decodeFileName`). The new `folderId` is read from the `2xx` Drive-envelope answer (Section 5) of `POST /1/clouddrive/file`. If no valid `folderId` is present (or the POST fails/times out), the answer is `outcome_unknown`. Once a valid `folderId` is returned, the creation is confirmed (`ok: true`, `created: true`): QuarkFS polls the parent listing (`pageSize = 200`, `500 ms` interval) within the remaining Phase 2 budget; if `folderId` appears in time, QuarkFS sends `SIGHUP` to the ready **WebDAV engine child only** (`dirCacheRefreshed: true` iff sent); if the visibility poll does not see `folderId` before Phase 2 ends (or encounters a poll error), QuarkFS does not send `SIGHUP` and returns `ok: true`, `created: true`, `dirCacheRefreshed: false`.
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `not_signed_in`, `account_mismatch`, `destination_missing`, `rate_limited`, `busy`, `outcome_unknown`, `unknown_cause`.

**Request `params`:**

| Field | Type | Required | Constraints |
| --- | --- | --- | --- |
| `idempotencyKey` | String | Yes | Fresh UUID per click (`16...128` chars, `[A-Za-z0-9_-]`). |
| `expectedAccountId` | String | Yes | `^acct_[0-9a-f]{32}$`. Mismatch fails with `account_mismatch`. |
| `parentFolderId` | String | Yes | `"0"` or `^[A-Za-z0-9_-]{1,128}$`. |
| `parentFolderPath` | String | Yes | Validated logical path relative to WebDAV root (Section 8). |
| `name` | String | Yes | Single folder name (`1...255` UTF-8 bytes; must **not** have leading or trailing Unicode `White_Space` — QuarkFS never trims and rejects with `invalid_request`, `field: "name"`; the player trims before sending; not `.` or `..`; no `/`, `\`, `Cc`, `Cf`, or forbidden percent-sequences from Section 8). |

**Response `result`:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `accountId` | String | Yes | Active `accountId`. |
| `parentFolderId` | String | Yes | Verified parent folder ID. |
| `folderId` | String | Yes | Created (or pre-existing) folder ID. |
| `name` | String | Yes | Engine-normalized folder name. |
| `folderPath` | String | Yes | Logical path built from QuarkFS's resolved parent path + `name`. |
| `created` | Boolean | Yes | *(Engineering default)* `true` if newly created; `false` if a same-named folder already existed. |
| `dirCacheRefreshed` | Boolean | Yes | `true` iff `SIGHUP` was sent to the ready WebDAV engine child after a confirmed creation and visibility poll. Does not guarantee visibility (see Section 8 rule 4). |
| `deduplicated` | Boolean | Yes | `true` if replayed from an in-memory completed idempotency record. |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000004",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "create_folder",
  "params": {
    "idempotencyKey": "aaaaaaaa-bbbb-4ccc-8ddd-000000000001",
    "expectedAccountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "parentFolderId": "fld_example_001",
    "parentFolderPath": "/电影",
    "name": "时轨之门"
  }
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000004",
  "ok": true,
  "result": {
    "accountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "parentFolderId": "fld_example_001",
    "folderId": "fld_example_009",
    "name": "时轨之门",
    "folderPath": "/电影/时轨之门",
    "created": true,
    "dirCacheRefreshed": true,
    "deduplicated": false
  }
}
```

### 4.5 `save_share` (write)

Saves one Quark share whole into a user-chosen destination folder, waits for the provider task to finish, expands the newly saved top-level IDs into WebDAV-relative paths, refreshes the ready WebDAV engine directory cache, and returns the saved items. Invoked only after explicit user confirmation in the player.

- **Phase 1 — Pre-dispatch checks (exact order, fixed `30 s` budget; no carry-over; expiry → `unknown_cause` with `reason: "timeout"`):**
  1. Verify active `accountId == expectedAccountId` (else `account_mismatch` or `not_signed_in`).
  2. Fetch a fresh share token (`POST .../share/sharepage/token` — read-only, never a dispatch) and top-level share listing (`GET .../share/sharepage/detail`). **Engineering default:** if the listing says that the share was made by the signed-in account → `share_not_saveable` (`own_share`).
  3. Item-count check *(Owner decision)*: `0` top-level items → `share_not_saveable` (`empty_share`); `> 100` top-level items → `share_not_saveable` (`too_many_top_level_items`, because a single code-reading source reports the task result lists at most 100 new top-level IDs — not verified; batch splitting is never used); if `expectedTopLevelItemCount` was supplied and differs → `share_not_saveable` (`changed_since_inspection`).
  4. Authoritative destination path resolution: resolve `destinationFolderPath` from root `"0"` segment-by-segment via `/1/clouddrive/file/sort` (`pageSize = 200`; exact comparison on engine-normalized names with no case folding and no Unicode normalization; caps: depth `16`, `10` pages/segment, `20` total pages) and verify resolved ID equals `destinationFolderId` (else `destination_missing` with `reason`); on success the returned `destinationFolderPath` equals the supplied `destinationFolderPath`. The save goes to the folder with this ID. If that folder is moved or renamed after this check, QuarkFS does not notice it, and the returned paths are those from before.
  5. Name-collision check: **Owner decision:** list `destinationFolderId` (`pageSize = 200`, cap `10` pages within the Phase 1 budget) and compare every share top-level name against existing entries using engine-normalized, **Unicode NFC-normalized, case-insensitive** comparison (erring toward refusal → `share_not_saveable`, `reason: "name_conflict"`); this may be relaxed only after a measured sample shows that the provider renames safely. **Engineering default:** if the destination listing hits the `10`-page cap without finishing or is otherwise incomplete (Section 8, item 5), times out, or fails, refuse before dispatch (`share_not_saveable` with `reason: "collision_check_incomplete"` on cap or incomplete listing, `unknown_cause` with `reason: "timeout"` on expiry, or the corresponding pre-dispatch error such as `not_signed_in`/`unknown_cause` on provider or transport failure) and never proceed as "no collision". **Engineering default:** if a share top-level name or an existing destination name cannot be decoded with certainty and no name conflict was found, refuse before dispatch (`share_not_saveable`, `reason: "collision_check_incomplete"`). **Engineering default:** two top-level names of the share that are equal under the same comparison are a `name_conflict` as well.
  6. Lower-bound space check: `save_share` does **not** walk share subdirectories. It calls `GET /1/clouddrive/member` (`freeBytes = max(0, total_capacity - use_capacity)`) and computes `requiredBytes` as the sum of sizes of top-level files in the share. Only when `requiredBytes > freeBytes` does it refuse pre-dispatch with `no_space` (`requiredBytes`, `freeBytes`). Otherwise the player relies on `inspect_share.hasEnoughSpace`, and any post-dispatch provider failure follows Section 5 (`outcome_unknown`).
  7. Run Section 3.2 steps 10–12 (journal capacity & rate-limit availability check, pre-dispatch persistence, consume write rate-limit slot and dispatch `POST .../share/sharepage/save`).
- **Phase 2 — POST and task polling (fixed `90 s` budget; no carry-over):** The Drive API envelope check (Section 5) runs first on the save POST and on every poll; any envelope failure after dispatch is `outcome_unknown`. Poll `GET /1/clouddrive/task` with `task_id` and `retry_index` (`0` for the first poll, then one more each time, as measured) every `500 ms`. `data.status == 2` means completed (measured; `0` while the task runs); `data.status == 3` is handled as failure in the engine's task polling for download and share-creation tasks (not measured for share saves) and ends in `outcome_unknown`. The answer to the save POST may already contain a result (`data.task_resp`, measured with `data.status == 1`); it is not final and is not used. Any other or missing `data.status` continues polling until the `90 s` budget ends (`outcome_unknown`, `reason: "task_timeout"`). A transient transport/5xx error on read-only polling may retry on the next tick up to `3` consecutive poll errors within the remaining budget before returning `outcome_unknown`; any refusal (`401`/`31001`/`403`/`429`) ends polling immediately with `outcome_unknown` (never marking signed-out, never re-POSTing).
- **Phase 3 — Saved-item listing and WebDAV `SIGHUP` (fixed `30 s` budget; no carry-over):**
  - Once a task poll returns `data.status == 2` with a valid envelope, the save is confirmed and the post-dispatch `outcome_unknown` rule (Section 3.2) no longer applies: any failure during Phase 3 listing (provider error, `401`, `429`, `5xx`, transport or TLS error, envelope failure, refused redirect, or malformed page) ends the listing and answers `ok: true` with `listing: "unavailable"`, or `"truncated"` if some returned IDs were already resolved; QuarkFS still writes the success record and sends WebDAV `SIGHUP`.
  - QuarkFS pages through `destinationFolderId` read-only via `GET /1/clouddrive/file/sort` (`pageSize = 200`, cap `20` total pages across Phase 3) and **keeps only entries whose `fid` is in the task's returned top-level IDs** (`data.save_as.save_as_top_fids`, measured); it never selects by name and never returns pre-existing entries: a returned ID that the name-collision check has already seen in the folder counts as not returned. (Measured: the same save sent again with the same share token returns the first task and its IDs and saves nothing. QuarkFS fetches a new token for every save.) If some returned top-level IDs are not yet visible, QuarkFS re-polls the destination listing (`500 ms` interval, within the `30 s` budget and `20`-page cap) until all returned top-level IDs appear or a cap/budget expires. Matched top-level directories are expanded recursively by `fid` (`pageSize = 200`, max depth `8`, max `500` files, sharing the `20`-page and `30 s` caps).
  - **Completion without full IDs *(Owner decision)*:** If the task reports completion (`data.status == 2`) but top-level IDs are absent, malformed, or fewer than the top-level items sent, or Phase 3 hits its `30 s` budget / `20`-page cap: the save still returns `ok: true` with `listing: "unavailable"` (when no top-level IDs are usable or none resolved before expiry/cap, `savedItems: []`) or `listing: "truncated"` (when at least a partial subset resolved, or subdirectory expansion hit the `500`-file / depth-`8` / `20`-page cap, or fewer IDs than sent were returned and resolved); the player says the share was saved but the files were not found and points the user to the drive. QuarkFS still writes the success record and sends `SIGHUP`.
  - A completed save containing zero files (e.g., only empty folders) returns `ok: true`, `savedItems: []`, `savedFileCount: 0`, `skippedItemCount: 0`, `listing: "complete"`.
  - Every resolved path is validated against Section 8; any file whose path violates Section 8 is omitted from `savedItems` and counted in `skippedItemCount` (the save remains `ok: true`). A file below a directory whose name cannot be determined with certainty has no determinable path: the directory is still expanded by `fid` within the same caps, and each such file is omitted and counted in `skippedItemCount`.
  - `savedItems` is sorted **ascending by UTF-8 byte order of `path`**; the player chooses the file to play using its own ordering. When `listing != "complete"`, the player must not claim to have the first file/episode.
  - **WebDAV `SIGHUP`:** After task completion (and Phase 3 listing attempt, whether or not the saved IDs could be listed), QuarkFS sends `SIGHUP` to the ready **WebDAV engine child only** (not Finder `cmount`). `dirCacheRefreshed` is `true` if and only if that `SIGHUP` was sent (see Section 8 rule 4 for visibility caveats and `refresh_cache`).
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `not_signed_in`, `account_mismatch`, `link_invalid`, `passcode_required`, `passcode_wrong`, `no_space`, `destination_missing`, `share_not_saveable`, `rate_limited`, `busy`, `outcome_unknown`, `unknown_cause`.

**Request `params`:**

| Field | Type | Required | Constraints |
| --- | --- | --- | --- |
| `idempotencyKey` | String | Yes | Confirmation ticket ID (`16...128` chars, `[A-Za-z0-9_-]`). |
| `expectedAccountId` | String | Yes | `^acct_[0-9a-f]{32}$`. |
| `shareUrl` | String | Yes | Canonical `https://pan.quark.cn/s/<shareId>` (Section 4.3). |
| `passcode` | String | No | `1...64` UTF-8 bytes, no `White_Space`, `Cc`, or `Cf`. Memory only. |
| `destinationFolderId` | String | Yes | `"0"` or `^[A-Za-z0-9_-]{1,128}$`. |
| `destinationFolderPath` | String | Yes | Validated logical path relative to WebDAV root (Section 8). |
| `expectedTopLevelItemCount` | Integer | No | *(Owner decision)* Positive integer (`1...100`) from `inspect_share`; mismatch refuses with `share_not_saveable` (`changed_since_inspection`). |

**Response `result`:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `accountId` | String | Yes | Active `accountId` (equal to `expectedAccountId`). |
| `destinationFolderId` | String | Yes | Verified destination folder ID. |
| `destinationFolderPath` | String | Yes | QuarkFS-resolved logical destination path. |
| `savedItems` | Array of Object | Yes | Flattened saved non-directory files (max `500`), sorted ascending by UTF-8 byte order of `path`. |
| `savedItems[].path` | String | Yes | Logical UTF-8 path relative to WebDAV root, strictly beneath `destinationFolderPath` (Section 8). |
| `savedItems[].sizeBytes` | Int64 | Yes | File size in bytes. |
| `savedItems[].isVideo` | Boolean | Yes | Best-effort video indicator; players may apply their own extension filter on `path`. |
| `savedItems[].formatType` | String | No | Optional provider format/MIME string. |
| `savedFileCount` | Integer | Yes | Number of valid files included in `savedItems`. |
| `skippedItemCount` | Integer | Yes | Number of saved files omitted because their normalized path could not be determined with certainty or violated Section 8. |
| `listing` | String | Yes | Closed set: `"complete"`, `"truncated"`, or `"unavailable"`. |
| `dirCacheRefreshed` | Boolean | Yes | `true` iff `SIGHUP` was sent to the ready WebDAV engine child after task completion (whether or not saved IDs could be listed). Does not guarantee visibility (see Section 8 rule 4). |
| `deduplicated` | Boolean | Yes | `true` if replayed from an in-memory completed idempotency record. |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000005",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "save_share",
  "params": {
    "idempotencyKey": "aaaaaaaa-bbbb-4ccc-8ddd-000000000002",
    "expectedAccountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "shareUrl": "https://pan.quark.cn/s/example000001",
    "passcode": "a1b2",
    "destinationFolderId": "fld_example_002",
    "destinationFolderPath": "/剧集",
    "expectedTopLevelItemCount": 1
  }
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000005",
  "ok": true,
  "result": {
    "accountId": "acct_9f4c2a1b8e7d6c5a4b3c2d1e0f9a8b7c",
    "destinationFolderId": "fld_example_002",
    "destinationFolderPath": "/剧集",
    "savedItems": [
      { "path": "/剧集/星环战记/星环战记.S01E01.mkv", "sizeBytes": 3221225472, "isVideo": true, "formatType": "video/x-matroska" },
      { "path": "/剧集/星环战记/星环战记.S01E01.srt", "sizeBytes": 81920, "isVideo": false, "formatType": "application/x-subrip" },
      { "path": "/剧集/星环战记/星环战记.S01E02.mkv", "sizeBytes": 3221143552, "isVideo": true, "formatType": "video/x-matroska" }
    ],
    "savedFileCount": 3,
    "skippedItemCount": 0,
    "listing": "complete",
    "dirCacheRefreshed": true,
    "deduplicated": false
  }
}
```

### 4.6 `refresh_cache` (local only)

**Owner decision:** this operation exists solely to make the local WebDAV engine re-read its directories; it writes nothing to the drive and sends no provider request itself. **Engineering default:** its rate limit, timeout, and result fields.

- **Effect:** If the WebDAV engine child is ready, QuarkFS sends it one `SIGHUP` using the same exact PID/start-time verification as after `save_share`. It never signals the Finder-mount child and never starts or restarts an engine. An unready or stopped WebDAV engine is a normal answer (`ok: true`, both fields `false`).
- **Scope and persistence:** Needs no sign-in, no cookie, no `accountId`, and no Keychain access; never returns `not_signed_in`, `account_mismatch`, or `credential_unavailable`; writes no journal entry and no record line; occupies neither a read slot nor the write slot (Section 2.5, Section 3.2).
- **Request `params`:** `{}` (or omitted).
- **Possible error kinds:** `entry_disabled`, `version_not_supported`, `unauthorized`, `invalid_request`, `busy` (connection limit only), `rate_limited`, `unknown_cause`.
- **A failure here never affects a finished write:** an error answer, lost connection, client timeout, or unavailable channel on `refresh_cache` means only that the local listing may be old. The client keeps showing the share as saved, never falls back to manual hand-off for it, never sends `save_share` again, and never treats it as `outcome_unknown`; this replaces the hand-off action of Sections 1 and 5 for this operation.

**Response `result` *(Engineering default)*:**

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `dirCacheRefreshed` | Boolean | Yes | `true` iff `SIGHUP` was sent to the ready WebDAV engine child (same meaning as Sections 4.4 and 4.5). Does not guarantee visibility (see Section 8 rule 4). |
| `webdavRunning` | Boolean | Yes | Informational hint (`true` when QuarkFS's local WebDAV server is ready; same meaning as Section 4.1). |

**Invented example:**

Request:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000009",
  "token": "example-per-launch-token-43-chars-012345678",
  "op": "refresh_cache",
  "params": {}
}
```

Response:
```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000009",
  "ok": true,
  "result": {
    "dirCacheRefreshed": true,
    "webdavRunning": true
  }
}
```

---

## 5. Error kinds and wire format

**Drive API envelope success rule (normative for all `drive-pc.quark.cn` calls):** A provider call succeeds only when the HTTP status is `2xx`, the body is valid JSON, business `code == 0`, envelope `status` is in `{0, 200}`, and every required field for that step is present and non-empty. The non-empty requirement does not apply to the entries array of a listing: an empty `data.list` is a valid empty page. The business `code` in JSON is also read on `4xx` responses. A body in which one string cannot be decoded (for example a name with half a surrogate pair) is not valid JSON as a whole. The envelope check runs first on every write POST and every task poll; any envelope failure after dispatch (Section 3.2) is `outcome_unknown`.

Every error response carries `"ok": false` and `"error": { "kind": "<one of 16 wire strings>", ... }` with only the typed companion fields below. Error objects carry **no** `retryable` flag and never contain any item from Section 7. The mapping from provider codes to wire error kinds is provisional and lives in [ADR 0006 Section 8](decisions/0006-save-share-entry.md#8-error-classification-provisional).

- `invalid_request.field`, when present, is strictly one of the fixed parameter or envelope field names defined in this contract (e.g. `"shareUrl"`, `"name"`, `"parentFolderId"`, `"idempotencyKey"`), never free text.
- **Post-dispatch rule:** Using the single definition of dispatch in Section 3.2, once a write POST has been dispatched and before confirmed completion, every result other than confirmed success is `outcome_unknown` — including connection/TLS errors, refused redirects, timeouts, `401`/`31001`, `429`, `5xx`, exhausted/refused task polling (the write POST is never retried; read-only task polls follow Section 4.5), and complete unmeasured provider error responses on the POST itself (following from the dispatch rule; the `reason: "provider_error_after_dispatch"` string and numeric `httpStatus`/`providerCode` companion fields are *(Engineering default)*). Once a `save_share` poll confirms `data.status == 2` with a valid envelope, subsequent Phase 3 listing failures return `ok: true` per Section 4.5. `link_invalid`, `passcode_required` and `passcode_wrong` are emitted only for the codes that were measured (ADR 0006 Section 8) and only before dispatch; the code in the body decides, because a refused passcode comes with HTTP `200`.

| Wire `error.kind` | Dispatch state | Emitted before measurement | Companion fields | Meaning and allowed client action |
| --- | --- | --- | --- | --- |
| `entry_disabled` | Always before dispatch | Yes | *(none)* | Switch is off (or turned off before dispatch). Fall back to manual hand-off; tell user to enable 「播放器转存」. |
| `version_not_supported` | Always before dispatch | Yes | `supportedProtocolVersions: [Int]` | Unsupported `protocolVersion`. Fall back to manual hand-off; prompt to update. |
| `unauthorized` | Always before dispatch | Yes | *(none)* | Missing/stale `token`. Re-read `SaveShare-channel.json` and `SaveShare-credential.json`; client may send the same request once more with the **same `idempotencyKey`**. |
| `invalid_request` | Always before dispatch | Yes | `field?: String` | Bad frame/JSON, unknown `op`, invalid parameter, non-canonical `shareUrl`, folder `name` with leading/trailing whitespace, non-folder collision on `create_folder`, or `idempotencyKey` fingerprint conflict. Fix input; do not retry unchanged. |
| `not_signed_in` | Always before dispatch | Yes | *(none)* | No Keychain credential, or provider returned `401`/`31001` before dispatch (never returned by `status`). Prompt user to sign in inside QuarkFS. |
| `account_mismatch` | Always before dispatch | Yes | *(none)* | Active QuarkFS account differs from `expectedAccountId` (including account switch before dispatch). Discard ticket, call `status` and `list_folders`, require fresh confirmation. |
| `link_invalid` | Always before dispatch | Measured: codes `41006` (no such share), `41010` (forbidden content), `41012` (cancelled by its owner) | *(none)* | The share cannot be opened any more, or never existed. Report invalid link; do not retry. An expired link was not measured and is `unknown_cause` if its code is another one. |
| `passcode_required` | Always before dispatch | Measured: code `41008` without a passcode (with a passcode, `41008` is `unknown_cause`) | *(none)* | Share requires a passcode. Prompt user for passcode; do not auto-retry. |
| `passcode_wrong` | Always before dispatch | Measured: code `41007` with a passcode (without one, `41007` is `unknown_cause`) | *(none)* | Supplied passcode rejected. Prompt user to re-enter passcode; do not auto-retry. |
| `no_space` | Always before dispatch | Only by local check | `requiredBytes?: Int64`, `freeBytes?: Int64` | Insufficient drive space (from `save_share` lower-bound check). Show required vs. free space; do not retry. |
| `destination_missing` | Always before dispatch | Only by local check | `reason?: "not_found" \| "id_mismatch" \| "ambiguous_name" \| "not_resolved_within_limits"` (`id_mismatch` and `not_resolved_within_limits` belong to path resolution of `create_folder` and `save_share`; `ambiguous_name` belongs to path resolution and `create_folder`'s existing-name check) | Destination/parent path did not resolve to the supplied folder ID (or matched multiple folders). Refresh folder picker and ask user to choose again. |
| `share_not_saveable` | Always before dispatch | Yes *(Owner decision; `collision_check_incomplete`, `own_share`: Engineering default)* | `reason: "too_many_top_level_items" \| "empty_share" \| "name_conflict" \| "changed_since_inspection"` *(Owner decision)* `\| "collision_check_incomplete" \| "own_share"` *(Engineering default)* | Share cannot be saved as-is (the account's own, empty, >100 top-level items, destination name conflict, incomplete collision check, or share changed since inspection). Inform user (pointing the user to the Quark app for empty, over-cap, or changed shares); do not retry unchanged. |
| `rate_limited` | Always before dispatch | Yes | `retryAfterSeconds: Int` | QuarkFS local limit reached (`6/min` `save_share`; *Engineering default:* `12/min` `create_folder`, `30/min` provider-backed reads, `10/min` `refresh_cache`; or full `< 24 h` journal). Wait at least `retryAfterSeconds`; never auto-retry writes. |
| `busy` | Usually before dispatch; if returned because the same `idempotencyKey` is in progress, the original write may already have been dispatched | Yes | `retryAfterSeconds?: Int` | Over connection limit, read/write slot busy, or same `idempotencyKey` currently running. Surface busy state; for an in-progress `idempotencyKey`, keep the same key and if the original answer is lost treat the outcome as `outcome_unknown`; never silently auto-retry a write. |
| `outcome_unknown` | Always after dispatch | Yes | `reason?: "transport_lost" \| "task_timeout" \| "unrecognized_provider_response" \| "provider_error_after_dispatch" \| "already_executed_before_restart"`, `httpStatus?: Int`, `providerCode?: Int` *("provider_error_after_dispatch" reason string and its numeric companion fields: Engineering default)* | Write was dispatched and completion could not be confirmed (including Phase 2 timeout, post-dispatch transport/TLS/redirect/envelope error, unmeasured POST provider error, or restart recovery). **Never auto-retry.** Tell user to check the destination folder manually. |
| `unknown_cause` | Always before dispatch | Yes | `reason?: "identity_unavailable"` *(Engineering default)* `\| "credential_unavailable"` *(Engineering default)* `\| "timeout" \| "journal_corrupt" \| "collision_check_incomplete"` *(Engineering default)*, `httpStatus?: Int`, `providerCode?: Int` | Unrecognized/unmeasured provider error before dispatch, transport failure or timeout before dispatch (read ops, `refresh_cache`, or Phase 1 of writes), corrupt journal refusing writes, incomplete `create_folder` collision check, unavailable plaintext cookie, or unavailable account ID. Never report as success; never auto-retry writes. |

**Invented error examples:**

```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000006",
  "ok": false,
  "error": {
    "kind": "share_not_saveable",
    "reason": "name_conflict"
  }
}
```

```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000007",
  "ok": false,
  "error": {
    "kind": "rate_limited",
    "retryAfterSeconds": 18
  }
}
```

```json
{
  "protocolVersion": 1,
  "requestId": "10000000-0000-4000-8000-000000000008",
  "ok": false,
  "error": {
    "kind": "outcome_unknown",
    "reason": "task_timeout"
  }
}
```

---

## 6. Idempotency, journal, records, rate limits, and ordering

1. **Idempotency entry creation:** Only a write request that passes every pre-dispatch check and reaches step 11 persistence (Section 3.2) creates an idempotency entry, and any failure or abort before step 12 dispatch cleans it up (`not_sent`). Pre-dispatch rejections (`invalid_request`, `unauthorized`, `rate_limited`, `busy`, `account_mismatch`, `not_signed_in`, `entry_disabled`, `destination_missing`, `share_not_saveable`, `no_space`, `passcode_required`, `passcode_wrong`, `link_invalid`, pre-dispatch `unknown_cause`) are **never** stored, so the same `idempotencyKey` stays reusable after fixing the cause.
2. **Request fingerprint:** Computed as HMAC-SHA256 under the `request-fingerprint` subkey derived from `SaveShare-Salt.json` (never unkeyed SHA-256, preventing dictionary reversal of common folder names):
   - `save_share`: `(op, shareId, destinationFolderId, expectedAccountId)` — **`passcode` is intentionally excluded**: once a key has been dispatched, repeating that key with a different passcode replays the stored outcome (`deduplicated: true` or `outcome_unknown`) and does not re-execute; a new attempt requires a new `idempotencyKey`.
   - `create_folder`: `(op, parentFolderId, engine-normalized name, expectedAccountId)`.
3. **Journal format, states, transitions, and launch checks (`SaveShare-Journal.json`):**
   - **Writer:** Dedicated atomic whole-file writer (`O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `0600`, `F_FULLFSYNC` (`fsync` where the volume does not support it), `rename`, the same sync of the folder, `1 MiB` size cap — not `PrivateStateFile.publish`). Each entry stores only `idempotencyKey`, `op`, `accountId`, `fingerprintHmac`, `state`, and `dispatchedAt` (UTC ISO-8601); **no saved file paths, titles, or folder names are persisted on disk**.
   - **Read-side checks at launch:** If `SaveShare-Journal.json` is missing (and no moved-aside corrupt file `< 24 h` exists), treat it as empty. If present, open with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and verify via `fstat`: regular file (`S_IFREG`), owned by `geteuid()`, `st_nlink <= 1`, exact mode `st_mode & 0o7777 == 0o600`, and `st_size <= 1_048_576` (`1 MiB`). **Never repair permissions in place** (do not inherit `PrivateStateFile.read`'s `fchmod`). Any open or read error other than `ENOENT` (file does not exist), any failed `fstat`/size check, any JSON parse error, or a parseable file that does not match the journal entry schema is handled as a corrupt journal below.
   - **Complete state set and transitions:**
     - `dispatched_unknown` — written first in step 11 immediately before appending the `dispatched` record line;
     - `not_sent` — accepted when reading (does not block key reuse and is pruned at launch), but not written by version 1: an entry that could not be removed from the file is removed by the next request that uses the journal;
     - `succeeded` *(final)* — reached after confirmed write completion; stores only the non-sensitive journal fields above (within the same run, the in-memory table holds the full wire `result` for `deduplicated: true` replay; across a restart, repeating a `succeeded` key returns `outcome_unknown` with `reason: "already_executed_before_restart"` because paths are not persisted). If updating the journal to `succeeded` fails after a confirmed provider completion, QuarkFS still returns the confirmed `ok: true` result to the client (and keeps it in memory for the current run), leaving the on-disk entry in `dispatched_unknown` until the next request that uses the journal corrects it;
     - `unknown_final` *(final)* — reached when a dispatched write ends in `outcome_unknown`, or at launch for every entry still in `dispatched_unknown` (each such entry transitions to `unknown_final` first and then gets **at most one** `outcome_unknown` / `already_executed_before_restart` record line, so later launches never append duplicate lines; the line is missing if QuarkFS is killed between the two steps or the records cannot be written). Within the same run, repeating an `unknown_final` key replays the stored `outcome_unknown` error; across a restart, repeating an `unknown_final` key returns `outcome_unknown` with `reason: "already_executed_before_restart"`.
   - **Eviction, capacity, and clock handling:** Entries are evicted **only when older than `24 h`, never by count**. When loading the journal at launch, any `dispatchedAt` timestamp lying in the future relative to current wall-clock load time is clamped to the load time; ageing within one run uses `ContinuousClock` (monotonic). If the journal is at its `1 MiB` cap and no entry is older than `24 h`, step 10 refuses new writes with `rate_limited` (`retryAfterSeconds` = seconds until the oldest entry reaches `24 h`, minimum `1`) without consuming a write rate-limit slot.
   - **In-memory replay table:** Keyed by `(op, idempotencyKey)` and bounded by the same `24 h` monotonic age rule (never by count). Replays a completed response with `deduplicated: true` (consuming no write or rate-limit slot, even while another write is running), replays `outcome_unknown`, returns `busy` while the same key is still in progress, and returns `invalid_request` (`field: "idempotencyKey"`) on HMAC fingerprint conflict.
   - **Corrupt journal across launches:** If `SaveShare-Journal.json` fails launch checks, JSON parsing, or schema validation, QuarkFS renames it aside to a timestamped `.corrupt` file in the support directory. A modification time in the future is set to the time of the launch that finds it, so that the pause ends. QuarkFS refuses both write operations (`save_share`, `create_folder`) with `unknown_cause` (`reason: "journal_corrupt"`) **for as long as any moved-aside `.corrupt` journal file younger than `24 h` (by modification time) exists, across launches**. If the corrupt file cannot be moved aside, QuarkFS refuses both write operations with `unknown_cause` (`reason: "journal_corrupt"`) for the rest of that launch and retries moving it aside on the next launch. The QuarkFS window displays a notice stating that saving is temporarily paused because the save journal was damaged and will resume automatically after the 24-hour safety window expires (refusal ends automatically once every moved-aside file is `>= 24 h` old); in the case where the corrupt file could not be moved aside, the notice states that saving will resume after QuarkFS is restarted and the file has been moved aside.
4. **Records (`SaveShare-Records.jsonl`) and pre-dispatch persistence:**
   - Opened with `O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC`, mode `0600`, verified via `fstat` (`S_IFREG`, `st_uid == geteuid()`, `st_nlink <= 1`), rotated at `256 KiB` keeping `1` backup.
   - Records are written **only** for requests that reach step 11: step 11 writes the `dispatched_unknown` journal entry **first**, then appends a `dispatched` line to `SaveShare-Records.jsonl` (on failure or pre-dispatch abort, step 11 cleans up the journal and appends a `not_sent` record line if writable). After completion, QuarkFS updates the journal and appends the final outcome line (`succeeded` or `outcome_unknown`).
   - Record fields: `timestamp` (ISO-8601 UTC), `requestId`, `idempotencyKey`, `op`, `accountId`, `shareIdHash` (first 16 hex chars of HMAC-SHA256 under the `share-id-hash` subkey of `SaveShare-Salt.json`, omitted for `create_folder`), `destinationFolderId`, `savedFileCount`, `totalSizeBytes`, `outcome` (`"dispatched" | "not_sent" | "succeeded" | "outcome_unknown"`), `reason`, `dirCacheRefreshed`, and optional unverified diagnostic `peerPid`.
   - **Retention and clear action *(Owner decision)*:** `SaveShare-Records.jsonl` and `SaveShare-Journal.json` are retained when the switch is turned off or the user signs out; their location and retention are documented in `02 安装与使用.md`; QuarkFS offers a 「清除保存记录」 action in the window that clears **`SaveShare-Records.jsonl` (and its rotated backup) only — it never clears `SaveShare-Journal.json`** (journal entries leave only by `24 h` age); `运行记录` displays one line per finished write or write with an unknown result with time, file count, and outcome only.
5. **Salt deletion consequence:** Deleting `SaveShare-Salt.json` causes QuarkFS to generate a new secret and changes every `accountId`, so remembered destinations in the player will fail with `account_mismatch` until the user selects a destination again.
6. **Rate-limit windows:** Within one run, limits (`6/min` `save_share`; **Engineering default:** `12/min` `create_folder`, `30/min` provider-backed reads with `5 s` `status` cache, `10/min` `refresh_cache`) use `ContinuousClock`. **Engineering default:** after a restart, the 60-second write windows are rebuilt from the (future-clamped) wall-clock `dispatchedAt` timestamps in `SaveShare-Journal.json`. A write rate-limit slot is consumed only at step 12 dispatch, whatever the outcome; deduplicated replays and pre-dispatch rejections never consume a slot. A `refresh_cache` slot is consumed by each request that reaches its rate-limit check and finds room, whether or not a signal is then sent; a request answered `rate_limited` consumes none.

---

## 7. Security and privacy boundaries

**Canonical forbidden-content list (referred to by ADR 0006 and Section 5):**  
Passcodes (`提取码`), per-launch channel tokens (`token`), share tokens (`stoken`, `share_fid_token`), provider task tokens, session cookies (`Cookie` / `Set-Cookie`), raw provider account identifiers (`mobilekps`, user IDs), full share links, provider URLs, provider message text, share titles, folder names, and file names/paths.

- **QuarkFS internal error and process boundary:** The save-share provider client throws one closed internal error type carrying only `{kind, httpStatus?, providerCode?, retryAfterSeconds?, reason?}`. It never stores or forwards provider message text, URLs, bodies, headers, or Foundation error descriptions. Secrets (session cookie, share passcode, per-launch channel token) never appear in process arguments, environment variables, or crash output. No log, error response, `SaveShare-Journal.json`, or `SaveShare-Records.jsonl` may contain any item from the forbidden-content list (journal and records store only keyed HMAC hashes and opaque folder IDs; API success responses return only the explicitly specified wire fields over the private socket).
- **Caller rules:** `requestId` and `idempotencyKey` must be random opaque values and must **never** be derived from a share link, passcode, or folder/file name. Never send Quark cookies, `WebDAV-Credentials.json` passwords, raw provider account identifiers, provider share tokens, or passcodes inside `shareUrl`. Never persist `token` or `passcode` to disk, preferences, Keychain, or logs. Never read QuarkFS internal files (`SaveShare-Salt.json`, `SaveShare-Journal.json`, `SaveShare-Records.jsonl`, `Runtime/rclone.conf`). Never expect cookies, provider tokens, signed download URLs, or WebDAV playback URLs/credentials on this channel.

---

## 8. Path rules and WebDAV playback

All drive paths (`parentFolderPath`, `folderPath`, `destinationFolderPath`, `savedItems[].path`), share relative paths (`items[].relativePath`), and folder names (`folders[].name`, `create_folder` `name`) use the **engine-normalized logical UTF-8 form**:

1. **Engine normalization:** QuarkFS decodes provider `file_name` values with the same pair of operations used by the pinned rclone Quark backend (`decodeFileName`: `html.UnescapeString` followed by rclone's default Quark `ConfigEncoding` `ToStandardName`) and encodes created folder names with `encodeFileName` (`FromStandardName` first, followed by `html.EscapeString`). A folder or file name whose decoded form QuarkFS cannot determine with certainty (for example an HTML character reference outside QuarkFS's fixed table) is not representable and is never guessed: in results it is omitted and counted in `skippedFolderCount` or `skippedItemCount`; in path resolution it never matches a segment; in the collision and existing-name checks it leaves the check incomplete (Sections 4.4 and 4.5). Exact parity for edge-case characters is **not verified** against live Quark and `serve webdav` and must be checked with local engine fixtures during implementation.
2. **Syntax invariants:**
   - Drive paths must start with `/` and be at most `2048` UTF-8 bytes; root is `"/"`. Non-root drive paths have no trailing `/`, no empty segments (`//`), and no `.` or `..` segments.
   - Relative share paths (`inspect_share` `items[].relativePath`) follow the same segment and character rules without a leading `/`, with the `2048`-byte limit measured on the relative form.
   - Must not contain `\` or any Unicode scalar of general category **`Cc`** (control) or **`Cf`** (format, including `U+200B`–`U+200F`, `U+202A`–`U+202E`, `U+2060`–`U+2064`, `U+FEFF`).
   - Must **not** be URL-percent-encoded and must not contain `%2e`, `%2f`, `%5c`, `%25`, or `%00` (case-insensitive).
3. **Containment invariant for `save_share`:**
   - Every `savedItems[i].path` satisfies `path != destinationFolderPath` and starts with `destinationFolderPath == "/" ? "/" : destinationFolderPath + "/"` on raw UTF-8 bytes.
   - The player must verify `result.accountId == expectedAccountId`, `result.destinationFolderId == destinationFolderId`, and every `savedItems[i].path` against rules 2 and 3 before marking the save ready for playback. Files omitted by QuarkFS for invalid characters (`skippedItemCount > 0`) or partial listings (`listing != "complete"`) are valid save outcomes and must **not** be converted into `outcome_unknown`.
4. **Building a WebDAV playback address (non-normative):**
   - QuarkFS returns only logical relative paths on this channel; a player may either open a path directly over its existing authenticated loopback WebDAV connection (`127.0.0.1:<port>`) or list the parent folder over WebDAV.
   - One valid direct-URL construction: split `savedItems[i].path` on `/` (dropping the leading empty segment), percent-encode each segment individually per RFC 3986 `pchar` (encoding UTF-8 bytes, spaces as `%20`, `%` as `%25`, `#` as `%23`, `?` as `%3F`, keeping `/` only between segments), and join onto `http://127.0.0.1:<port>/`. Example: `"/剧集/晴空物语/晴空物语.S01E01.mkv"` on port `8686` becomes `http://127.0.0.1:8686/%E5%89%A7%E9%9B%86/%E6%99%B4%E7%A9%BA%E7%89%A9%E8%AF%AD/%E6%99%B4%E7%A9%BA%E7%89%A9%E8%AF%AD.S01E01.mkv`.
   - `dirCacheRefreshed: true` says only that `SIGHUP` was sent to the ready WebDAV engine child; it does not say that the new item is visible. While any WebDAV client has an unfinished read of a file (for example paused playback), the listing of that file's folder and of every folder above it (always including the root `/`) stays as it was until the directory cache expires, and QuarkFS cannot detect this.
   - A player that had a file open from this WebDAV server when the save finished, or has opened one since, closes any that is still open when the user opens the new item, waits at least `100 ms`, calls `refresh_cache` once, and then opens the new path; otherwise it opens the new path directly. In either case, if the answer is HTTP `404` or the item is absent from a WebDAV listing of its folder, the player makes at most three further attempts: pause (about `300 ms`, `1 s`, `2 s`), call `refresh_cache` once, open or list again. An error answer or `dirCacheRefreshed: false` from `refresh_cache` ends the automatic attempts; later attempts are made only when the user asks for one.
   - The player then says that the share is saved and the file is not visible yet; if the last `refresh_cache` answered `dirCacheRefreshed: true`, it adds that another playback connection probably keeps the folder open and should be closed. It never reports "not saved" and never sends `save_share` again because of a missing file.
   - After `save_share`, `dirCacheRefreshed: false` means only that no signal was sent: the player calls `refresh_cache` once before the first open and then follows the steps above. Only if `refresh_cache` answers `webdavRunning: false` does it tell the user that the share is saved and that the local WebDAV connection must be started in QuarkFS before playback.
   - When `listing != "complete"`, and after `outcome_unknown` (for which QuarkFS sends no signal), there may be no path to open: before showing `destinationFolderPath` from a WebDAV listing, the player closes its open files, waits at least `100 ms`, and calls `refresh_cache` once. An item absent from that listing does not show that nothing was saved.
   - An empty `200` answer for a saved item with a size above zero means that the engine still holds a cached copy of an earlier file at the same path. The player treats the item as not playable yet, not as an empty file, and does not save it again.
5. **Completeness of a provider listing *(Engineering default)*:** QuarkFS reads a folder page by page, counts every entry once by its ID, and stops at the first page that brings nothing new, or that is not full. A page of a share that is not full is followed by the next one while the total reported last says that entries are missing.
   - If a page shows an entry again, the order has changed between the pages, and another entry may never have been shown. The listing is then incomplete, like one that ends at its page cap, unless the total reported with a share listing is exactly the number of entries that were counted. A share listing that ends with fewer entries than its reported total is incomplete as well. The total reported with a drive listing is not used, because what it counts is not measured.
   - An incomplete listing gives `not_resolved_within_limits` in path resolution, `collision_check_incomplete` in the collision and existing-name checks, `unknown_cause` for the top level of a share (unless more than `100` entries are already known), and a truncated result everywhere else.
   - If the provider answers the page after an exactly full last page with that last page again (**not verified**), folders with exactly `200`, `400`, … entries cannot be checked and are refused. An entry that is removed between two pages can hide another one without any repetition; QuarkFS cannot detect this.
