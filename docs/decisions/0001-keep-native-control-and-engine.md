# ADR 0001: Keep the native control plane and separate transfer engine
**Status:** accepted for the 1.3.0 candidate. Review again when measurements or a new requirement justify another boundary.

**Context.** The macOS UI, Keychain, Finder mount state and updates must stay compatible. The transfer layer already runs separately and the two read paths have different lifecycles. Measured work that can be improved is concentrated in control-plane diagnostics and subprocess handling, not in an external network service.

| Approach | Benefit | Cost / risk | Decision |
| --- | --- | --- | --- |
| Keep the Swift application, modular Swift core and separately launched pinned engine | Preserves persisted configuration and read interfaces; isolates the changes that can be tested and rolled back | Lifecycle coordination still needs explicit actor and process identity checks | Adopt |
| Split the control plane into an additional native service/XPC process | Could isolate long-lived background ownership if one day required | New IPC, launch management, upgrade and auth contracts; no present measurement demands a third process | Defer |
| Rewrite in another language or replace the file engine | Could serve a new platform or unsupported transfer protocol | New distribution, FUSE and concurrency failure modes; no demonstrated advantage for current use | Reject for this release |

This is not a new service architecture or a new language port. A migration would require an independently benchmarked prototype, a reversible compatibility plan and separate owner approval.
