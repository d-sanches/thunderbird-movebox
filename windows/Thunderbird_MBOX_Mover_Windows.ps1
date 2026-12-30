# Thunderbird MBOX Mover for Windows 11 - Version 1.9.1
# Made by Douglas Sanches
# Native Windows PowerShell 5.1+. No Python required.
# IMPORTANT: This moves LOCAL, already downloaded MBOX files. It does NOT move
# messages on the IMAP server or prove that offline downloads are complete.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:AppName = 'THUNDERBIRD MBOX MOVER'
$script:Version = '1.9.1'
$script:Credit = 'Made by Douglas Sanches'
$script:Profile = $null
$script:Prefs = @{}
$script:Accounts = @()
$script:LocalRoot = $null
$script:LocalStoreBlocked = $false

# Kernel rename without MOVEFILE_COPY_ALLOWED: no hidden cross-volume copies.
# File.Move from .NET may copy across volumes; this intentionally will not.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;
public static class ExactVolumeRename {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, EntryPoint="MoveFileExW")]
    private static extern bool MoveFileEx(string oldName, string newName, uint flags);
    public static void Rename(string source, string destination) {
        if (!MoveFileEx(source, destination, 0)) {
            int error = Marshal.GetLastWin32Error();
            throw new Win32Exception(error, "Atomic rename failed (possibly different volume): " + source + " => " + destination);
        }
    }
}
'@

function Read-Choice([string]$prompt, [string[]]$valid) {
    while ($true) {
        $answer = (Read-Host $prompt).Trim().ToUpperInvariant()
        if ($valid -contains $answer) { return $answer }
        Write-Host ('  Choose: ' + ($valid -join ', ')) -ForegroundColor Yellow
    }
}

function Pause-Menu { [void](Read-Host 'Press ENTER to return to the menu') }
function Show-Header([string]$title) {
    Clear-Host
    $line = ('=' * 78)
    Write-Host $line -ForegroundColor DarkCyan
    Write-Host ('  ' + $script:AppName + '  v' + $script:Version) -ForegroundColor Cyan
    Write-Host ('  ' + $script:Credit) -ForegroundColor DarkGray
    Write-Host $line -ForegroundColor DarkCyan
    Write-Host ('  ' + $title) -ForegroundColor Yellow
    Write-Host $line -ForegroundColor DarkCyan
}

function Format-Size([long]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N2} GiB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MiB' -f ($bytes / 1MB)) }
    return ('{0:N0} bytes' -f $bytes)
}

function Test-Within([string]$path, [string]$root) {
    $full = [IO.Path]::GetFullPath($path).TrimEnd('\','/')
    $base = [IO.Path]::GetFullPath($root).TrimEnd('\','/')
    return $full.StartsWith(($base + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparse([string]$path, [string]$root) {
    # Under the SAME real profile without junctions/mountpoints/symlinks, a
    # File.Move is a same-volume metadata rename, not a copy to another disk.
    if (-not (Test-Within $path $root)) { throw "Path is outside the selected profile: $path" }
    $cursor = [IO.Path]::GetFullPath($path)
    $base = [IO.Path]::GetFullPath($root).TrimEnd('\','/')
    while ($cursor -and $cursor.Length -gt $base.Length) {
        if (Test-Path -LiteralPath $cursor) {
            $attrs = [IO.File]::GetAttributes($cursor)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Link, junction, or mountpoint is not allowed: $cursor"
            }
        }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
}

function Get-Profiles {
    # Read registered Thunderbird profiles and perform a bounded search in
    # the user's local directories. Finding profiles does NOT choose one.
    $found = New-Object 'System.Collections.Generic.List[string]'
    $defaults = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    $roots = New-Object 'System.Collections.Generic.List[string]'
    if ($env:APPDATA) { $roots.Add((Join-Path $env:APPDATA 'Thunderbird')) }
    if ($env:LOCALAPPDATA) { $roots.Add((Join-Path $env:LOCALAPPDATA 'Thunderbird')) }
    if ($env:USERPROFILE) {
        $roots.Add((Join-Path $env:USERPROFILE '.thunderbird'))
        $roots.Add((Join-Path $env:USERPROFILE 'Documents\Thunderbird'))
        $roots.Add((Join-Path $env:USERPROFILE 'Documents\ThunderbirdPortable'))
        $roots.Add((Join-Path $env:USERPROFILE 'AppData\Roaming\Thunderbird'))
    }
    $roots.Add($PSScriptRoot)

    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        $ini = Join-Path $root 'profiles.ini'
        if (Test-Path -LiteralPath $ini -PathType Leaf) {
            $section = ''
            $record = @{}
            $records = @()
            foreach ($line in [IO.File]::ReadAllLines($ini)) {
                $line = $line.Trim()
                if ($line -match '^\[(.+)\]$') {
                    if ($record.Count -gt 0) { $records += [pscustomobject]@{Name=$section; Data=$record} }
                    $section = $Matches[1]; $record = @{}
                } elseif ($line -match '^([^=]+)=(.*)$') {
                    $record[$Matches[1].Trim()] = $Matches[2].Trim()
                }
            }
            if ($record.Count -gt 0) { $records += [pscustomobject]@{Name=$section; Data=$record} }
            foreach ($item in $records) {
                if ($item.Name -match '^Profile\d+$' -and $item.Data.ContainsKey('Path')) {
                    $candidate = $item.Data['Path'].Replace('/','\')
                    if ($item.Data['IsRelative'] -ne '0') { $candidate = Join-Path $root $candidate }
                    try {
                        $candidate = [IO.Path]::GetFullPath($candidate)
                        if (Test-Path -LiteralPath (Join-Path $candidate 'prefs.js') -PathType Leaf) {
                            if (-not $seen.ContainsKey($candidate.ToLowerInvariant())) {
                                $found.Add($candidate); $seen[$candidate.ToLowerInvariant()] = $true
                            }
                            if ($item.Data['Default'] -eq '1') { $defaults.Add($candidate) }
                        }
                    } catch { }
                }
                if ($item.Name -match '^Install' -and $item.Data.ContainsKey('Default')) {
                    try { $defaults.Add([IO.Path]::GetFullPath((Join-Path $root $item.Data['Default'].Replace('/','\')))) } catch { }
                }
            }
        }
    }
    $queue = New-Object 'System.Collections.Queue'
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath $root -PathType Container) {
            $queue.Enqueue([pscustomobject]@{Path=$root; Depth=0})
        }
    }
    if ($env:USERPROFILE -and (Test-Path -LiteralPath $env:USERPROFILE -PathType Container)) {
        $queue.Enqueue([pscustomobject]@{Path=$env:USERPROFILE; Depth=0})
    }
    $visited = @{}
    $blocked = @('AppData', 'node_modules', '.git', '.cache', 'Cache', 'cache2',
        'ImapMail', 'Mail', 'storage', 'extensions', 'WindowsApps', 'Packages',
        'Steam', 'steamapps', 'Trash', 'Temp', '.nuget', '.vscode', 'venv')
    $count = 0
    while ($queue.Count -gt 0 -and $count -lt 12000) {
        $item = $queue.Dequeue()
        $key = $item.Path.ToLowerInvariant()
        if ($visited.ContainsKey($key)) { continue }
        $visited[$key] = $true; $count++
        try {
            $attrs = [IO.File]::GetAttributes($item.Path)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if (Test-Path -LiteralPath (Join-Path $item.Path 'prefs.js') -PathType Leaf) {
                $candidate = [IO.Path]::GetFullPath($item.Path)
                if (-not $seen.ContainsKey($candidate.ToLowerInvariant())) {
                    $found.Add($candidate); $seen[$candidate.ToLowerInvariant()] = $true
                }
            }
            if ($item.Depth -ge 8) { continue }
            foreach ($dir in @(Get-ChildItem -LiteralPath $item.Path -Directory -Force -ErrorAction Stop)) {
                if ($blocked -contains $dir.Name) { continue }
                if (($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $queue.Enqueue([pscustomobject]@{Path=$dir.FullName; Depth=($item.Depth+1)})
            }
        } catch { continue }
    }
    return @($found | Sort-Object -Unique | Sort-Object @{Expression={if ($defaults -contains $_) {0} else {1}}}, @{Expression={$_}})
}

function Parse-Prefs([string]$profile) {
    $prefs = @{}
    foreach ($line in [IO.File]::ReadLines((Join-Path $profile 'prefs.js'))) {
        if ($line -match '^\s*user_pref\("([^"\\]+)",\s*(.+)\);\s*$') {
            $key = $Matches[1]
            try { $prefs[$key] = ConvertFrom-Json -InputObject $Matches[2] -ErrorAction Stop }
            catch { continue }
        }
    }
    return $prefs
}

function Pref-Value([string]$key, $fallback = '') {
    if ($script:Prefs.ContainsKey($key)) { return $script:Prefs[$key] }
    return $fallback
}

function Get-PrefPath([string]$sid) {
    $rel = Pref-Value "mail.server.$sid.directory-rel"
    if ($rel -is [string] -and $rel.StartsWith('[ProfD]')) {
        $tail = $rel.Substring(7).TrimStart('/','\').Replace('/', '\')
        return [IO.Path]::GetFullPath((Join-Path $script:Profile $tail))
    }
    $absolute = Pref-Value "mail.server.$sid.directory"
    if ($absolute -is [string] -and [IO.Path]::IsPathRooted($absolute)) {
        return [IO.Path]::GetFullPath($absolute)
    }
    return $null
}

function Load-Profile([string]$path) {
    $path = [IO.Path]::GetFullPath($path.Trim('"'))
    if (-not (Test-Path -LiteralPath (Join-Path $path 'prefs.js') -PathType Leaf)) {
        throw "Not a valid Thunderbird profile (prefs.js missing): $path"
    }
    $script:Profile = $path
    $script:Prefs = Parse-Prefs $path
    $servers = @($script:Prefs.Keys | Where-Object { $_ -match '^mail\.server\.server\d+\.type$' } | Sort-Object)
    $script:Accounts = @()
    foreach ($key in $servers) {
        $sid = ($key -split '\.')[2]
        if ((Pref-Value "mail.server.$sid.type") -ne 'imap') { continue }
        $script:Accounts += [pscustomobject]@{
            Id = $sid
            User = [string](Pref-Value "mail.server.$sid.userName" '(unknown)')
            Host = [string](Pref-Value "mail.server.$sid.hostname" '(unknown)')
            Name = [string](Pref-Value "mail.server.$sid.name" '')
            Root = (Get-PrefPath $sid)
            Store = [string](Pref-Value "mail.server.$sid.storeContractID" '')
        }
    }
    $localSid = Pref-Value 'mail.accountmanager.localfoldersserver'
    $local = if ($localSid) { Get-PrefPath ([string]$localSid) } else { $null }
    if (-not $local) { $local = Join-Path $script:Profile 'Mail\Local Folders' }
    $script:LocalRoot = [IO.Path]::GetFullPath($local)
    $script:LocalStoreBlocked = ([string](Pref-Value "mail.server.$localSid.storeContractID" '') -match 'maildir')
}

function Show-DiscoverySummary {
    # Read account definitions only. Do not open MBOX data before user selects
    # an account in the Move / Dry Run menu.
    Write-Host ('Discovered {0} configured IMAP account(s) in this profile:' -f $script:Accounts.Count) -ForegroundColor Green
    for ($i = 0; $i -lt $script:Accounts.Count; $i++) {
        $account = $script:Accounts[$i]
        Write-Host ('  [{0}] {1} | {2} | {3}' -f ($i+1), $account.User, $account.Host, $account.Id)
    }
    Write-Host 'Mailbox contents will be inspected only when you select an account or request inventory.' -ForegroundColor DarkGray
}

function Choose-Profile {
    while ($true) {
        Show-Header 'DISCOVERING THUNDERBIRD PROFILES'
        Write-Host 'Scanning standard, portable, and custom user locations...' -ForegroundColor Cyan
        $found = @(Get-Profiles)
        Show-Header 'DISCOVERED THUNDERBIRD PROFILES'
        if ($found.Count -eq 0) {
            Write-Host '  No profiles found automatically.' -ForegroundColor Yellow
            Write-Host ('  User directory: ' + $env:USERPROFILE)
        } else {
            for ($i = 0; $i -lt $found.Count; $i++) {
                $path = $found[$i]
                Write-Host ('  [{0}] {1}' -f ($i+1),$path)
                try {
                    $prefs = Parse-Prefs $path
                    $ids = @($prefs.Keys | Where-Object { $_ -match '^mail\.server\.server\d+\.type$' })
                    $addresses = @()
                    foreach ($id in $ids) {
                        if ($prefs[$id] -eq 'imap') {
                            $sid = ($id -split '\.')[2]
                            $addresses += [string]$prefs[('mail.server.' + $sid + '.userName')]
                        }
                    }
                    if ($addresses.Count -gt 0) {
                        $preview = @($addresses | Select-Object -First 3) -join ', '
                        if ($addresses.Count -gt 3) { $preview += (' (+' + ($addresses.Count-3) + ')') }
                        Write-Host ('      {0} IMAP account(s): {1}' -f $addresses.Count,$preview) -ForegroundColor DarkGray
                    } else {
                        Write-Host '      0 IMAP accounts' -ForegroundColor DarkGray
                    }
                } catch { Write-Host '      Unable to inspect accounts' -ForegroundColor Yellow }
            }
        }
        Write-Host '  [R] Scan again'
        Write-Host '  [P] Enter custom profile path'
        Write-Host '  [Q] Quit'
        $choice = (Read-Host 'Choose a profile number, R, P, or Q').Trim().ToUpperInvariant()
        if ($choice -eq 'Q') { return $false }
        if ($choice -eq 'R') { continue }
        if ($choice -eq 'P') {
            $path = Read-Host 'Full folder containing prefs.js'
        } elseif ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $found.Count) {
            $path = $found[[int]$choice-1]
        } else { continue }
        try {
            Load-Profile $path
            Show-DiscoverySummary
            return $true
        } catch {
            Write-Host ('Cannot open selected profile: ' + $_.Exception.Message) -ForegroundColor Red
            Pause-Menu
        }
    }
}

function Is-ThunderbirdOpen {
    # A leftover parent.lock is NOT proof of a running Thunderbird.
    # Check actual running processes and whether Windows allows exclusive access
    # to the known lock files. On any access error, block rather than risk data.
    if (@(Get-Process -Name 'thunderbird','thunderbird-bin' -ErrorAction SilentlyContinue).Count -gt 0) { return $true }
    foreach ($name in @('parent.lock','.parentlock','lock')) {
        $path = Join-Path $script:Profile $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $handle = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            $handle.Dispose()
        } catch {
            return $true
        }
    }
    return $false
}

function Make-Label($account) {
    $user = $account.User
    if (-not $user -or $user -eq '(unknown)') { $user = $account.Host }
    $user = [regex]::Replace($user,'[<>:"/\\|?*\x00-\x1F]','_').Trim(' ','.')
    if ($user.Length -gt 105) { $user = $user.Substring(0,105) }
    if (-not $user) { $user = $account.Id }
    return ('IMAP Archive - {0} - {1}' -f $user, $account.Id)
}

function Get-Inventory($account) {
    # v1.9.1: collect ALL files first, then re-check every .msf and .sbd
    # against actual filesystem state. A stale enumeration must never be used
    # to declare an existing MBOX as INDEX ONLY or to create an empty marker.
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $warnings = New-Object 'System.Collections.Generic.List[string]'
    $files = New-Object 'System.Collections.Generic.List[object]'
    $dirs = New-Object 'System.Collections.Generic.List[string]'
    $parentMarkers = New-Object 'System.Collections.Generic.List[string]'
    $indexOnly = New-Object 'System.Collections.Generic.List[string]'
    $indexCandidates = New-Object 'System.Collections.Generic.List[object]'
    $parentCandidates = New-Object 'System.Collections.Generic.List[object]'
    $seenFiles = @{}
    $total = [long]0
    $source = $account.Root

    if ($account.Store -match 'maildir') { $errors.Add('Account uses Maildir, not MBOX.') }
    if (-not $source) { $errors.Add('Account storage directory is not defined in prefs.js.') }
    elseif (-not (Test-Within $source (Join-Path $script:Profile 'ImapMail'))) {
        $errors.Add('Account directory is outside the selected profile ImapMail folder.')
    } elseif (-not (Test-Path -LiteralPath $source -PathType Container)) {
        $errors.Add('IMAP directory does not exist.')
    } else {
        try { Assert-NoReparse $source $script:Profile } catch { $errors.Add($_.Exception.Message) }
    }
    if ($errors.Count -gt 0) {
        return [pscustomobject]@{Files=@(); Dirs=@(); Bytes=0L; Errors=@($errors.ToArray()); Warnings=@(); ParentMarkers=@(); IndexOnly=@(); Count=0}
    }

    $queue = New-Object System.Collections.Queue
    $queue.Enqueue([pscustomobject]@{Path=$source; Rel=''})
    while ($queue.Count -gt 0) {
        $item = $queue.Dequeue()
        try { $entries = @(Get-ChildItem -LiteralPath $item.Path -Force -ErrorAction Stop) }
        catch { $errors.Add(("Cannot inspect folder '{0}': {1}" -f $item.Rel, $_.Exception.Message)); continue }
        $names = @{}
        foreach ($entry in $entries) { $names[$entry.Name.ToLowerInvariant()] = $true }
        foreach ($entry in $entries) {
            if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                $errors.Add("Link or junction not supported: $($entry.FullName)")
                continue
            }
            $relative = if ($item.Rel) { $item.Rel + '/' + $entry.Name } else { $entry.Name }
            if ($entry.PSIsContainer) {
                if ($entry.Name -eq '.mozmsgs') { continue }
                if ($entry.Name.EndsWith('.sbd',[StringComparison]::OrdinalIgnoreCase)) {
                    $parent = $entry.Name.Substring(0, $entry.Name.Length-4)
                    $parentRel = if ($item.Rel) { $item.Rel + '/' + $parent } else { $parent }
                    $parentCandidates.Add([pscustomobject]@{Relative=$parentRel; Folder=$item.Path; Container=$relative})
                    $dirs.Add($relative)
                    $queue.Enqueue([pscustomobject]@{Path=$entry.FullName; Rel=$relative})
                } else { $errors.Add("Unrecognized directory (possible Maildir): $relative") }
                continue
            }
            if ($entry.Name.EndsWith('.msf',[StringComparison]::OrdinalIgnoreCase)) {
                $base = $entry.Name.Substring(0,$entry.Name.Length-4)
                $mailboxRel = if ($item.Rel) { $item.Rel + '/' + $base } else { $base }
                $indexCandidates.Add([pscustomobject]@{Relative=$mailboxRel; Index=$relative; Folder=$item.Path})
                continue
            }
            if ($entry.Name -in @('msgFilterRules.dat','filterlog.html','rules.dat','popstate.dat','panacea.dat','folderCache.json') -or $entry.Name.StartsWith('.')) { continue }
            $indexed = $names.ContainsKey(($entry.Name + '.msf').ToLowerInvariant())
            if (-not $indexed -and [IO.Path]::GetExtension($entry.Name)) {
                $warnings.Add("SKIPPED unknown unindexed file: $relative")
                continue
            }
            try {
                $length = [long]$entry.Length
                $ticks = [long]$entry.LastWriteTimeUtc.Ticks
            } catch { $errors.Add(("Cannot inspect metadata '{0}': {1}" -f $relative,$_.Exception.Message)); continue }
            if (-not $indexed) { $warnings.Add("UNINDEXED MBOX CANDIDATE (not content-verified): $relative") }
            $key = $relative.ToLowerInvariant()
            if (-not $seenFiles.ContainsKey($key)) {
                $seenFiles[$key] = $true
                $total += $length
                $files.Add([pscustomobject]@{Source=$entry.FullName; Relative=$relative; Bytes=$length; LastWriteTicks=$ticks})
            }
        }
    }

    # Check after completing the scan. If the MBOX is visible now, include it
    # rather than incorrectly claiming the directory only contains an .msf.
    foreach ($candidate in $indexCandidates) {
        $rel = [string]$candidate.Relative
        $file = Join-Path $source $rel.Replace('/','\')
        $key = $rel.ToLowerInvariant()
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            if (-not $seenFiles.ContainsKey($key)) {
                try {
                    $e = Get-Item -LiteralPath $file -Force -ErrorAction Stop
                    if (($e.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Link or junction is not allowed.' }
                    $files.Add([pscustomobject]@{
                        Source=$e.FullName; Relative=$rel; Bytes=[long]$e.Length;
                        LastWriteTicks=[long]$e.LastWriteTimeUtc.Ticks
                    })
                    $seenFiles[$key] = $true
                    $total += [long]$e.Length
                    $warnings.Add("MBOX FOUND ON RECHECK: $rel (included in the inventory).")
                } catch { $errors.Add("Cannot inspect newly discovered MBOX '$rel': $($_.Exception.Message)") }
            }
            continue
        }
        if (Test-Path -LiteralPath $file) {
            $errors.Add("Expected regular MBOX file but found a different item: $rel")
            continue
        }
        if (Test-Path -LiteralPath ($file + '.sbd') -PathType Container) { continue }
        $near = @(Find-SimilarMailboxNames $candidate.Folder ([IO.Path]::GetFileName($file)))
        if ($near.Count -gt 0) {
            $warnings.Add("INDEX NAME MISMATCH: $($candidate.Index) resembles MBOX: $($near -join ', '). Existing MBOX will not be replaced.")
            continue
        }
        if ($indexOnly -notcontains $rel) {
            $indexOnly.Add($rel)
            $warnings.Add("INDEX ONLY: $($candidate.Index) has no local MBOX. Folder may be empty or not downloaded.")
        }
    }

    foreach ($candidate in $parentCandidates) {
        $rel = [string]$candidate.Relative
        $file = Join-Path $source $rel.Replace('/','\')
        $key = $rel.ToLowerInvariant()
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            if (-not $seenFiles.ContainsKey($key)) {
                try {
                    $e = Get-Item -LiteralPath $file -Force -ErrorAction Stop
                    if (($e.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Link or junction is not allowed.' }
                    $files.Add([pscustomobject]@{Source=$e.FullName; Relative=$rel; Bytes=[long]$e.Length; LastWriteTicks=[long]$e.LastWriteTimeUtc.Ticks})
                    $seenFiles[$key] = $true
                    $total += [long]$e.Length
                } catch { $errors.Add("Cannot inspect folder parent MBOX '$rel': $($_.Exception.Message)") }
            }
            continue
        }
        if (Test-Path -LiteralPath $file) {
            $errors.Add("Folder parent marker path is not a regular file: $rel")
            continue
        }
        $near = @(Find-SimilarMailboxNames $candidate.Folder ([IO.Path]::GetFileName($file)))
        if ($near.Count -gt 0) {
            $warnings.Add("PARENT NAME MISMATCH: $rel resembles $($near -join ', '); empty MBOX will NOT be created.")
            continue
        }
        if ($parentMarkers -notcontains $rel -and $indexOnly -notcontains $rel) {
            $parentMarkers.Add($rel)
            $warnings.Add("Empty parent MBOX marker needed: $rel")
        }
    }

    # Never plan an empty placeholder for a mailbox that exists now.
    foreach ($rel in @($parentMarkers.ToArray()) + @($indexOnly.ToArray())) {
        $file = Join-Path $source $rel.Replace('/','\')
        if ($seenFiles.ContainsKey($rel.ToLowerInvariant()) -or (Test-Path -LiteralPath $file -PathType Leaf)) {
            $errors.Add("Inventory changed while scanning '$rel'; rerun Scan before moving.")
        }
    }
    if ($files.Count -eq 0 -and $indexOnly.Count -eq 0 -and $parentMarkers.Count -eq 0) {
        $errors.Add('No MBOX files or index-only folders found for this account.')
    }
    if ($files.Count -eq 0) {
        $warnings.Add('STRUCTURE ONLY: no downloaded message MBOX exists. Empty folder files will NOT contain email messages.')
    }
    $sortedFiles = @($files.ToArray() | Sort-Object { $_.Relative.ToLowerInvariant() })
    return [pscustomobject]@{
        Files=$sortedFiles; Dirs=@($dirs.ToArray()); Bytes=$total; Errors=@($errors.ToArray());
        Warnings=@($warnings.ToArray()); ParentMarkers=@($parentMarkers.ToArray());
        IndexOnly=@($indexOnly.ToArray()); Count=$sortedFiles.Count
    }
}

function Find-SimilarMailboxNames([string]$folder, [string]$requested) {
    # Case-insensitive and Unicode-normalization awareness. No content reads.
    $matches = New-Object 'System.Collections.Generic.List[string]'
    try {
        $norm = $requested.Normalize([Text.NormalizationForm]::FormC)
        foreach ($entry in @(Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction Stop)) {
            if ($entry.Name -eq $requested) { continue }
            if ([string]::Equals($entry.Name.Normalize([Text.NormalizationForm]::FormC),$norm,[StringComparison]::OrdinalIgnoreCase)) {
                $matches.Add($entry.Name)
            }
        }
    } catch { }
    return $matches.ToArray()
}

# One report for the entire profile: no per-file diagnostic chores.
function Write-AccountReport($account, [string]$status, $inventory, [string]$reason) {
    try {
        $folder = Get-JournalDir
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $folder -ErrorAction Stop)
        }
        $count = if ($null -ne $inventory) { [int]$inventory.Count } else { 0 }
        $bytes = if ($null -ne $inventory) { [long]$inventory.Bytes } else { [long]0 }
        $row = [pscustomobject]@{
            TimestampUtc=[DateTime]::UtcNow.ToString('o')
            Account=$account.User
            Server=$account.Host
            Result=$status
            MBOXFiles=$count
            Bytes=$bytes
            Detail=$reason
        }
        $row | Export-Csv -LiteralPath (Join-Path $folder 'account-results.csv') -Append -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Host ('WARNING: Could not write the account report: ' + $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Get-JournalDir { return (Join-Path $script:Profile '.tb-mbox-mover-journals') }
# Existing v1.8 journal JSON is read as PSCustomObject; PowerShell does not
# allow assigning an unknown .RecoveredUtc / .CompletedUtc property to it.
# This handles both old JSON objects and newly-created ordered dictionaries.
function Set-JournalField($data, [string]$name, $value) {
    if ($data -is [System.Collections.IDictionary]) {
        $data[$name] = $value
        return
    }
    $property = $data.PSObject.Properties[$name]
    if ($null -ne $property) {
        $property.Value = $value
    } else {
        $data | Add-Member -MemberType NoteProperty -Name $name -Value $value -Force
    }
}
function Save-Journal([string]$path, $data, [bool]$initial) {
    $json = ConvertTo-Json -InputObject $data -Depth 12
    if ($initial) {
        $dir = Get-JournalDir
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
        $fs = [IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($json)
            $fs.Write($bytes,0,$bytes.Length); $fs.Flush($true)
        } finally { $fs.Dispose() }
    } else {
        $tmp = $path + '.new'
        [IO.File]::WriteAllText($tmp,$json,[Text.Encoding]::UTF8)
        # Use an explicit valid backup pathname. On affected Windows PowerShell
        # environments, the old File.Replace(..., $null) threw ArgumentException
        # after *all* mailboxes had already been renamed.
        # Backups are tiny journal JSON files, never MBOX copies.
        $backup = $path + '.previous'
        [IO.File]::Replace($tmp,$path,$backup)
    }
}

function Get-PendingJournals {
    $dir = Get-JournalDir
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $pending = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File)) {
        try { $entry = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json }
        catch { throw "Corrupt journal: $($file.FullName). Do not start new moves." }
        if ($entry.Status -eq 'pending') { $pending += [pscustomobject]@{Path=$file.FullName; Data=$entry} }
    }
    return @($pending)
}

function Remove-EmptyTree([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    $dirs = @(Get-ChildItem -LiteralPath $path -Recurse -Force -Directory | Sort-Object { $_.FullName.Length } -Descending)
    foreach ($d in $dirs) { [IO.Directory]::Delete($d.FullName,$false) }
    [IO.Directory]::Delete($path,$false)
}

function Undo-Journal($record) {
    $data = $record.Data
    $stage = [string]$data.Stage
    $dest = [string]$data.Destination
    $marker = [string]$data.Marker
    if ((Test-Path -LiteralPath $stage) -and (Test-Path -LiteralPath $dest)) {
        throw 'Both staging and final destination exist. Manual review required.'
    }
    $root = if (Test-Path -LiteralPath $dest) { $dest } else { $stage }
    foreach ($file in @($data.Files)) {
        $source = [string]$file.Source
        $candidate = Join-Path $root ([string]$file.Relative).Replace('/', '\')
        if (Test-Path -LiteralPath $source) {
            if (Test-Path -LiteralPath $candidate) { throw "Source and destination both exist: $source" }
            continue
        }
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { throw "Missing file: $candidate" }
        $check = Get-Item -LiteralPath $candidate
        if ([long]$check.Length -ne [long]$file.Bytes -or $check.LastWriteTimeUtc.Ticks -ne [long]$file.LastWriteTicks) {
            throw "A moved file has changed. Refusing to overwrite: $candidate"
        }
        if (-not (Test-Path -LiteralPath (Split-Path -Parent $source))) { throw "Original directory disappeared: $source" }
        [ExactVolumeRename]::Rename($candidate,$source)
        Write-Host ('  RESTORED: ' + $file.Relative) -ForegroundColor Cyan
    }
    if (Test-Path -LiteralPath $marker) {
        $mark = Get-Item -LiteralPath $marker
        if ($mark.PSIsContainer -or $mark.Length -ne 0) { throw "Folder marker was modified: $marker" }
        [IO.File]::Delete($marker)
    }
    # Parent markers are synthetic and must not remain in the original cache.
    # The recovery journal has their exact relative paths, so never delete other files.
    $syntheticMarkers = @()
    if ($data.PSObject.Properties.Name -contains 'ParentMarkers') {
        $syntheticMarkers = @($data.ParentMarkers)
    }
    foreach ($relativeMarker in $syntheticMarkers) {
        foreach ($tree in @($stage,$dest)) {
            if (-not (Test-Path -LiteralPath $tree -PathType Container)) { continue }
            $candidate = Join-Path $tree ([string]$relativeMarker).Replace('/','\')
            if (-not (Test-Path -LiteralPath $candidate)) { continue }
            $file = Get-Item -LiteralPath $candidate -Force
            if ($file.PSIsContainer -or $file.Length -ne 0) {
                throw "A generated parent marker was modified: $candidate"
            }
            [IO.File]::Delete($candidate)
        }
    }
    Remove-EmptyTree $stage
    Remove-EmptyTree $dest
    Set-JournalField $data 'Status' 'rolled_back'
    Set-JournalField $data 'RecoveredUtc' ([DateTime]::UtcNow.ToString('o'))
    Save-Journal $record.Path $data $false
    Write-Host '  All moved MBOX files restored to their original locations.' -ForegroundColor Green
}

function Show-ProgressPanel($account, [int]$done, [int]$count, [long]$bytes, [long]$total, [string]$current, $watch) {
    Show-Header ('MOVING  ' + $account.User + '  |  ' + $account.Host)
    $percent = if ($count -eq 0) { if ($current -eq 'Completed') { 100 } else { 0 } } else { [math]::Round(100.0 * $done / $count,1) }
    $filled = [int][math]::Round($percent * 0.52)
    $bar = ('#' * $filled) + ('.' * (52-$filled))
    Write-Host ('  PROGRESS: [{0}] {1,5:N1}%' -f $bar,$percent) -ForegroundColor Cyan
    Write-Host ('  MAILBOXES: {0} / {1}' -f $done,$count)
    Write-Host ('  RELOCATED: {0} / {1}' -f (Format-Size $bytes),(Format-Size $total))
    Write-Host ('  ELAPSED:   {0:hh\:mm\:ss}' -f $watch.Elapsed)
    Write-Host ('  CURRENT:   ' + $current)
    Write-Host ('-' * 78) -ForegroundColor DarkCyan
    Write-Host '  Same-volume rename only. No full-data copying.' -ForegroundColor DarkGray
    Write-Host '  Progress counts finished MBOX files, not transferred bytes.' -ForegroundColor DarkGray
}

function Move-Account($account,$inv) {
    if (Is-ThunderbirdOpen) { throw 'Thunderbird is running or the profile is locked. Close it first.' }
    if ($script:LocalStoreBlocked) { throw 'Local Folders uses Maildir. Only MBOX storage is supported.' }
    if (-not (Test-Path -LiteralPath $script:LocalRoot -PathType Container)) { throw "Local Folders directory missing: $script:LocalRoot" }
    Assert-NoReparse $script:LocalRoot $script:Profile
    Assert-NoReparse $account.Root $script:Profile
    foreach ($f in $inv.Files) { Assert-NoReparse $f.Source $script:Profile }
    $label = Make-Label $account
    $marker = Join-Path $script:LocalRoot $label
    $target = Join-Path $script:LocalRoot ($label + '.sbd')
    if ((Test-Path -LiteralPath $marker) -or (Test-Path -LiteralPath $target)) { throw 'Destination already exists. Refusing to overwrite.' }
    if (@(Get-PendingJournals).Count -gt 0) { throw 'Interrupted transaction exists. Use Recovery first.' }
    $id = [Guid]::NewGuid().ToString('N')
    $stage = Join-Path $script:LocalRoot ('.tb-moving-' + $id)
    $journal = Join-Path (Get-JournalDir) ($id + '.json')
    $data = [ordered]@{
        Version=1; Status='pending'; StartedUtc=[DateTime]::UtcNow.ToString('o')
        Profile=$script:Profile; Account=$account.User; Server=$account.Host
        Stage=$stage; Destination=$target; Marker=$marker
        Files=@($inv.Files); ParentMarkers=@((@($inv.ParentMarkers) + @($inv.IndexOnly)) | Select-Object -Unique)
        Notice='Local move only; IMAP server not modified. MBOX candidates are renamed without reading content. Zero-byte placeholder MBOX files are for folder structure only and DO NOT contain remote messages.'
    }
    Save-Journal $journal $data $true
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $moved = 0
    $bytes = [long]0
    try {
        [void](New-Item -ItemType Directory -Path $stage -ErrorAction Stop)
        foreach ($dir in $inv.Dirs) {
            [void](New-Item -ItemType Directory -Path (Join-Path $stage $dir.Replace('/','\')) -Force)
        }
        foreach ($file in $inv.Files) {
            $source = [string]$file.Source
            $dest = Join-Path $stage ([string]$file.Relative).Replace('/', '\')
            $parent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $parent)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            $s = Get-Item -LiteralPath $source
            if ([long]$s.Length -ne [long]$file.Bytes -or $s.LastWriteTimeUtc.Ticks -ne [long]$file.LastWriteTicks) {
                throw "MBOX changed since inventory: $source"
            }
            Show-ProgressPanel $account $moved $inv.Count $bytes $inv.Bytes $file.Relative $watch
            [ExactVolumeRename]::Rename($source,$dest)
            $check = Get-Item -LiteralPath $dest
            if ([long]$check.Length -ne [long]$file.Bytes -or $check.LastWriteTimeUtc.Ticks -ne [long]$file.LastWriteTicks) {
                throw "Verification failed: $dest"
            }
            $moved++
            $bytes += [long]$file.Bytes
        }
        # Create zero-byte MBOX placeholders for missing .sbd parents AND index-only
        # folders. They restore folder structure, NOT any remote message content.
        foreach ($relativeMarker in @((@($inv.ParentMarkers) + @($inv.IndexOnly)) | Select-Object -Unique)) {
            $emptyPath = Join-Path $stage ([string]$relativeMarker).Replace('/','\')
            $emptyDir = Split-Path -Parent $emptyPath
            if (-not (Test-Path -LiteralPath $emptyDir -PathType Container)) {
                [void](New-Item -ItemType Directory -Path $emptyDir -Force -ErrorAction Stop)
            }
            $emptyStream = [IO.File]::Open($emptyPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try { $emptyStream.Flush($true) } finally { $emptyStream.Dispose() }
        }
        [ExactVolumeRename]::Rename($stage,$target)
        $fs = [IO.File]::Open($marker,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $fs.Dispose() # Equivalent to touch: Thunderbird parent MBOX marker.
        Set-JournalField $data 'Status' 'completed'
        Set-JournalField $data 'CompletedUtc' ([DateTime]::UtcNow.ToString('o'))
        Save-Journal $journal $data $false
        Show-ProgressPanel $account $moved $inv.Count $bytes $inv.Bytes 'Completed' $watch
        Write-Host '  LOCAL MOVE COMPLETED. Check Local Folders OFFLINE. Empty placeholders contain NO emails.' -ForegroundColor Green
        return $true
    } catch {
        Write-Host ('MOVE FAILED: ' + $_.Exception.Message) -ForegroundColor Red
        try { Undo-Journal ([pscustomobject]@{Path=$journal; Data=[pscustomobject]$data}) }
        catch { Write-Host ('RECOVERY INCOMPLETE: ' + $_.Exception.Message) -ForegroundColor Red; Write-Host "Journal: $journal" }
        return $false
    } finally { $watch.Stop() }
}

function List-Accounts {
    Show-Header 'IMAP ACCOUNT INVENTORY / READ ONLY'
    Write-Host ('Profile: ' + $script:Profile)
    Write-Host ('Local Folders: ' + $script:LocalRoot)
    Write-Host ('IMAP accounts found: ' + $script:Accounts.Count)
    foreach ($acc in $script:Accounts) {
        try {
            $inv = Get-Inventory $acc
        } catch {
            Write-Host ('  [{0}] {1} @ {2}' -f $acc.Id,$acc.User,$acc.Host) -ForegroundColor Cyan
            Write-Host ('       SCAN ERROR: ' + $_.Exception.Message) -ForegroundColor Red
            continue
        }
        Write-Host ('  [{0}] {1} @ {2}' -f $acc.Id,$acc.User,$acc.Host) -ForegroundColor Cyan
        Write-Host ('       Source: ' + $acc.Root)
        Write-Host ('       {0} MBOX | {1} | {2}' -f $inv.Count,(Format-Size $inv.Bytes), $(if ($inv.Errors.Count) { 'BLOCKED' } else { 'READY' }))
        foreach ($file in $inv.Files) {
            $mailbox = ([string]$file.Relative).Replace('.sbd/', '/').Replace('.sbd\', '\')
            Write-Host ('         FOLDER: {0} ({1})' -f $mailbox,(Format-Size ([long]$file.Bytes)))
        }
        if ($inv.ParentMarkers.Count -gt 0) {
            Write-Host ('       Empty parent markers to create: ' + $inv.ParentMarkers.Count) -ForegroundColor Yellow
        }
        if ($inv.IndexOnly.Count -gt 0) {
            Write-Host ('       Index-only folders to represent as EMPTY: ' + $inv.IndexOnly.Count) -ForegroundColor Yellow
        }
        foreach ($err in $inv.Errors) { Write-Host ('       BLOCKED: ' + $err) -ForegroundColor Yellow }
        foreach ($warn in $inv.Warnings) { Write-Host ('       WARNING: ' + $warn) -ForegroundColor Yellow }
    }
    Write-Host 'No files were modified.'
    Pause-Menu
}

function Run-Selection([bool]$dryrun) {
    if (@(Get-PendingJournals).Count -gt 0) {
        Show-Header 'RECOVERY REQUIRED'
        Write-Host 'An interrupted move was found. Use [4] Recovery first.' -ForegroundColor Red
        Pause-Menu
        return
    }
    if (-not $dryrun -and (Is-ThunderbirdOpen)) {
        Show-Header 'CLOSE THUNDERBIRD'
        Write-Host 'Thunderbird must be fully closed before moving MBOX files.' -ForegroundColor Red
        Pause-Menu
        return
    }
    $completed = 0
    while ($true) {
        # IMPORTANT: Selecting the account happens BEFORE its MBOX files are scanned.
        # No account is implicitly chosen or automatically attempted.
        Show-Header $(if ($dryrun) { 'SELECT IMAP ACCOUNT | DRY RUN' } else { 'SELECT IMAP ACCOUNT | MOVE' })
        Write-Host ('  Selected profile: ' + $script:Profile)
        Write-Host ('  Accounts found:   ' + $script:Accounts.Count)
        Write-Host ''
        for ($i = 0; $i -lt $script:Accounts.Count; $i++) {
            $acc = $script:Accounts[$i]
            Write-Host ('  [{0}] {1}  |  {2}  |  {3}' -f ($i + 1), $acc.User, $acc.Host, $acc.Id) -ForegroundColor Cyan
        }
        Write-Host ''
        Write-Host '  [R] Refresh account list'
        Write-Host '  [B] Back to main menu'
        Write-Host ''
        Write-Host ('  This session: {0} account(s) {1}.' -f $completed, $(if ($dryrun) {'simulated'} else {'moved'})) -ForegroundColor DarkGray
        $answer = (Read-Host 'Choose account number, R, or B').Trim().ToUpperInvariant()
        if ($answer -eq 'B') { return }
        if ($answer -eq 'R') {
            try { Load-Profile $script:Profile }
            catch {
                Write-Host ('Unable to refresh: ' + $_.Exception.Message) -ForegroundColor Red
                Pause-Menu
            }
            continue
        }
        $index = 0
        if (-not [int]::TryParse($answer,[ref]$index) -or $index -lt 1 -or $index -gt $script:Accounts.Count) {
            Write-Host 'Invalid selection. Enter an account number.' -ForegroundColor Yellow
            continue
        }
        $acc = $script:Accounts[$index - 1]
        Show-Header ('SCANNING ONLY: ' + $acc.User)
        Write-Host ('  Inspecting ' + $acc.Root + ' ...') -ForegroundColor Cyan
        try {
            $inv = Get-Inventory $acc
        } catch {
            # An unexpected filesystem exception must NOT close the whole app.
            Show-Header ('SCAN FAILED: ' + $acc.User)
            Write-Host ('  ' + $_.Exception.Message) -ForegroundColor Red
            Write-Host '  No files were moved.' -ForegroundColor Yellow
            Pause-Menu
            continue
        }
        $label = Make-Label $acc
        $blocked = @($inv.Errors)
        if ($script:LocalStoreBlocked) { $blocked += 'Local Folders uses Maildir.' }
        if (-not (Test-Path -LiteralPath $script:LocalRoot -PathType Container)) { $blocked += 'Local Folders storage does not exist.' }
        if ((Test-Path -LiteralPath (Join-Path $script:LocalRoot $label)) -or
            (Test-Path -LiteralPath (Join-Path $script:LocalRoot ($label + '.sbd')))) {
            $blocked += 'Archive destination already exists.'
        }
        Show-Header ('ACCOUNT ' + $index + '/' + $script:Accounts.Count + ' | ' + $(if ($dryrun) {'DRY RUN'} else {'MOVE'}))
        Write-Host ('  Account:     {0} ({1})' -f $acc.User,$acc.Id)
        Write-Host ('  Host:        ' + $acc.Host)
        Write-Host ('  MBOX files:  ' + $inv.Count)
        Write-Host ('  Data size:   ' + (Format-Size $inv.Bytes))
        Write-Host ('  Archive:     ' + $label)
        Write-Host '  MBOX folders found:' -ForegroundColor Cyan
        foreach ($file in @($inv.Files | Select-Object -First 8)) {
            Write-Host ('    - ' + ([string]$file.Relative -replace '\.sbd/', '/'))
        }
        if ($inv.Count -gt 8) { Write-Host ('    ... and ' + ($inv.Count - 8) + ' more') }
        if ($inv.ParentMarkers.Count -gt 0) {
            Write-Host ('  {0} empty parent MBOX marker(s) will be created.' -f $inv.ParentMarkers.Count) -ForegroundColor Yellow
        }
        Write-Host '  MBOX content is NEVER opened during preflight; candidates move by rename.' -ForegroundColor DarkGray
        Write-Host '  A rename failure rolls back this account, without touching other accounts.' -ForegroundColor DarkGray
        if ($inv.IndexOnly.Count -gt 0) {
            Write-Host ('  EMPTY FOLDER CANDIDATES: {0} index-only folder(s) have no local MBOX. Empty placeholders will be created; remote contents cannot be verified.' -f $inv.IndexOnly.Count) -ForegroundColor Yellow
            foreach ($rel in @($inv.IndexOnly | Select-Object -First 8)) {
                Write-Host ('    EMPTY PLACEHOLDER: ' + $rel) -ForegroundColor Yellow
            }
        }
        foreach ($err in $blocked) { Write-Host ('  BLOCKED: ' + $err) -ForegroundColor Red }
        foreach ($warn in $inv.Warnings) { Write-Host ('  WARNING: ' + $warn) -ForegroundColor Yellow }
        Write-Host ''
        if ($blocked.Count -gt 0) {
            Write-Host '  This account cannot be moved safely. Other accounts remain selectable.' -ForegroundColor Yellow
            if (-not $dryrun) { Write-AccountReport $acc 'BLOCKED' $inv ($blocked -join '; ') }
            Pause-Menu
            continue
        }
        if ($dryrun) {
            $choice = Read-Choice '[D] Simulate this account / [L] List accounts / [B] Main menu' @('D','L','B')
            if ($choice -eq 'B') { return }
            if ($choice -eq 'L') { continue }
            Write-Host ('DRY RUN: Would relocate {0} MBOX file(s), {1}, plus create {2} empty MBOX placeholder(s). Nothing was changed.' -f $inv.Count,(Format-Size $inv.Bytes),$inv.IndexOnly.Count) -ForegroundColor Green
            $completed++
            Pause-Menu
            continue
        }
        $choice = Read-Choice '[M] Move this account / [L] List accounts / [B] Main menu' @('M','L','B')
        if ($choice -eq 'B') { return }
        if ($choice -eq 'L') { continue }
        if ($inv.IndexOnly.Count -gt 0) {
            Write-Host 'WARNING: Index-only folders will be recreated EMPTY. Confirm they have no messages on the server.' -ForegroundColor Yellow
        }
        if ($inv.Count -eq 0) { Write-Host 'NO MESSAGE DATA: This creates empty folder structure only; it backs up ZERO emails.' -ForegroundColor Red }
        Write-Host 'NOTICE: The app does not verify that the IMAP server is fully downloaded.' -ForegroundColor Yellow
        Write-Host 'It moves local MBOX files only; original IMAP server content is unchanged.' -ForegroundColor Yellow
        $confirmation = Read-Host 'Type MOVE to confirm THIS account'
        if ($confirmation -cne 'MOVE') { Write-Host 'Cancelled.'; Pause-Menu; continue }
        try {
            $ok = Move-Account $acc $inv
            if ($ok) {
                $completed++
                $status = if ($inv.Count -eq 0) {'STRUCTURE_ONLY_NO_MESSAGES'} elseif ($inv.IndexOnly.Count -gt 0) {'MOVED_WITH_EMPTY_PLACEHOLDERS'} else {'MOVED_LOCAL_MBOX'}
                Write-AccountReport $acc $status $inv ('Empty index-only folder placeholders (server contents not verified): ' + $inv.IndexOnly.Count)
            } else {
                Write-AccountReport $acc 'MOVE_FAILED_ROLLBACK_ATTEMPTED' $inv 'See on-screen error and journal for recovery status.'
            }
        } catch {
            Write-Host ('ACCOUNT MOVE ERROR: ' + $_.Exception.Message) -ForegroundColor Red
            Write-Host 'No further accounts will be moved automatically.' -ForegroundColor Yellow
            Write-AccountReport $acc 'MOVE_ERROR' $inv $_.Exception.Message
        }
        Pause-Menu
        if (@(Get-PendingJournals).Count -gt 0) {
            Write-Host 'RECOVERY REQUIRED: use option [4] in the main menu.' -ForegroundColor Red
            Pause-Menu
            return
        }
    }
}

# Read-only journal inventory, so an interrupted transaction can be assessed
# without opening any MBOX files or modifying their contents.
function Get-RecoverySummary($record) {
    $data = $record.Data
    $original = 0; $relocated = 0; $both = 0; $missing = 0
    foreach ($f in @($data.Files)) {
        $src = Test-Path -LiteralPath ([string]$f.Source) -PathType Leaf
        $rel = ([string]$f.Relative).Replace('/', '\')
        $inStage = Test-Path -LiteralPath (Join-Path ([string]$data.Stage) $rel) -PathType Leaf
        $inFinal = Test-Path -LiteralPath (Join-Path ([string]$data.Destination) $rel) -PathType Leaf
        if ($src -and ($inStage -or $inFinal)) { $both++ }
        elseif ($src) { $original++ }
        elseif ($inStage -or $inFinal) { $relocated++ }
        else { $missing++ }
    }
    return [pscustomobject]@{Original=$original; Relocated=$relocated; Duplicated=$both; Missing=$missing}
}

function Recover-Pending {
    Show-Header 'RECOVER INTERRUPTED MOVES'
    if (Is-ThunderbirdOpen) { Write-Host 'Close Thunderbird before recovery.' -ForegroundColor Red; Pause-Menu; return }
    $records = @(Get-PendingJournals)
    if ($records.Count -eq 0) { Write-Host 'No pending move transactions.' -ForegroundColor Green; Pause-Menu; return }
    foreach ($record in $records) {
        Write-Host ('  Pending: {0} | Files: {1}' -f $record.Data.Account,@($record.Data.Files).Count)
        Write-Host ('  Journal: ' + $record.Path)
        $summary = Get-RecoverySummary $record
        Write-Host ('  Files at IMAP original location: {0} | Still moved: {1}' -f $summary.Original,$summary.Relocated) -ForegroundColor Cyan
        if ($summary.Duplicated -gt 0 -or $summary.Missing -gt 0) {
            Write-Host ('  ATTENTION: duplicates: {0} | missing: {1}. Do not delete or overwrite anything.' -f $summary.Duplicated,$summary.Missing) -ForegroundColor Red
        }
        $choice = Read-Choice '[R] Restore/confirm original paths / [S] Skip / [Q] Quit' @('R','S','Q')
        if ($choice -eq 'Q') { break }
        if ($choice -eq 'S') { continue }
        try { Undo-Journal $record }
        catch { Write-Host ('RECOVERY BLOCKED: ' + $_.Exception.Message) -ForegroundColor Red }
    }
    Pause-Menu
}

try {
    if (-not (Choose-Profile)) { exit 0 }
    while ($true) {
        Show-Header 'MAIN MENU'
        Write-Host ('  Selected profile: ' + $script:Profile)
        Write-Host ('  IMAP accounts:     ' + $script:Accounts.Count)
        Write-Host ''
        Write-Host '  [1] Auto-scan IMAP accounts and folders (read only)'
        Write-Host '  [2] Choose an IMAP account and simulate (no changes)'
        Write-Host '  [3] Choose an IMAP account to move (same volume only)'
        Write-Host '  [4] Recover an interrupted move (including v1.8 journals)'
        Write-Host '  [5] Select another Thunderbird profile'
        Write-Host '  [0] Exit'
        Write-Host ''
        Write-Host '  Original IMAP server mail is NOT deleted by this app.' -ForegroundColor Yellow
        Write-Host '  Per-account report: profile\.tb-mbox-mover-journals\account-results.csv' -ForegroundColor DarkGray
        $choice = Read-Choice 'Choose an option' @('1','2','3','4','5','0')
        switch ($choice) {
            '1' { List-Accounts }
            '2' { Run-Selection $true }
            '3' { Run-Selection $false }
            '4' { Recover-Pending }
            '5' { [void](Choose-Profile) }
            '0' { exit 0 }
        }
    }
} catch {
    Write-Host ('FATAL ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    [void](Read-Host 'Press ENTER to exit')
    exit 1
}
