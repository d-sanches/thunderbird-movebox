# Changelog

This timeline documents numbered project iterations. Historical work took place in November 2026; earlier package versions are not all separate GitHub releases.

## [1.9.1] — 2026-11-14
- Additional MBOX existence check when `.msf` is present to reduce incorrect `INDEX ONLY` reports.
- Extra checks for case and Unicode name mismatches; avoid overwriting existing MBOX data with empty markers.
- Windows and Linux source plus multilingual HTML documentation packaged together.

## [1.9] — 2026-11-05
- Windows journal writing and recovery compatibility fixes after a failed transaction.
- Linux retained its independent journal and recovery implementation.

## [1.8] — 2026-11-05
- Stop reading mailbox contents solely to classify existing MBOX files.
- Improve empty-folder/parent-marker handling and index-only warnings.

## [1.7] — 2026-11-05
- More direct same-volume moves without content-read validation; error reporting and recovery refinements.

## [1.6] — 2026-11-05
- Windows account selection before per-account scanning; safer handling of unreadable files.

## [1.5] — 2026-11-05
- Gmail-style nested folders and `.msf`-only folder handling.

## [1.4] — 2026-11-05
- Linux stale Thunderbird profile-lock handling and clearer dry-run flow.

## [1.3] — 2026-11-02 to 2026-11-05
- Broader automatic Thunderbird profile discovery and explicit profile selection.

## [1.2] — 2026-11-02
- Profile discovery/menu iteration.

## [1.1] — 2026-11-02
- Automatic discovery of IMAP accounts and local MBOX folder inventory.

## [1.0] — 2026-11-02
- Initial Windows/Linux terminal utility with per-account selection, same-volume moves, progress and recovery.
