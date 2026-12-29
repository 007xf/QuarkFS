# QuarkFS engine build profile

QR login and the provider's built-in default use `QuarkFS`. Since 2.0.1,
`RuntimeConfiguration` sets the private Quark remote's `user_agent` to the Quark
desktop value from 1.2.2. It applies to both Finder and WebDAV. The Drive API
retains its upstream Origin and Referer headers. The content client uses the
same configured user agent without adding those API headers. Build 2 of 2.0.1 restored the
cached link behavior described in [ADR 0004](decisions/0004-cached-link-requests.md).
Version 2.0.2 adds in-memory download-link caching/coalescing, resilient transient CDN recovery,
and multi-stream VFS read-ahead as described in [ADR 0005](decisions/0005-link-cache-and-multistream-readahead.md).
The client profile stays fixed as described in [ADR 0003](decisions/0003-drive-request-compatibility.md).

## Reproduce and verify

1. Use the macOS 14+ Apple Silicon build instructions in the README. Finder release builds require macFUSE. The pinned upstream go.mod requires Go 1.25.0 or newer. In addition to Swift/Go, the build profile uses the Python 3 standard library. The upstream source archive is pinned by both commit and SHA-256 in the engine build script.
2. Run the engine build script in Scripts (01). Inside a temporary checkout, it verifies the original provider source, applies the reviewed request profile, verifies the resulting SHA-256, applies the bounded reader, runs local transfer tests, and builds. No account, access token, or live service is needed.
3. Run `python3 Tests/QuarkFSCoreTests/EngineProfileChecks.py` for offline regressions. Use `python3 Scripts/engine-profile.py verify .build/engine/rclone` to verify the resulting binary's built-in provider declaration without loading a user configuration. Run `QuarkFSSmokeTests --identity-only` to check the separate runtime override and QR requests.
4. Scripts 02 and 03 check the actual bundled engine before packaging. The release path verifies arm64, the expected provider, and Finder mount support. The upstream copyright and MIT license text accompany the bundle. A standard build is ad hoc signed, not Apple notarized; compare the separately published release checksum.
5. Delete the isolated build products to roll back a candidate build. No production account, mount settings, or installed app is modified by building. Installing is a separate operation.

Reviewed source paths and SHA-256:

| Source | SHA-256 |
| --- | --- |
| Pinned upstream provider file | 9e3cebfac5e93d253c5e99f87cd6c219c5b8e68b3b5365ea8577b97248a274f8 |
| Prepared provider file | de1ef6fb057ba496676c4b9499a4e7501471106df72b26cbc612bf5cd260e418 |

These hashes establish reproducibility of the provider source preparation, not a promise that Go, Xcode and codesign produce byte-identical binaries across toolchains.

## Media read verification

The second source preparation step, Scripts/engine-integrity.py, verifies the profile
above plus the pinned VFS and parallel chunkedreader source files, applies the reviewed edits
and checks ten output hashes (including all five Engine/*.go files). It stops on any mismatch. To
build using the same archive offline, set QUARKFS_ENGINE_ARCHIVE to its local path
and GOPROXY=off when the pinned modules are already cached. Script 01 runs the
selected Go tests inside the disposable source tree; they use loopback only.

For a standalone regression, unpack the archive, run the profile prepare step on
backend/quark/quark.go followed by the integrity step on the extracted root.
Inside that root run:

~~~sh
go test -mod=readonly -race ./backend/quark -run '^(TestQuarkFS.*|TestDownloadURLSyncAndRange)$' -count=1 -timeout=120s
~~~

A read-only cached open may repeat link lookup when the decoded response
contains size code 23018. The limit of twelve includes the initial lookup
and any temporary gateway failures.
An authentication challenge, a rate limit or a server backoff ends the
sequence. Uncached reads use one lookup for this response. Once a link is
available the following content rules apply.

One provider content Open may make one initial GET plus up to five additional calls for
interrupted transfers or an empty 502/503/504 without a retry directive or challenge,
using bounded exponential backoff without serializing content GETs behind the Drive API pacer.
Successful download URLs are cached briefly in memory per `Fs` instance (capped at 4 minutes
and bounded by signed expiry minus 60 s) with singleflight coalescing across concurrent chunk
streams; a cached URL returning HTTP 403/410 invalidates and refreshes once, whereas a fresh
link refusal stops immediately. Further bytes after a short read require a strong ETag,
If-Match, non-downgrading scheme, and exact Content-Range. A missing validator does not
prevent an uninterrupted ordinary read. Explicit refusal, rate limiting, changed content or an
unverified response stop the read and invalidate that clean read-only file's cached ranges;
pure transport budget exhaustion fails the current range without discarding already-verified
cached ranges. See [ADR 0002](decisions/0002-bound-provider-media-reads.md) and
[ADR 0005](decisions/0005-link-cache-and-multistream-readahead.md).

A login that Quark renews is written to the engine's config file at once, and a NOTICE names the
changed cookies without their values. A second NOTICE reports content reads that stay below
200 KB/s for a minute of waiting, and another one their recovery. Measuring adds no request.
