# ADR 0007 — Keep a login that Quark renews

**Status:** accepted; checked offline against a synthetic Quark service and a stand-in for the Keychain, not with a real account.

## Context

Quark renews parts of the login cookie while an account is in use. In 2.1.0 only the read-only engine saw this. It wrote the renewed login to its own runtime configuration, and QuarkFS never read it back:

- the Keychain kept the login of the last sign-in, and the next start handed that old login to the engine again;
- a second renewal within a minute was not written at all, and stopping the local WebDAV engine normally lost it;
- the WebDAV and Finder engines wrote to the same file, so one could overwrite the renewal of the other;
- renewals received by the save-share entry stayed in memory.

What Quark does with a login that it has already replaced is not documented. Slow reads that end after a new sign-in fit this, but that was not confirmed with a real account.

## Decision

1. **Only the app writes the Keychain, to the existing item in the existing format.** Service, account, accessibility and content format stay as they are. The engine never touches the Keychain.
2. **The engine saves every renewal at once.** `Scripts/engine-integrity.py` sets the save delay to zero. A NOTICE names the changed cookies without their values.
3. **One configuration per engine.** The local WebDAV engine keeps `rclone.conf`, the Finder engine uses `rclone-mount.conf`. The app looks at the file once a second, and once more before it deletes it when the engine has stopped. If the engine was killed in the middle of a save, the newest whole file that it has left counts. All of them are removed.
4. **One merged login.** For each engine the app compares the file with what that engine had before, takes the values that are new or different, and merges them with the code that the save-share entry already uses. When two sources renew the same name, the later write wins. A name that disappears or becomes empty is not removed. Renewals received by save-share reads and writes go the same way, and a renewal from an engine reaches an open save-share entry without restarting its work.
5. **Failure keeps the old login.** A background save only updates the existing item, it never creates one. After an ordinary error it is tried again once after a minute, when an engine stops and when the app quits, also if another save is still under way then. A further renewal starts this over. If macOS refuses or the user cancels, there is no further attempt until the user asks for one. Only one save runs at a time. While one waits for a system prompt, signing in, replacing the account and signing out are refused with an explanation, because a save that finishes late could otherwise overwrite the new login.
6. **No restart.** A renewal never stops or restarts an engine. The running engine already uses it; the other one gets it at its next start.
7. **Say when a new sign-in is needed.** When Quark refuses the login, the window and the menu bar say that it has expired instead of "signed in". This stays when the engine has stopped, until there is a new sign-in, the WebDAV engine has listed the drive with it, or a running engine gets a renewal. If a value of the refused login has been replaced in the app since, the refusal does not count once its engine has stopped. Separately, the engine measures how fast content arrives while a read is waiting for it: below 200 KB/s over a minute of waiting it writes a NOTICE, and another one after recovery (two windows in a row at 300 KB/s or more). The app then suggests scanning the QR code again if the official app is fast. This is a hint from the speed alone.

## Limits and safety

- No new kind of request, no additional request, no change to any request header or client identity.
- The login is written to no log, argument or error text. In memory the app keeps the merged login in the form that the engine's configuration uses. It is turned into plain text only while a renewal is merged, saved or handed to an open save-share entry, which already holds it in plain text. The conversion is rclone's reversible obscuring, not encryption; the file stays readable by the current user only.
- File times decide which renewal is later. If one engine renews the same name twice within a second, only the last value is seen. All changes that are found at one look get the time of the file: if both engines renew the same name within a second and one of them then renews another name too, the older value of the first name can win. The next renewal corrects that.
- The speed is measured from finished reads of ranges of 1 MiB and more. A read that gets nothing at all counts only when it ends. The limit of 200 KB/s is approximate.
- A refusal that only the save-share entry sees is reported to the player, not in the window.
- A login that Quark has refused is not merged. Only the answer of the service itself counts as that: the content host also answers 401 when a download link is too old, and the engine then asks for a new link.

## Alternatives

- *The engine reports each renewal over a local socket:* faster than looking once a second, but adds a second local interface and its authentication for values that change rarely.
- *The engine writes the Keychain:* gives a second program access to the item and needs a new permission from the user.
- *Restart the engine with the new login:* interrupts playback for no gain, since the engine that received the renewal already uses it.
