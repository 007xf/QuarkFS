# ADR 0002: verify every resumed byte range in the media engine

Keep transfer state beside the Quark backend rather than adding a second Swift proxy.
One Open may make at most three content GET calls (initial plus two recoveries) using
the same URL, caller options and native identity. Permit only transport interruption
or an unambiguous, empty, temporary gateway failure. A policy response ends the read.
Once bytes have been returned, require the original strong ETag, unchanged total size
and exact remaining interval before releasing any new bytes. With no validator a clean
ordinary download remains supported, but an interrupted partial one fails closed.
The VFS must not silently restart a terminal error as a new, unvalidated transfer.

A version pin is scoped to one uncached handle or to one read-only cached file.
It guards consecutive healthy ranges as well as recovery. The existing VFS metadata
gains an optional ReadVersion digest (file ID + ETag headers), never a URL, raw tag
or credential. A partial legacy map without a digest is not used to fill new ranges.
On a terminal failure, discard the clean read-only range map before waking waiters;
the last close retires that item's unverified backing file instead of reusing the
handle. Dirty and writable data are excluded. A fresh open can fetch the new version.

This cannot prove freshness of an already fully cached file with an unchanged
fingerprint, or detect a server that never changes its validator when changing bytes.
Uninterrupted ordinary reads with no validator are allowed, but cannot establish
version identity. Other HTTP backends and player-initiated retries are separate.
No account, mount, or player-discovery schema changes are required.
The reviewed source overlay must fail closed against an unexpected upstream version.
