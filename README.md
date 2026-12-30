# Thunderbird MBOX Mover

**Version 1.9.1** · **Made by Douglas Sanches** · Windows 11 & Linux

**GitHub repository:** `d-sanches/thunderbird-movebox`

A terminal-based utility to **move locally downloaded Thunderbird IMAP MBOX mailboxes** into **Local Folders** without duplicating large mailbox files on the same filesystem or volume.

> [!IMPORTANT]
> This tool moves **local files**, not emails on the IMAP server. It is **not a standalone backup**. Always verify that IMAP messages and attachments are fully downloaded, and maintain another independent copy before deleting or retiring the source account.

## Features

- Automatic detection of Thunderbird profiles, with **user-selected** profile and IMAP account.
- Account and local MBOX inventory before moving.
- Interactive **dry run** and explicit per-account confirmation.
- Same-volume rename operations to avoid duplicating mailbox contents.
- Preserves subfolder hierarchies and creates empty parent MBOX markers where required.
- Terminal progress, status messages, a recovery journal and recovery menu.
- Recognizes index-only (`.msf`) folders; cannot retrieve any missing messages from the server.
- Windows PowerShell and Linux Bash/Python implementations.

## Download / run

The source code is in [`windows/`](windows/) and [`linux/`](linux/). Use the corresponding archive attached to the GitHub **Releases** page when available.

### Windows 11

Requires the built-in **Windows PowerShell 5.1+**. Extract both files to the **same directory**, close Thunderbird, and double-click `START_Windows.cmd`.

```text
windows/
├── START_Windows.cmd
└── Thunderbird_MBOX_Mover_Windows.ps1
```

The launcher uses PowerShell's process-level execution-policy override for the script only; it does not change the system-wide policy. Administrator permissions are not normally required.

### Linux

Requires Bash and Python 3 (standard library, including `curses`). Run in a terminal with Thunderbird closed:

```bash
chmod +x Thunderbird_MBOX_Mover_Linux_v1.9.1.sh
./Thunderbird_MBOX_Mover_Linux_v1.9.1.sh
```

Standard profiles, selected custom locations, and common Snap/Flatpak Thunderbird layouts are discovered. You select the profile yourself.

## Typical workflow

1. In Thunderbird, configure **Synchronization & Storage** to download the desired messages and attachments for offline use, and allow synchronization to finish.
2. Ensure the local mailbox cache is complete. **Folder headers or `.msf` indexes alone are not evidence that bodies are downloaded.**
3. Close Thunderbird before moving files. Make a separate backup if possible.
4. Run **Scan / Inventory**, then **Dry Run**.
5. Select the IMAP account(s) you want to move and confirm. The utility relocates the locally stored MBOX files to **Local Folders**.
6. Open Thunderbird **offline**, open Local Folders and verify messages, subfolders and attachments. Thunderbird may take time to rebuild folder summaries (`.msf`).
7. Do not reconnect an IMAP account expecting its server-side messages to have been deleted. This tool does not delete from the server, and Thunderbird can download them again.

## Limitations and safety

- **MBOX only:** Thunderbird **Maildir** stores are not supported.
- **Same volume:** cross-volume moves are deliberately refused to avoid unexpected full-data copies.
- **Not loss-proof:** a filesystem rename does not verify an MBOX's integrity, downloaded completeness, or recoverability.
- **Offline cache:** local IMAP files may not contain all messages that are visible in Thunderbird.
- **Recovery:** unfinished operations must be handled through the built-in Recovery option. Never delete a pending journal or manually delete leftovers until the mailbox state is verified.
- **Index rebuilding:** creating empty MBOX parent files is supported; this utility does **not** force Thunderbird to rebuild every `.msf` automatically.
- **Platform testing:** the Windows v1.9.1 inventory fix has not been verified on a real Windows 11 machine in this release; Windows v1.9 worked in field testing. Test with a small, non-critical account first.

> This project is an independent utility and is **not affiliated with or endorsed by Mozilla or the Thunderbird project**.

## Documentation

Full standalone documentation with **English / Español / Português (BR)** language buttons:

[**Open the multilingual HTML README**](docs/Thunderbird_MBOX_Mover_README_v1.9.1.html) (download or open the file locally for the language switcher).

See [CHANGELOG.md](CHANGELOG.md) for release history and [SECURITY.md](SECURITY.md) for reporting guidance.

## Author and copyright

**Created:** November 2, 2026 · **Current release:** v1.9.1 (November 14, 2026) · **Numbered versions:** 11 (v1.0 through v1.9.1).

**Copyright © 2026 Douglas Sanches. All rights reserved.**

**Licensing:** This repository currently has **no public reuse license**. Publishing source on GitHub does not automatically grant permission to copy, modify, or redistribute it beyond GitHub's applicable terms. The author can add a license (for example, MIT) later. See [GitHub's licensing guide](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/licensing-a-repository).
