#!/usr/bin/env bash
# Thunderbird MBOX Mover for Linux v1.9.1
# Made by Douglas Sanches
# Requires Python 3 (standard library only); TUI uses curses.
set -euo pipefail
command -v python3 >/dev/null 2>&1 || { echo 'ERROR: Python 3 is required.' >&2; exit 1; }
exec python3 - "$@" <<'TB_MBOX_MOVER_PY'
import datetime
import configparser
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid
import stat
import signal
import curses
import threading
import time
import traceback
import fcntl
import errno
from contextlib import contextmanager
# Python le este programa pelo heredoc. Restaurar a entrada do terminal
# permite usar o painel curses sem precisar de um segundo arquivo .py.
if not os.isatty(0) and os.isatty(1):
    try:
        devtty = os.open('/dev/tty', os.O_RDONLY)
        os.dup2(devtty, 0)
        os.close(devtty)
    except OSError:
        pass

MiB = 1024 ** 2
GiB = 1024 ** 3


def fmt_size(n):
    return f"{n / GiB:.2f} GiB" if n >= GiB else f"{n / MiB:.1f} MiB"


def fail(msg):
    print(f"\nERROR: {msg}", file=sys.stderr)
    raise SystemExit(1)


def ask(msg, allowed):
    # Python recebe o programa via stdin; ler perguntas explicitamente no terminal.
    try:
        with open('/dev/tty', 'r', encoding='utf-8') as tty:
            print(msg, end='', flush=True)
            return tty.readline().strip().lower()
    except OSError:
        fail('Run this app in an interactive terminal (not through a pipe).')


def ask_path(msg):
    """Read a path without lowercasing case-sensitive directory names."""
    try:
        with open('/dev/tty', 'r', encoding='utf-8') as tty:
            print(msg, end='', flush=True)
            return tty.readline().strip().strip('"')
    except OSError:
        fail('Run this app in an interactive terminal (not through a pipe).')


def is_under(path, root):
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def resolve_pref_path(prefvalue, profile):
    if not isinstance(prefvalue, str) or not prefvalue:
        return None
    if prefvalue.startswith('[ProfD]'):
        return (profile / prefvalue[len('[ProfD]'):].lstrip('/\\')).resolve()
    p = Path(prefvalue).expanduser()
    return p.resolve() if p.is_absolute() else None


def parse_prefs(profile):
    p = profile / 'prefs.js'
    if not p.is_file():
        fail(f'Profile has no prefs.js: {profile}')
    prefs = {}
    pattern = re.compile(r'^\s*user_pref\("((?:\\.|[^"\\])*)",\s*(.*?)\);\s*$')
    with p.open('r', encoding='utf-8', errors='replace') as f:
        for line in f:
            m = pattern.match(line)
            if not m:
                continue
            try:
                k = json.loads('"' + m.group(1) + '"')
                v = json.loads(m.group(2))
            except (ValueError, TypeError):
                continue
            prefs[k] = v
    return prefs


def find_profiles():
    """Discover all profile locations. Never select a profile for the user.

    Read profiles.ini first, then inspect known paths and perform a bounded
    read-only search of HOME to support portable/custom Thunderbird installs.
    """
    home = Path.home()
    bases = [
        home / '.thunderbird',
        home / '.mozilla-thunderbird',
        home / '.config/thunderbird',
        home / '.config/Thunderbird',
        home / '.local/share/thunderbird',
        home / '.local/share/Thunderbird',
        home / 'snap/thunderbird/common/.thunderbird',
        home / 'snap/thunderbird/current/.thunderbird',
        home / 'snap/thunderbird/common/.mozilla-thunderbird',
        home / 'snap/thunderbird/current/.mozilla-thunderbird',
        home / 'snap/thunderbird/common/Thunderbird',
        home / '.var/app/org.mozilla.Thunderbird/.thunderbird',
        home / '.var/app/org.mozilla.Thunderbird/config/thunderbird',
        home / '.var/app/org.mozilla.Thunderbird/data/thunderbird',
    ]
    for envname in ('SNAP_USER_COMMON', 'SNAP_USER_DATA', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME'):
        if os.environ.get(envname):
            entry = Path(os.environ[envname]).expanduser()
            bases.extend([entry / '.thunderbird', entry / 'thunderbird', entry / 'Thunderbird'])
    profiles, seen, defaults = [], set(), set()

    def add(path):
        try:
            resolved = path.expanduser().resolve()
            if resolved.is_dir() and (resolved / 'prefs.js').is_file() and resolved not in seen:
                seen.add(resolved)
                profiles.append(resolved)
        except (OSError, RuntimeError):
            return

    for base in dict.fromkeys(bases):
        try:
            if not base.is_dir():
                continue
            add(base)
            ini = base / 'profiles.ini'
            if ini.is_file():
                parser = configparser.ConfigParser(interpolation=None)
                try:
                    parser.read(ini, encoding='utf-8-sig')
                    for section in parser.sections():
                        if section.startswith('Profile') and parser.has_option(section, 'Path'):
                            v = parser.get(section, 'Path').replace('\\', '/')
                            candidate = (base / v if parser.get(section, 'IsRelative', fallback='1') != '0'
                                         else Path(v)).expanduser().resolve()
                            add(candidate)
                            if parser.get(section, 'Default', fallback='0') == '1':
                                defaults.add(candidate)
                        elif section.startswith('Install') and parser.has_option(section, 'Default'):
                            v = parser.get(section, 'Default').replace('\\', '/')
                            defaults.add((base / v).resolve())
                except (OSError, configparser.Error, ValueError):
                    pass
            for folder in (base, base / 'Profiles'):
                if folder.is_dir():
                    for d in folder.iterdir():
                        if d.is_dir():
                            add(d)
        except (OSError, RuntimeError):
            continue

    # A portable or custom installation may live anywhere under HOME.
    # We never traverse outside HOME or descend through symlinks.
    # Bound the walk so large mailboxes, caches, games and dependencies
    # cannot make startup appear frozen.
    skip = {'.cache', '.git', '.trash', 'trash', 'node_modules', '.npm',
            '.cargo', '.rustup', '.steam', 'steam', 'steamapps',
            '.local/share/Trash', 'venv', '.venv', '__pycache__',
            'ImapMail', 'Mail', 'cache2', 'storage', 'extensions', 'backups'}
    visited = 0
    try:
        for folder, dirs, files in os.walk(home, topdown=True, followlinks=False):
            visited += 1
            if 'prefs.js' in files:
                candidate = Path(folder)
                if any('thunderbird' in piece.lower() for piece in candidate.parts):
                    add(candidate)
                else:
                    try:
                        with (candidate / 'prefs.js').open('r', encoding='utf-8', errors='replace') as f:
                            if any('mail.server.' in ln or 'mail.accountmanager.' in ln for ln in f):
                                add(candidate)
                    except OSError:
                        pass
            depth = len(Path(folder).relative_to(home).parts)
            if depth >= 8 or visited >= 15000:
                dirs[:] = []
                if visited >= 15000:
                    break
            else:
                dirs[:] = [d for d in dirs if d not in skip and
                           not (Path(folder) / d).is_symlink() and
                           not d.startswith('.tb-moving-')]
    except (OSError, ValueError):
        pass
    profiles.sort(key=lambda path: (path not in defaults, str(path).casefold()))
    return profiles


def pick_profile(args):
    if args.profile:
        p = Path(args.profile).expanduser().resolve()
        if not p.is_dir() or not (p / 'prefs.js').is_file():
            fail(f'Not a valid Thunderbird profile: {p}')
        return p
    profiles = find_profiles()
    if not profiles:
        fail('No Thunderbird profile found. Use the profile menu to enter a custom path.')
    if len(profiles) == 1:
        return profiles[0]
    print('\nProfiles found:')
    for n, p in enumerate(profiles, 1):
        print(f'  {n:2}) {p}')
    while True:
        ans = ask('Profile number (or q to quit): ', None)
        if ans == 'q':
            raise SystemExit(0)
        if ans.isdigit() and 1 <= int(ans) <= len(profiles):
            return profiles[int(ans)-1]
        print('Invalid selection.')


def pref_server_path(prefs, sid, profile):
    for ending in ('directory-rel', 'directory'):
        val = prefs.get(f'mail.server.{sid}.{ending}')
        path = resolve_pref_path(val, profile)
        if path:
            return path
    return None


def accounts_from_prefs(prefs, profile):
    servers = sorted({m.group(1) for k in prefs if (m := re.match(r'^mail\.server\.(server\d+)\.type$', k))},
                     key=lambda n: int(n[6:]))
    accounts = []
    for sid in servers:
        if prefs.get(f'mail.server.{sid}.type') != 'imap':
            continue
        host = prefs.get(f'mail.server.{sid}.hostname', '(sem servidor)')
        user = prefs.get(f'mail.server.{sid}.userName', '(sem usuario)')
        name = prefs.get(f'mail.server.{sid}.name', '')
        path = pref_server_path(prefs, sid, profile)
        store = prefs.get(f'mail.server.{sid}.storeContractID', '')
        accounts.append(dict(sid=sid, host=str(host), user=str(user), name=str(name),
                             path=path, store=str(store)))
    return accounts


def local_root_from_prefs(prefs, profile):
    sid = prefs.get('mail.accountmanager.localfoldersserver')
    if isinstance(sid, str):
        root = pref_server_path(prefs, sid, profile)
        if root:
            if 'maildirstore' in str(prefs.get(f'mail.server.{sid}.storeContractID', '')).lower():
                fail('Local Folders uses Maildir. This app supports MBOX only.')
            if not is_under(root, profile):
                fail(f'Local Folders is outside the profile: {root}. Operation blocked.')
            return root
    return (profile / 'Mail' / 'Local Folders').resolve()


def thunderbird_active(profile):
    """Check the *actual kernel lock*, not stale Thunderbird lock filenames.

    Linux Thunderbird generally retains .parentlock after exit, sometimes
    together with a stale 'lock' symlink. Existence is NOT proof of an active
    session. An active fcntl lock, on the other hand, is a reason to block.
    """
    lock_path = profile / '.parentlock'
    try:
        fd = os.open(lock_path, os.O_RDWR | getattr(os, 'O_NOFOLLOW', 0))
    except FileNotFoundError:
        return False
    except OSError:
        # Unable to check a suspicious lock safely: fail closed.
        return True
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return True
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (OSError, BlockingIOError):
            return True
        else:
            fcntl.lockf(fd, fcntl.LOCK_UN)
            return False
    finally:
        os.close(fd)


@contextmanager
def protect_profile(profile):
    """Hold a POSIX profile lock until move/rollback finishes.

    Do not delete .parentlock or the 'lock' symlink: their presence can be
    benign and removing them can interfere with Thunderbird's lock protocol.
    """
    lock_path = profile / '.parentlock'
    flags = os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0)
    fd = os.open(lock_path, flags, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise RuntimeError('The Thunderbird profile lock is not a regular file.')
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (OSError, BlockingIOError) as ex:
            raise RuntimeError('Thunderbird is holding an active lock on this profile.') from ex
        try:
            yield
        finally:
            fcntl.lockf(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def safe_label(account):
    identity = account['user']
    if identity.startswith('('):
        identity = account['host']
    # Nomes amigaveis, mas nunca com separadores, controles ou nomes ocultos.
    identity = re.sub(r'[\\/\x00-\x1f\x7f<>:"|?*]+', '_', identity)
    identity = identity.strip(' .')[:115]
    if not identity:
        identity = account['sid']
    # Inclui server ID para evitar colisao de contas com mesmo login.
    return f'IMAP Archive - {identity} - {account["sid"]}'


def check_source(root, profile):
    """Read-only MBOX inventory. Never infer 'INDEX ONLY' from a stale directory listing."""
    import unicodedata
    imap_root = (profile / 'ImapMail').resolve()
    if not root:
        return None, ['IMAP directory not registered in prefs.js.']
    if not is_under(root, imap_root) or root == imap_root:
        return None, [f'Path is outside ImapMail or invalid: {root}']
    if not root.is_dir():
        return None, [f'Directory does not exist: {root}']
    if root.is_symlink() or any(p.is_symlink() for p in (root, *root.parents) if is_under(p, profile)):
        return None, [f'IMAP storage directory contains a symbolic link: {root}']

    files, problems, warnings = [], [], []
    total, msfs_seen = 0, 0
    missing_parents, missing_mailboxes = [], []
    index_candidates, parent_candidates = [], []
    included = set()

    def add_file(entry, rel):
        nonlocal total
        if rel in included:
            return
        try:
            if entry.is_symlink() or not entry.is_file():
                problems.append(f'Not a regular MBOX file: {entry}')
                return
            size = entry.stat(follow_symlinks=False).st_size
        except OSError as ex:
            problems.append(f'Unable to inspect file metadata {entry}: {ex}')
            return
        included.add(rel)
        files.append((entry, rel, size))
        total += size

    def recurse(folder, rel):
        nonlocal msfs_seen
        try:
            entries = sorted(folder.iterdir(), key=lambda p: p.name.casefold())
        except OSError as e:
            problems.append(f'Unable to read {folder}: {e}')
            return
        names = {e.name for e in entries}
        for entry in entries:
            if entry.is_symlink():
                problems.append(f'Symbolic link not permitted: {entry}')
                continue
            if entry.is_dir():
                if entry.name == '.mozmsgs':
                    continue
                if entry.name.endswith('.sbd'):
                    parent = entry.name[:-4]
                    parent_candidates.append((rel / parent, rel / entry.name))
                    recurse(entry, rel / entry.name)
                elif entry.name.lower() in ('cur', 'new', 'tmp') or (entry / 'cur').exists():
                    problems.append(f'Possible Maildir, unsupported: {entry}')
                else:
                    problems.append(f'Unknown directory: {entry} (check storage format)')
                continue
            if not entry.is_file():
                problems.append(f'Special file type not supported: {entry}')
                continue
            if entry.name.endswith('.msf'):
                msfs_seen += 1
                index_candidates.append((rel / entry.name[:-4], rel / entry.name))
                continue
            if entry.name in ('msgFilterRules.dat', 'filterlog.html', 'rules.dat',
                              'popstate.dat', 'panacea.dat', 'folderCache.json') or entry.name.startswith('.'):
                continue
            if entry.name.endswith('.sbd'):
                problems.append(f'Unexpected .sbd file: {entry}')
                continue
            indexed = (entry.name + '.msf') in names
            if not indexed and Path(entry.name).suffix:
                warnings.append(f'SKIPPED unknown unindexed file: {rel / entry.name}')
                continue
            if not indexed:
                warnings.append(f'UNINDEXED MBOX CANDIDATE (not content-verified): {rel / entry.name}')
            add_file(entry, rel / entry.name)

    recurse(root, Path())

    # Examine .msf names AFTER indexing all files. Recheck the filesystem for
    # data created during an inventory (Thunderbird may still be synchronizing).
    # Never create an empty placeholder at a path which actually has MBOX data.
    def similar_name(path):
        try:
            requested = unicodedata.normalize('NFC', path.name).casefold()
            matches = [p for p in path.parent.iterdir()
                       if unicodedata.normalize('NFC', p.name).casefold() == requested
                       and p.name != path.name]
            return matches
        except OSError:
            return []

    for rel, index_rel in dict.fromkeys(index_candidates):
        mailbox = root / rel
        child_container = root / Path(str(rel) + '.sbd')
        try:
            if mailbox.is_file():
                if rel not in included:
                    add_file(mailbox, rel)
                    warnings.append(f'MBOX APPEARED DURING SCAN: {rel}; included after filesystem recheck.')
                continue
            if mailbox.exists() or mailbox.is_symlink():
                problems.append(f'Indexed MBOX path is not a regular file: {mailbox}')
                continue
            if child_container.is_dir():
                continue  # Empty parent marker is handled separately below.
            similar = similar_name(mailbox)
            if similar:
                warnings.append(f'INDEX NAME MISMATCH: {index_rel} resembles '
                                f'{", ".join(repr(p.name) for p in similar)}; '
                                'existing MBOX will be moved under its actual name.')
                continue
        except OSError as ex:
            problems.append(f'Cannot recheck indexed folder {rel}: {ex}')
            continue
        missing_mailboxes.append(rel)
        warnings.append(f'INDEX ONLY: {index_rel} has no local MBOX at {mailbox}; '
                        'it may be empty or not downloaded.')

    for parent_rel, container_rel in dict.fromkeys(parent_candidates):
        parent_file = root / parent_rel
        try:
            if parent_file.is_file():
                if parent_rel not in included:
                    add_file(parent_file, parent_rel)
                continue
            if parent_file.exists() or parent_file.is_symlink():
                problems.append(f'Folder parent marker path is not a file: {parent_file}')
                continue
            similar = similar_name(parent_file)
            if similar:
                warnings.append(f'PARENT NAME MISMATCH: {container_rel} resembles '
                                f'{", ".join(repr(p.name) for p in similar)}; '
                                'empty marker will not be created.')
                continue
        except OSError as ex:
            problems.append(f'Cannot recheck folder parent {parent_rel}: {ex}')
            continue
        if parent_rel not in missing_mailboxes:
            missing_parents.append(parent_rel)
            warnings.append(f'Folder container needs empty MBOX marker: {parent_rel}')

    # Final guarantee: no placeholder can be scheduled for a real file or for
    # a mailbox included in the MOVE plan.
    for rel in dict.fromkeys(missing_parents + missing_mailboxes):
        if rel in included or (root / rel).is_file():
            problems.append(f'Inventory changed while scanning: {rel}; re-run the scan.')

    if not files and not missing_mailboxes and not missing_parents:
        problems.append('No MBOX files or missing folder markers found.')
    if not files:
        warnings.append('STRUCTURE ONLY: zero local message MBOX files exist. Empty placeholders will NOT contain emails.')
    files.sort(key=lambda item: str(item[1]).casefold())
    return dict(files=files, total=total, count=len(files), msfs=msfs_seen,
                warnings=warnings, missing_parents=missing_parents,
                missing_mailboxes=missing_mailboxes), problems


def ensure_safe_local(root, profile):
    if not is_under(root, profile):
        fail('Local Folders is outside the profile. Operation blocked.')
    if root.is_symlink():
        fail('Local Folders is a symbolic link. Operation blocked.')
    if not root.is_dir():
        fail(f'Local Folders storage directory does not exist: {root}')
    if not os.access(root, os.W_OK):
        fail(f'No write permission: {root}')


def fsync_dir(directory):
    # Em arquivos locais Linux, fsync do diretorio ajuda na durabilidade do rename.
    fd = os.open(directory, os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_journal(path, payload, replace=False):
    path.parent.mkdir(mode=0o700, exist_ok=True)
    if not replace:
        with path.open('x', encoding='utf-8') as f:
            os.chmod(path, 0o600)
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
    else:
        temp = path.with_name('.' + path.name + '.' + uuid.uuid4().hex + '.tmp')
        with temp.open('x', encoding='utf-8') as f:
            os.chmod(temp, 0o600)
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, path)
    fsync_dir(path.parent)


def pending_journals(profile):
    directory = profile / '.tb-imap-moves'
    if not directory.exists():
        return []
    journals = []
    for path in sorted(directory.glob('*.json')):
        try:
            data = json.loads(path.read_text(encoding='utf-8'))
        except Exception as ex:
            fail(f'Invalid journal {path}: {ex}. Do not move any files until this is resolved.')
        if data.get('status') == 'pending':
            journals.append((path, data))
    return journals


def remove_empty_tree(tree):
    if not tree.exists():
        return
    for d in sorted((p for p in tree.rglob('*') if p.is_dir()),
                    key=lambda x: len(x.parts), reverse=True):
        d.rmdir()  # Se aparecer algo estranho, falha de modo seguro.
    tree.rmdir()


def rollback(journal_path, data, log=print):
    stage = Path(data['stage'])
    target_dir = Path(data['target_dir'])
    marker = Path(data['marker'])
    # Nunca remove algo potencialmente alterado pelo usuario.
    if stage.exists() and target_dir.exists():
        raise RuntimeError('Both staging and final destination exist. Manual inspection required.')
    for entry in reversed(data['files']):
        source = Path(entry['source'])
        rel = Path(entry['relative'])
        candidate = (target_dir if target_dir.exists() else stage) / rel
        if source.exists():
            if candidate.exists():
                raise RuntimeError(f'Source and destination both exist: {rel}; manual review required.')
            continue
        if not candidate.is_file() or candidate.is_symlink():
            raise RuntimeError(f'Moved file not found for recovery: {candidate}')
        st = candidate.stat()
        if (st.st_dev, st.st_ino, st.st_size) != (entry['dev'], entry['ino'], entry['bytes']):
            raise RuntimeError(f'File changed; unsafe to restore: {candidate}')
        source.parent.mkdir(parents=True, exist_ok=True)
        os.rename(candidate, source)
        log(f'  RESTORED: {rel}')
    if marker.exists():
        if not marker.is_file() or marker.is_symlink() or marker.stat().st_size != 0:
            raise RuntimeError(f'Folder marker has changed: {marker}')
        marker.unlink()
    for relname in data.get('created_markers', []):
        for tree in (stage, target_dir):
            candidate = tree / relname
            if candidate.exists() or candidate.is_symlink():
                if candidate.is_symlink() or not candidate.is_file() or candidate.stat().st_size:
                    raise RuntimeError(f'Generated folder marker changed; manual inspection required: {candidate}')
                candidate.unlink()
    for d in (stage, target_dir):
        if d.exists():
            remove_empty_tree(d)
    data['status'] = 'rolled_back'
    data['recovered_at'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    write_journal(journal_path, data, replace=True)
    log('  RECOVERY COMPLETE. MBOX files restored to their original IMAP cache paths.')


def transfer(account, source_info, local_root, profile, dry_run, progress=None, silent=False, locked=False):
    def announce(message):
        if progress is not None:
            progress(message=message)
        elif not silent:
            print(message, flush=True)

    label = safe_label(account)
    marker = local_root / label
    target_dir = local_root / (label + '.sbd')
    if marker.exists() or target_dir.exists() or marker.is_symlink() or target_dir.is_symlink():
        announce(f'  SKIPPED: destination exists, never overwrite: {label}')
        return False
    destdev = local_root.stat().st_dev
    # Exige MESMO filesystem: os.rename nao fara copia oculta, nem para NAS.
    for src, rel, size in source_info['files']:
        st = src.stat(follow_symlinks=False)
        if not stat.S_ISREG(st.st_mode) or st.st_dev != destdev:
            announce(f'  BLOCKED: different filesystem or special file: {rel}')
            return False
        # Read access on an MBOX is NOT required for an atomic rename.
        # The filesystem enforces the relevant parent-directory permissions.
        # A failed rename triggers rollback of this account's transaction.
    if dry_run:
        announce(f'  DRY RUN: would move {source_info["count"]} MBOX files to {label}')
        announce('  No duplication; IMAP server unchanged.')
        return True
    if not locked and thunderbird_active(profile):
        announce('  BLOCKED: Thunderbird is open or the profile is locked.')
        return False
    transid = uuid.uuid4().hex
    stage = local_root / ('.tb-moving-' + transid)
    journal_path = profile / '.tb-imap-moves' / (transid + '.json')
    files = []
    for src, rel, size in source_info['files']:
        st = src.stat(follow_symlinks=False)
        files.append(dict(source=str(src), relative=str(rel), bytes=st.st_size,
                          dev=st.st_dev, ino=st.st_ino, mtime_ns=st.st_mtime_ns))
    data = dict(version=1, status='pending',
                started_at=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                profile=str(profile), account=account['user'], host=account['host'],
                server_id=account['sid'], stage=str(stage), marker=str(marker),
                target_dir=str(target_dir), files=files,
                created_markers=[str(rel) for rel in dict.fromkeys(source_info.get('missing_parents', []) + source_info.get('missing_mailboxes', []))],
                notice='Movimento local. NAO remove mensagens do IMAP remoto. '
                       'Continuing IMAP sync may download the original messages again.')
    try:
        write_journal(journal_path, data)
        stage.mkdir(mode=0o700)
        bytes_done = 0
        for i, entry in enumerate(files, 1):
            src = Path(entry['source'])
            dest = stage / entry['relative']
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            st = src.stat(follow_symlinks=False)
            if ((st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)
                    != (entry['dev'], entry['ino'], entry['bytes'], entry['mtime_ns'])):
                raise RuntimeError(f'Source changed after inventory: {src}')
            if progress is not None:
                progress(current=str(entry['relative']), phase='Renaming MBOX (without copying bytes)')
            else:
                announce(f'    [{i}/{len(files)}] moving {entry["relative"]} ({fmt_size(entry["bytes"])})')
            os.rename(src, dest)
            new = dest.stat(follow_symlinks=False)
            if (new.st_dev, new.st_ino, new.st_size) != (entry['dev'], entry['ino'], entry['bytes']):
                raise RuntimeError(f'File identity check failed: {dest}')
            if progress is not None:
                bytes_done += entry['bytes']
                progress(done=i, moved_bytes=bytes_done,
                         current=str(entry['relative']), phase='Moving MBOX files')
        for rel in dict.fromkeys(source_info.get('missing_parents', []) + source_info.get('missing_mailboxes', [])):
            empty_parent = stage / rel
            empty_parent.parent.mkdir(parents=True, exist_ok=True)
            with empty_parent.open('xb') as f:
                f.flush()
                os.fsync(f.fileno())
        if progress is not None:
            progress(phase='Publishing archive under Local Folders')
        # Visibilidade atomica da pasta apos TODOS os MBOX chegarem ao destino.
        os.rename(stage, target_dir)
        fsync_dir(local_root)
        fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(fd)
        fsync_dir(local_root)
        if progress is not None:
            progress(phase='Saving recovery journal')
        data['status'] = 'completed'
        data['completed_at'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        write_journal(journal_path, data, replace=True)
        announce(f'  OK: {len(files)} MBOX moved, {fmt_size(source_info["total"])} without copying data; empty folder placeholders contain NO emails.')
        announce('  NOTE: IMAP server unchanged. Inspect offline before reconnecting.')
        if progress is not None:
            progress(phase='Completed', done=len(files), moved_bytes=source_info['total'])
        return True
    except (Exception, KeyboardInterrupt) as ex:
        announce(f'  ERROR: {ex}. Attempting rollback...')
        if progress is not None:
            progress(phase='Error: attempting to restore files')
        if journal_path.exists():
            try:
                rollback(journal_path, data, log=announce)
            except Exception as rollback_error:
                announce(f'  WARNING: rollback incomplete: {rollback_error}')
                announce(f'  CLOSE Thunderbird and select Recovery from the menu. Journal: {journal_path}')
        return False


def recover_transactions(profile):
    active = pending_journals(profile)
    if not active:
        print('No pending transactions found.')
        return
    if thunderbird_active(profile):
        fail('Close Thunderbird before recovery.')
    for path, data in active:
        print(f'\nPending transaction: {data.get("account")} ({len(data["files"])} files)')
        print(f'  Staging path: {data["stage"]}')
        confirm = ask('  Type RESTORE to undo this local move, or P to skip: ', None)
        if confirm == 'restore':
            try:
                with protect_profile(profile):
                    rollback(path, data)
            except Exception as ex:
                print(f'  RECOVERY FAILED: {ex}', file=sys.stderr)
        else:
            print('  Skipped.')



# Visualizacao em terminal, estilo monitor de recursos, sem dependencias extras.
def panel_text(scr, y, x, value, color=0, bold=False):
    h, w = scr.getmaxyx()
    if y < 0 or y >= h or x >= w - 1:
        return
    value = str(value).replace('\n', ' ').replace('\r', ' ')
    if x < 0:
        value, x = value[-x:], 0
    maxlen = w - x - 1
    try:
        scr.addnstr(y, x, value, maxlen,
                    (curses.color_pair(color) if curses.has_colors() else 0) |
                    (curses.A_BOLD if bold else 0))
    except curses.error:
        pass


def box_line(scr, y, text='', color=0):
    h, w = scr.getmaxyx()
    if y >= h:
        return
    if text:
        panel_text(scr, y, 2, text, color)
    else:
        panel_text(scr, y, 1, '-' * max(1, w - 3), color)


def panel_bar(ratio, cells):
    ratio = min(1, max(0, ratio))
    fill = round(ratio * cells)
    return '[' + '#' * fill + '.' * (cells - fill) + ']'


def panel_common(scr, profile, pos, total, mode, title):
    scr.erase()
    h, w = scr.getmaxyx()
    scr.border()
    panel_text(scr, 1, 2, ' THUNDERBIRD  MBOX MOVER  /  IMAP  ->  LOCAL FOLDERS ', 2, True)
    panel_text(scr, 2, 2, f'PROFILE: {profile.name}', 3)
    box_line(scr, 3)
    panel_text(scr, 4, 2, f'ACCOUNT {pos}/{total}   |   {mode}', 4, True)
    panel_text(scr, 5, 2, title, 0, True)
    if h > 10:
        box_line(scr, h - 4)
    panel_text(scr, h - 2, 2, 'Made by Douglas Sanches | Same-volume rename | IMAP server unchanged', 3)


def dialog(scr, title, lines, choices):
    while True:
        scr.erase()
        h, w = scr.getmaxyx()
        if h < 20 or w < 68:
            scr.addstr(0, 0, 'Terminal too small: resize to at least 68x20.')
            scr.refresh()
            time.sleep(.5)
            continue
        scr.border()
        panel_text(scr, 1, 2, ' THUNDERBIRD MBOX MOVER   |   Made by Douglas Sanches ', 2, True)
        box_line(scr, 3)
        panel_text(scr, 4, 2, title, 4, True)
        for idx, line in enumerate(lines[:h-11]):
            panel_text(scr, 6 + idx, 2, line)
        box_line(scr, h-5)
        panel_text(scr, h-3, 2, choices, 2, True)
        scr.refresh()
        key = scr.getch()
        if key in (ord('q'), ord('Q'), 27):
            return 'q'
        if key in (ord('p'), ord('P')):
            return 'p'
        if key in (ord('m'), ord('M')):
            return 'm'


def confirm_move(scr):
    typed = ''
    while True:
        scr.erase()
        h,w = scr.getmaxyx()
        if h < 17 or w < 68:
            scr.addstr(0,0,'Resize the terminal to at least 68x20.')
            scr.refresh()
            time.sleep(.5)
            continue
        scr.border()
        panel_text(scr, 1, 2, ' SAFETY CONFIRMATION ', 4, True)
        box_line(scr, 3)
        lines = [
            'The app will MOVE MBOX files without creating copies.',
            'This is NOT a backup. Mail remains on the IMAP server.',
            'Thunderbird will rebuild .msf indexes when opened.',
            'Mail not fully downloaded cannot be archived this way.',
            '',
            'Type MOVE and press ENTER to authorize:',
        ]
        for i, line in enumerate(lines):
            panel_text(scr, 5+i, 3, line)
        panel_text(scr, 12, 3, '> ' + typed + '_', 2, True)
        panel_text(scr, h-3, 2, '[ESC] Cancel', 3)
        scr.refresh()
        key = scr.getch()
        if key in (27,):
            return False
        if key in (10,13,curses.KEY_ENTER):
            return typed == 'MOVE'
        if key in (curses.KEY_BACKSPACE,127,8):
            typed=typed[:-1]
        elif 32 <= key <= 126 and len(typed)<12:
            typed+=chr(key).upper()


def confirm_partial(scr, info):
    """Require explicit acknowledgement of index-only folders without downloaded data."""
    typed = ''
    examples = [str(x) for x in info['missing_mailboxes'][:5]]
    while True:
        scr.erase()
        h, w = scr.getmaxyx()
        if h < 20 or w < 68:
            scr.addstr(0, 0, 'Resize terminal to at least 68x20.')
            scr.refresh()
            time.sleep(.3)
            continue
        scr.border()
        panel_text(scr, 1, 2, ' INCOMPLETE LOCAL CACHE - EXPLICIT CONFIRMATION ', 4, True)
        box_line(scr, 3)
        messages = [
            f'{len(info["missing_mailboxes"])} folder(s) have .msf indexes but NO MBOX content.',
            'If these webmail folders are empty, creating empty MBOX files is correct.',
            'You will move ONLY the existing MBOX files on this computer.',
            'If they contain remote messages, those messages are NOT backed up.',
            '',
            *[f'  Not included: {item}' for item in examples],
            '',
            'Type PARTIAL and ENTER to accept these empty placeholders:',
        ]
        for i, line in enumerate(messages[:h-12]):
            panel_text(scr, 5+i, 3, line, 4 if i < 4 else 0)
        panel_text(scr, h-6, 3, '> ' + typed + '_', 2, True)
        panel_text(scr, h-3, 2, '[ESC] Cancel', 3)
        scr.refresh()
        key = scr.getch()
        if key == 27:
            return False
        if key in (10, 13, curses.KEY_ENTER):
            return typed == 'PARTIAL'
        if key in (curses.KEY_BACKSPACE, 127, 8):
            typed = typed[:-1]
        elif 32 <= key <= 126 and len(typed) < 12:
            typed += chr(key).upper()


def show_progress(scr, profile, account, ordinal, total, info, state, mutex, started):
    h, w = scr.getmaxyx()
    with mutex:
        snap = dict(state)
        snap['log'] = list(state['log'])
    panel_common(scr, profile, ordinal, total, 'MOVING', account['user']+' @ '+account['host'])
    done = snap['done']
    count = info['count']
    percentage = 100.0 * done / max(count, 1)
    duration = time.monotonic() - started
    idle = max(0, time.monotonic() - snap['last_advance'])
    if h < 20 or w < 68:
        panel_text(scr, 7, 2, f'Progress: {percentage:.1f}% ({done}/{count} files)')
        scr.refresh()
        return
    panel_text(scr, 7, 2, f'PROGRESS  {percentage:6.2f}%  |  {done}/{count} MBOX', 2, True)
    bar_width = min(w - 10, 60)
    panel_text(scr, 9, 3, panel_bar(done/max(count, 1), max(10, bar_width-2)), 2)
    panel_text(scr, 11, 2, f'Relocated data: {fmt_size(snap["bytes"])} / {fmt_size(info["total"])}', 0)
    panel_text(scr, 12, 2, f'Elapsed: {int(duration//60):02}:{int(duration%60):02}  |  {done/max(duration,.01):.1f} files/s')
    panel_text(scr, 13, 2, 'Stage: ' + snap['phase'], 4, True)
    if snap['current']:
        panel_text(scr, 14, 2, 'File: ' + snap['current'], 0)
    if h > 23:
        box_line(scr, 16)
        panel_text(scr, 17, 2, 'ACTIVITY', 2, True)
        available = h - 23
        for i, msg in enumerate(snap['log'][-available:]):
            panel_text(scr, 18+i, 3, msg, 3)
    pulse = '|/-\\'[int(duration*8)%4]
    if idle >= 10:
        panel_text(scr, h-6, 2, f'WARNING: {idle:.0f}s without a finished file. Slow I/O is possible.', 4, True)
    panel_text(scr, h-5, 2, f'{pulse} Dashboard active. Percentage counts completed files.', 2)
    scr.refresh()


def run_dashboard(scr, accounts, profile, local_root, dry_run):
    curses.curs_set(0)
    curses.noecho()
    curses.cbreak()
    if curses.has_colors():
        curses.start_color()
        curses.use_default_colors()
        curses.init_pair(1, curses.COLOR_WHITE, -1)
        curses.init_pair(2, curses.COLOR_CYAN, -1)
        curses.init_pair(3, curses.COLOR_WHITE, -1)
        curses.init_pair(4, curses.COLOR_YELLOW, -1)
    scr.keypad(True)
    moved = 0
    confirmed = False
    for pos, acc in enumerate(accounts, 1):
        if thunderbird_active(profile) and not dry_run:
            dialog(scr, 'BLOCKED', ['Thunderbird is open. Close it and try again.'], '[Q] Quit')
            return
        label = safe_label(acc)
        if (local_root / label).exists() or (local_root / (label + '.sbd')).exists():
            continue
        blocked = []
        if 'maildirstore' in acc['store'].lower():
            blocked.append('This account uses Maildir. Only MBOX is supported.')
        info, issues = check_source(acc['path'], profile)
        blocked.extend(issues)
        lines = [
            f'Account: {acc["user"]}',
            f'Host: {acc["host"]}   ({acc["sid"]})',
            f'MBOX: {info["count"] if info else 0}',
            f'Size: {fmt_size(info["total"]) if info else "--"}',
            f'Destination: Local Folders/{label}',
            '',
            'No message data will be copied; same filesystem required.',
            'Messages must already be downloaded completely.',
            'Remote IMAP messages are not deleted.',
        ]
        if info and info['files']:
            lines.append('')
            lines.append('Detected folders:')
            for _, rel, size in info['files'][:5]:
                mailbox = '/'.join(p[:-4] if p.endswith('.sbd') else p for p in rel.parts)
                lines.append(f'  {mailbox} ({fmt_size(size)})')
            if info['count'] > 5:
                lines.append(f'  ... and {info["count"] - 5} more')
        if blocked:
            lines += ['', 'ACCOUNT BLOCKED:'] + blocked[:4]
        elif info and info['missing_mailboxes']:
            lines += ['', f'PARTIAL LOCAL CACHE: {len(info["missing_mailboxes"])} index-only folders have NO MBOX.',
                      'EMPTY folders will be created; no missing emails can be recovered.',
                      'Press M only if you accept an INCOMPLETE local archive.']
        elif info and info['warnings']:
            lines += ['', 'WARNING: ' + info['warnings'][0]]
        choice = dialog(scr, f'ACCOUNT {pos}/{len(accounts)}  |  {"DRY RUN" if dry_run else "READY"}',
                        lines, '[M] Move  [P] Skip  [Q] Quit' if not blocked else '[P] Next  [Q] Quit')
        if choice == 'q':
            break
        if blocked or choice == 'p':
            continue
        if not dry_run and info and info['missing_mailboxes']:
            if not confirm_partial(scr, info):
                continue
        if not dry_run and not confirmed:
            if not confirm_move(scr):
                continue
            confirmed = True
        if dry_run:
            next_action = dialog(scr, 'DRY RUN', [f'Account {acc["user"]} eligible: {info["count"]} files.',
                                        'No changes were made.'], '[P] Next  [Q] Quit')
            moved += 1
            if next_action == 'q':
                break
            continue
        state = dict(done=0, bytes=0, phase='Preparing safety journal', current='', log=[], last_advance=time.monotonic())
        mutex = threading.Lock()
        result = dict(ok=False, exception=None)
        def update(**kwargs):
            with mutex:
                if 'done' in kwargs:
                    if kwargs['done'] > state['done']:
                        state['last_advance']=time.monotonic()
                    state['done']=kwargs['done']
                if 'moved_bytes' in kwargs:
                    state['bytes']=kwargs['moved_bytes']
                if 'phase' in kwargs:
                    state['phase']=kwargs['phase']
                if 'current' in kwargs:
                    state['current']=kwargs['current']
                if 'message' in kwargs:
                    state['log'].append(kwargs['message'])
                    state['log']=state['log'][-50:]
        def worker():
            try:
                with protect_profile(profile):
                    result['ok'] = transfer(acc, info, local_root, profile, False, progress=update, locked=True)
            except BaseException as ex:
                result['exception'] = str(ex)
                update(message=f'UNEXPECTED ERROR: {ex}', phase='Error')
        start=time.monotonic()
        job=threading.Thread(target=worker, daemon=False)
        job.start()
        scr.timeout(125)
        try:
            while job.is_alive():
                show_progress(scr, profile, acc, pos, len(accounts), info, state, mutex, start)
                scr.getch()  # atualiza spinner independentemente da quantidade de arquivos
            job.join()
            show_progress(scr, profile, acc, pos, len(accounts), info, state, mutex, start)
        finally:
            scr.timeout(-1)
        if result['ok']:
            moved += 1
            msg = ['Move completed. Original IMAP indexes were not moved.',
                   f'{info["count"]} files, {fmt_size(info["total"])} relocated.',
                   'Empty parent MBOX marker (touch equivalent) created.',
                   'Open Thunderbird OFFLINE to verify messages and attachments.']
        else:
            msg = ['Account was not completed.', result['exception'] or 'Consult the recovery journal.',
                   'Use Recovery from the menu if an operation was interrupted.']
        next_action = dialog(scr, 'RESULT', msg, '[P] Next  [Q] Quit')
        if next_action == 'q' or pending_journals(profile):
            break
    dialog(scr, 'SUMMARY', [f'Accounts {"simulated" if dry_run else "moved"}: {moved}',
                             'No messages were removed from the IMAP server.',
                             'If a transaction is pending, select Recovery in the main menu.',
                             'Inspect Local Folders while Thunderbird is offline.'], '[Q] Quit')


def dry_run_menu(profile, accounts, local_root):
    """Make read-only account-by-account dry runs explicit and interactive."""
    simulated, skipped = 0, 0
    print('\nDRY RUN: choose one account at a time. No files will be changed.')
    for pos, acc in enumerate(accounts, 1):
        print('\n' + '=' * 74)
        print(f'  ACCOUNT {pos}/{len(accounts)}: {acc["user"]} @ {acc["host"]}')
        info, issues = check_source(acc['path'], profile)
        label = safe_label(acc)
        if 'maildirstore' in acc['store'].lower():
            issues.append('Maildir is not supported.')
        if (local_root / label).exists() or (local_root / (label + '.sbd')).exists():
            issues.append('Archive destination already exists.')
        print(f'  IMAP folder: {acc["path"] or "not registered"}')
        print(f'  Destination: {local_root / (label + ".sbd")}')
        if info:
            print(f'  MBOX files: {info["count"]}  |  Size: {fmt_size(info["total"])}')
            if info['missing_mailboxes']:
                print(f'  WARNING: {len(info["missing_mailboxes"])} index-only folders are not included in this archive:')
                for item in info['missing_mailboxes']:
                    print(f'    INDEX ONLY: {item}')
            if info['missing_parents']:
                print(f'  Generated empty parent markers needed: {len(info["missing_parents"])}')
        if issues:
            for problem in issues:
                print(f'  BLOCKED: {problem}')
            prompt = '  [N] Next account  [Q] Back to menu: '
        else:
            prompt = '  [S] Simulate this account  [N] Skip  [Q] Back to menu: '
        while True:
            choice = ask(prompt, None)
            if choice in ('q', 'n', 's'):
                break
            print('  Invalid choice.')
        if choice == 'q':
            break
        if choice == 's' and not issues:
            simulated += 1
            print(f'  SIMULATED: would move {info["count"]} MBOX files ({fmt_size(info["total"])})')
            print('  Folder names:')
            for _, rel, size in info['files']:
                print(f'    {rel}  ({fmt_size(size)})')
            print('  No files changed. Thunderbird IMAP server is unchanged.')
        else:
            skipped += 1
    print('\n' + '=' * 74)
    print(f'  DRY RUN COMPLETED: {simulated} simulated, {skipped} skipped.')
    print('  No files were modified. Return to menu and select [3] to move.')
    ask('Press ENTER to return to menu...', None)


# Main menu: no command-line flags required.
def choose_profile():
    """Search and show all profiles; only a user selection can open one."""
    while True:
        print('\nSearching Thunderbird profiles (standard, Snap, Flatpak, portable)...', flush=True)
        profiles = find_profiles()
        print('\n' + '=' * 74)
        print('  THUNDERBIRD MBOX MOVER v1.9.1 | Made by Douglas Sanches')
        print('  DISCOVERED THUNDERBIRD PROFILES')
        print('=' * 74)
        if not profiles:
            print('  No profiles discovered automatically in your HOME folder.')
            print(f'  HOME: {Path.home()}')
            print('  [R] Scan again  [P] Enter custom profile path  [Q] Exit')
        else:
            for i, profile in enumerate(profiles, 1):
                try:
                    preferences = parse_prefs(profile)
                    accounts = accounts_from_prefs(preferences, profile)
                    description = ', '.join(a['user'] for a in accounts[:3])
                    if len(accounts) > 3:
                        description += f' (+{len(accounts) - 3})'
                    print(f'  [{i}] {profile}')
                    print(f'      {len(accounts)} IMAP account(s): {description or "none"}')
                except (OSError, ValueError) as e:
                    print(f'  [{i}] {profile}  (cannot inspect: {e})')
            print('  [R] Scan again  [P] Enter custom profile path  [Q] Exit')
        choice = ask('Choose a profile number: ', None)
        if choice == 'q':
            return None
        if choice == 'r':
            continue
        if choice == 'p':
            value = ask_path('Full Thunderbird profile path (folder containing prefs.js): ')
            chosen = Path(value).expanduser().resolve()
        elif choice.isdigit() and 1 <= int(choice) <= len(profiles):
            chosen = profiles[int(choice) - 1]
        else:
            print('Invalid selection.')
            continue
        if (chosen / 'prefs.js').is_file():
            return chosen
        print(f'Cannot read prefs.js in: {chosen}')


def list_accounts(profile, accounts, local_root):
    print('\n' + '=' * 74)
    print('  IMAP ACCOUNT INVENTORY (READ ONLY)')
    print(f'  Profile: {profile}')
    print(f'  Local Folders: {local_root}')
    print('=' * 74)
    for i, acc in enumerate(accounts, 1):
        info, issues = check_source(acc['path'], profile)
        name = safe_label(acc)
        taken = (local_root / name).exists() or (local_root / (name + '.sbd')).exists()
        print(f'  [{i}/{len(accounts)}] {acc["user"]} @ {acc["host"]} ({acc["sid"]})')
        print(f'    IMAP storage: {acc["path"] or "NOT REGISTERED"}')
        if info:
            print(f'    {info["count"]} MBOX | {fmt_size(info["total"])} | {info["msfs"]} indexes')
            for _, rel, size in info['files']:
                mailbox = '/'.join(part[:-4] if part.endswith('.sbd') else part
                                   for part in rel.parts)
                print(f'      FOLDER: {mailbox}  ({fmt_size(size)})')
            for warning in info['warnings']:
                print(f'    WARNING: {warning}')
        if 'maildir' in acc['store'].lower():
            issues.append('Account uses Maildir; only MBOX is supported.')
        if taken:
            issues.append('Archive destination already exists; will not overwrite.')
        for issue in issues:
            print(f'    BLOCKED: {issue}')
        if not issues:
            print('    READY')
    print('\nNo files were modified.')
    ask('Press ENTER to return to menu...', None)


def main():
    while True:
        profile = choose_profile()
        if profile is None:
            return
        prefs = parse_prefs(profile)
        accounts = accounts_from_prefs(prefs, profile)
        local_root = local_root_from_prefs(prefs, profile)
        if not accounts:
            print('No IMAP accounts configured in this profile. Select another profile.')
            continue
        print('Auto-scanning IMAP folders from Thunderbird preferences...')
        scan_folders = 0
        scan_bytes = 0
        for account in accounts:
            result, problems = check_source(account['path'], profile)
            if result:
                scan_folders += result['count']
                scan_bytes += result['total']
        print(f'Detected {len(accounts)} IMAP accounts, {scan_folders} local MBOX folders, '
              f'{fmt_size(scan_bytes)} of local cache data.')
        while True:
            print('\n' + '=' * 74)
            print('  THUNDERBIRD MBOX MOVER v1.9.1')
            print('  Made by Douglas Sanches')
            print('=' * 74)
            print(f'  Profile: {profile}')
            print(f'  Accounts: {len(accounts)}   Local Folders: {local_root}')
            print('')
            print('  [1] Scan accounts, folders and MBOX files (read only)')
            print('  [2] Dry run: review each account and simulate (no changes)')
            print('  [3] Move selected IMAP MBOX archives to Local Folders')
            print('  [4] Recover an interrupted move')
            print('  [5] Change profile')
            print('  [0] Exit')
            print('')
            print('  IMPORTANT: This does not delete messages on the IMAP server.')
            action = ask('Choose an option: ', None)
            if action == '0':
                return
            if action == '5':
                break
            if action == '1':
                list_accounts(profile, accounts, local_root)
                continue
            if action == '4':
                recover_transactions(profile)
                ask('Press ENTER to return to menu...', None)
                continue
            if action not in ('2', '3'):
                print('Invalid selection.')
                continue
            if pending_journals(profile):
                print('RECOVERY REQUIRED: a previous move is incomplete. Select [4].')
                continue
            dry_run = action == '2'
            if dry_run:
                dry_run_menu(profile, accounts, local_root)
                continue
            if not local_root.is_dir():
                print(f'BLOCKED: Local Folders path missing: {local_root}')
                continue
            if not dry_run:
                if thunderbird_active(profile):
                    print('BLOCKED: this profile has an active OS file lock, or its lock cannot be inspected.')
                    print('No files were modified. Check for leftover Thunderbird processes.')
                    continue
                ensure_safe_local(local_root, profile)
            if not sys.stdin.isatty() or not sys.stdout.isatty():
                print('The dashboard needs an interactive terminal.')
                continue
            try:
                curses.wrapper(lambda scr: run_dashboard(scr, accounts, profile, local_root, dry_run))
            except curses.error as ex:
                print(f'Dashboard error: {ex}. Use a terminal sized at least 68x20.')
            print('Back to menu. Pending transactions can be restored via [4].')


if __name__ == '__main__':
    main()

TB_MBOX_MOVER_PY
