# ADR 0003 — Restore the 1.2.2 file request profile

[ADR 0004](0004-cached-link-requests.md) updates the single-lookup rule for cached size responses in build 2.

QuarkFS 1.3.0 changed the headers used to read files. Some large files that
opened in 1.2.2 may then fail with error 23018. Version 2.0.1 restores
the 1.2.2 file request profile while keeping the range validation and retry
rules in [ADR 0002](0002-bound-provider-media-reads.md).

Finder and WebDAV share one private Quark remote. Set its `user_agent` to the
1.2.2 desktop value at startup. One HTTP client serves both the Drive API and
the separate content requests. Leave the pinned upstream Drive API's Origin and
Referer headers intact. Do not copy them or the session cookie to an unrelated
content host. QR login and the provider's built-in default retain the QuarkFS
name. The update checker keeps its own versioned identifier.

The account, file permissions, read-only mode and local authentication remain
unchanged. If the service refuses the read, surface the error and end that
operation. Never switch identities or request another link on denial. Offline
fixtures can establish which headers were sent and how refusal was handled.
Only the provider can determine whether a particular account can read a file.
