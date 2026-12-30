# Security and data safety

This tool modifies local Thunderbird mail storage directly. Please read before running it on a production profile.

- Make an independent backup of Thunderbird's profile where possible.
- Close Thunderbird before performing a move and verify it is not running in the background.
- Do not assume visible IMAP headers mean that complete messages and attachments are downloaded.
- Review the dry run and inspect the account source and Local Folders target before confirming.
- Do not remove `.tb-mbox-mover-journals` or other recovery records while a recovery is pending.
- Check migrated mailboxes while Thunderbird is **offline** before using or deleting the original account.
- Never post Thunderbird profiles, MBOX files, `prefs.js`, credentials, or unredacted account addresses in public issues.

## Reporting a vulnerability or data-loss bug

Avoid publishing sensitive mailbox data. If the bug involves account paths or logs, redact usernames, email addresses, server names and directory paths. Before filing a public issue, prepare a **synthetic profile** that reproduces the problem. If the issue risks data loss, stop using the affected operation until fixed.

This utility has no automatic telemetry, and it does not upload emails to GitHub.
