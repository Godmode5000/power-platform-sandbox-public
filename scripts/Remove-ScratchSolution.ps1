#requires -Version 7.4
<#
.SYNOPSIS
    Deletes one local scratch solution folder created by New-ScratchSolution.ps1.
.DESCRIPTION
    Local file operations only: it starts no process, contacts no network and never touches
    Dataverse. A scratch solution you created in Dev is NOT removed. Deleting it there is a
    Dataverse write that you do yourself (docs/scratch-solutions.md).

    It deletes <Root>/<Name> only if all of these hold, and refuses otherwise:
      - -Root is absolute, isn't itself a symbolic link, and is outside the repository, also after
        resolving links (links earlier in the path are resolved, not refused)
      - on Linux and macOS: -Root is owned by you and not writable by group or others, and every
        directory that contains a component of -Root (from / down to its parent, for the path as given
        and as resolved) is owned by you or root, and not writable by group or others unless it has the
        sticky bit
      - <Root>/<Name> is a real directory (not a symbolic link) directly under -Root
      - it holds a .pp-scratch marker that isn't a symbolic link, isn't empty, is at most 64 KB and is a
        JSON object whose "schema" is the JSON integer 1 and whose "name" is a JSON string equal to -Name
    The empty check runs before the marker is read, so a FIFO can't make the script block; it doesn't
    prove the marker is a regular file. The marker checks guard against mistakes; they aren't a
    security boundary.
    Symbolic links inside the folder are removed as links; their targets are never followed.
    Supports -WhatIf and -Confirm. All checks run again after confirmation, right before the delete; if the
    resolved root or folder (path or inode) changed, or the marker no longer passes, nothing is deleted.

    Limits: the permission checks keep OTHER users from swapping a path component between the checks and
    the delete. A process running as you or as root can still do that in the short time between the last
    check and the delete; that race isn't eliminated. On Windows no permissions are checked (as in
    New-ScratchSolution.ps1). The owner, mode and sticky bit come from PowerShell's UnixStat (lstat data,
    links not followed), which needs PowerShell 7.4. None of this is a security boundary.

    This script removes one folder at a time. It never removes .staging-<Name>-* folders unless you ask for
    it with -AbandonedStaging; it only mentions them.

    -AbandonedStaging removes ONLY folders that an interrupted New-ScratchSolution.ps1 run left behind, never
    <Root>/<Name> itself. After the same -Root checks, a candidate is removed only if all of these hold, and is
    kept and reported otherwise:
      - its name is exactly .staging-<Name>-<32 lowercase hex digits>, directly under -Root
      - it is a real directory (not a link or reparse point) that resolves to a folder directly under -Root;
        on Linux and macOS owned by you and not writable by group or others
      - every entry inside it, recursively, is a regular file or folder (no links, reparse points, FIFOs or
        other special files), owned by you, and one of the files New-ScratchSolution.ps1 writes
      - its .pp-scratch marker passes the rules above, its uniqueName is Scratch<Name>, and both its
        createdUtc and the folder's last-write time are at least 1 hour old (createdUtc not in the future)
    A missing, half-written or invalid marker never authorizes a delete. Everything is checked again after
    confirmation, and the candidate's entries (path, type, inode, size, time) must be unchanged. The script
    ends with an error if any candidate was kept.
.EXAMPLE
    pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo -WhatIf
    pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo
    pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo -AbandonedStaging
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z][A-Za-z0-9]{0,39}$')] [string] $Name,
    [string] $Root = '/tmp/pp-scratch',
    # Remove abandoned .staging-<Name>-* folders instead of <Root>/<Name>. Explicit only; never automatic.
    [switch] $AbandonedStaging
)
$ErrorActionPreference = 'Stop'

$MarkerFile = '.pp-scratch'
$GroupOrOtherWrite = 0x12   # S_IWGRP | S_IWOTH
$StagingMinimumAge = [TimeSpan]::FromHours(1)   # fixed on purpose: not a parameter

function Resolve-RealPath {
    <# Full path with every existing symlink component resolved (like realpath -m). #>
    param([string] $Path)
    $full = [IO.Path]::GetFullPath($Path)
    $fsRoot = [IO.Path]::GetPathRoot($full)
    $current = $fsRoot
    foreach ($part in ($full.Substring($fsRoot.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        if ([IO.FileInfo]::new($current).LinkTarget) {
            $target = [IO.Directory]::ResolveLinkTarget($current, $true)
            if ($target) { $current = $target.FullName }
        }
    }
    $current
}

function Test-InsidePath([string] $Path, [string] $Parent) {
    $p = $Path.TrimEnd('/', '\'); $r = $Parent.TrimEnd('/', '\')
    $cmp = if ($IsWindows -or $IsMacOS) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $p.Equals($r, $cmp) -or $p.StartsWith($r + '/', $cmp) -or $p.StartsWith($r + '\', $cmp)
}

# Types are checked as parsed, not as strings: "1", [1] and 1.0 all stringify to "1", and ["Demo"] to "Demo".
# ConvertFrom-Json returns a JSON integer as Int64 (Int32 accepted too, in case a version differs).
# The full type name matters: [pscustomobject] is an alias of [psobject], which any wrapped value matches.
function Get-JsonType($Value) { if ($null -eq $Value) { 'none' } else { "$($Value.GetType().Name) '$Value'" } }

function Get-UnixStat([string] $Path) {
    <# PowerShell's lstat data for a path (UnixStat; links are not followed). $null if it can't be read. #>
    (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).UnixStat
}

function Assert-UnixDirectory([string] $Path, [string] $Role) {
    <#
      Refuses a directory that someone other than you could use to swap a path component: owned by another
      user (except root), or writable by group or others without the sticky bit. Links are skipped; the
      directory that contains them is checked too. Unix only.
    #>
    $st = Get-UnixStat $Path
    if ($null -eq $st) { throw "Can't read the owner and permissions of '$Path' ($Role). Refusing." }
    if ("$($st.ItemType)" -eq 'SymbolicLink') { return }
    $owner = $st.GetUserName()
    if ($st.UserId -ne 0 -and $owner -cne [Environment]::UserName) {
        throw "'$Path' ($Role) is owned by '$(if ($owner) { $owner } else { "uid $($st.UserId)" })', not by you or root, so that user could swap the path before the delete. Refusing."
    }
    if (($st.Mode -band $GroupOrOtherWrite) -and -not $st.IsSticky) {
        throw "'$Path' ($Role, $($st.GetModeString())) is writable by group or others and not sticky, so someone else could swap the path before the delete. Refusing."
    }
}

function Assert-ScratchRoot {
    <# The -Root checks. Throws on the first problem; returns what was validated (for the re-check). #>
    if (-not [IO.Path]::IsPathFullyQualified($Root)) { throw "-Root '$Root' must be an absolute path." }
    $rootFull = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Root))
    if ([IO.FileInfo]::new($rootFull).LinkTarget) { throw "-Root '$rootFull' is a symbolic link. Refusing." }
    $rootReal = Resolve-RealPath $rootFull
    if ((Test-InsidePath $rootFull $repo) -or (Test-InsidePath $rootReal $repo) -or (Test-InsidePath $repo $rootReal)) {
        throw "-Root '$rootFull' is inside (or contains) the repository. Refusing."
    }

    $rootInode = $null
    if (-not $IsWindows -and [IO.Directory]::Exists($rootFull)) {
        $rs = Get-UnixStat $rootFull
        if ($null -eq $rs) { throw "Can't read the owner and permissions of -Root '$rootFull'. Refusing." }
        $owner = $rs.GetUserName()
        if ($owner -cne [Environment]::UserName) {
            throw "-Root '$rootFull' is owned by '$(if ($owner) { $owner } else { "uid $($rs.UserId)" })', not by '$([Environment]::UserName)'. Refusing."
        }
        if ($rs.Mode -band $GroupOrOtherWrite) {
            throw "-Root '$rootFull' ($($rs.GetModeString())) is writable by group or others, so someone else could change its contents. Refusing. Restrict it (chmod 700) or use another -Root."
        }
        $rootInode = $rs.Inode
        # Every directory that holds a component of the root path, as given and as resolved.
        $seen = [Collections.Generic.HashSet[string]]::new()
        foreach ($p in $rootFull, $rootReal) {
            $dir = [IO.Path]::GetDirectoryName($p)
            while ($dir) {
                if ($seen.Add($dir)) { Assert-UnixDirectory $dir 'an ancestor of -Root' }
                $dir = [IO.Path]::GetDirectoryName($dir)
            }
        }
    }
    [pscustomobject]@{ RootFull = $rootFull; RootReal = $rootReal; RootInode = $rootInode }
}

function Test-ScratchMarker([string] $Folder) {
    <# The marker rules. Returns Problem (the refusal message, or $null) and Marker. #>
    $markerPath = Join-Path $Folder $MarkerFile
    $markerInfo = [IO.FileInfo]::new($markerPath)
    $problem = $null; $marker = $null
    if ($markerInfo.LinkTarget) { $problem = "'$markerPath' is a symbolic link. Refusing." }
    elseif (-not $markerInfo.Exists) { $problem = "'$Folder' has no $MarkerFile marker, so it wasn't created by New-ScratchSolution.ps1. Refusing." }
    # Checked BEFORE reading: a FIFO reports length 0 and reading it would block.
    elseif ($markerInfo.Length -eq 0) { $problem = "'$markerPath' is empty, so it isn't a scratch marker. Refusing." }
    elseif ($markerInfo.Length -gt 64KB) { $problem = "'$markerPath' is too large to be a scratch marker. Refusing." }
    else {
        # -NoEnumerate keeps a top-level array an array, so [ {...} ] isn't unrolled into an object.
        try { $marker = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($markerPath)) -NoEnumerate -ErrorAction Stop }
        catch { $problem = "'$markerPath' isn't valid JSON. Refusing." }
        if (-not $problem) {
            $markerProblem = if ($marker -isnot [System.Management.Automation.PSCustomObject]) { "it isn't a JSON object" }
            elseif (-not (($marker.schema -is [long] -or $marker.schema -is [int]) -and $marker.schema -eq 1)) { "schema must be the JSON integer 1 (got $(Get-JsonType $marker.schema))" }
            elseif ($marker.name -isnot [string] -or $marker.name.Length -eq 0) { "name must be a non-empty JSON string (got $(Get-JsonType $marker.name))" }
            elseif ($marker.name -cne $Name) { "its name is '$($marker.name)'" }
            if ($markerProblem) { $problem = "'$markerPath' doesn't describe scratch solution '$Name': $markerProblem. Refusing." }
        }
    }
    [pscustomobject]@{ Problem = $problem; Marker = $marker }
}

function Assert-ScratchTarget {
    <#
      All checks on -Root, the scratch folder and its marker. Throws on the first problem; returns what was
      validated, so the caller can check again after confirmation that nothing changed.
    #>
    $r = Assert-ScratchRoot
    $rootFull = $r.RootFull; $rootReal = $r.RootReal

    $target = Join-Path $rootFull $Name
    $info = [IO.DirectoryInfo]::new($target)
    if ($info.LinkTarget) { throw "'$target' is a symbolic link, not a scratch folder. Refusing." }
    if (-not $info.Exists) {
        if ([IO.File]::Exists($target)) { throw "'$target' is a file, not a scratch folder. Refusing." }
        throw "No scratch solution '$Name' in '$rootFull'.$(Get-StagingNote $rootFull)"
    }
    $targetReal = Resolve-RealPath $target
    if ([IO.Path]::GetDirectoryName($targetReal) -ne $rootReal) { throw "'$target' doesn't resolve to a folder directly under '$rootReal'. Refusing." }
    $targetInode = $null
    if (-not $IsWindows) {
        $ts = Get-UnixStat $target
        if ($null -eq $ts) { throw "Can't read the owner and permissions of '$target'. Refusing." }
        $targetInode = $ts.Inode
    }

    $m = Test-ScratchMarker $target
    if ($m.Problem) { throw $m.Problem }

    [pscustomobject]@{
        Target = $target; RootFull = $rootFull; RootReal = $rootReal; TargetReal = $targetReal
        RootInode = $r.RootInode; TargetInode = $targetInode; UniqueName = $m.Marker.uniqueName
    }
}

function Get-StagingCandidate([string] $RootFull) {
    <# Entries named exactly .staging-<Name>-<32 lowercase hex> directly under the root (links are listed, not followed). #>
    if (-not [IO.Directory]::Exists($RootFull)) { return }
    $pattern = '^\.staging-' + [regex]::Escape($Name) + '-[0-9a-f]{32}$'
    @([IO.Directory]::EnumerateFileSystemEntries($RootFull) | Where-Object { [IO.Path]::GetFileName($_) -cmatch $pattern } | Sort-Object)
}

function Get-StagingNote([string] $RootFull) {
    $n = @(Get-StagingCandidate $RootFull).Count
    if ($n) { " Note: $n leftover staging folder(s) from an interrupted New-ScratchSolution.ps1 run for '$Name' are in '$RootFull'; they were not touched. To review and remove them: Remove-ScratchSolution.ps1 -Name $Name -AbandonedStaging" }
}

function Read-SolutionRootPath([string] $Project) {
    <# SolutionRootPath from a staging .cdsproj (default src). Returns Problem or Value. The file is known to be a regular file. #>
    if (-not [IO.File]::Exists($Project)) { return [pscustomobject]@{ Problem = $null; Value = 'src' } }
    $len = [IO.FileInfo]::new($Project).Length
    # Zero length is refused before reading, as for the marker: a FIFO swapped in after the walk reports 0.
    if ($len -eq 0) { return [pscustomobject]@{ Problem = "'$Project' is empty"; Value = $null } }
    if ($len -gt 1MB) { return [pscustomobject]@{ Problem = "'$Project' is larger than 1 MB"; Value = $null } }
    $settings = [Xml.XmlReaderSettings]::new(); $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit; $settings.XmlResolver = $null
    try {
        $reader = [Xml.XmlReader]::Create($Project, $settings)
        try { $doc = [xml]::new(); $doc.Load($reader) } finally { $reader.Dispose() }
    }
    catch { return [pscustomobject]@{ Problem = "'$Project' isn't valid XML"; Value = $null } }
    $node = $doc.SelectSingleNode("//*[local-name()='SolutionRootPath']")
    $value = if ($node -and $node.InnerText.Trim()) { $node.InnerText.Trim() -replace '\\', '/' } else { 'src' }
    if ($value -notmatch '^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*$' -or ($value -split '/') -contains '..') {
        return [pscustomobject]@{ Problem = "'$Project' has an unsupported SolutionRootPath '$value'"; Value = $null }
    }
    [pscustomobject]@{ Problem = $null; Value = $value }
}

function Get-StagingEvidence([string] $Candidate, [string] $RootReal) {
    <#
      Everything that must hold before an abandoned staging folder may be deleted. Returns Problem (why it is
      kept, or $null) and Snapshot (its entries, compared again after confirmation). Reads no file until the
      walk has shown it is a regular file.
    #>
    $no = { param([string] $Why) [pscustomobject]@{ Problem = "'$Candidate' $Why"; Snapshot = $null } }
    $ci = [IO.FileInfo]::new($Candidate)
    if ($ci.LinkTarget -or (($ci.Exists -or [IO.Directory]::Exists($Candidate)) -and ($ci.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        return & $no 'is a symbolic link or reparse point'
    }
    if (-not [IO.Directory]::Exists($Candidate)) { return & $no "isn't a directory" }
    if ([IO.Path]::GetDirectoryName((Resolve-RealPath $Candidate)) -ne $RootReal) { return & $no "doesn't resolve to a folder directly under '$RootReal'" }
    $me = [Environment]::UserName
    $snap = [Collections.Generic.List[string]]::new()
    if (-not $IsWindows) {
        $cs = Get-UnixStat $Candidate
        if ($null -eq $cs) { return & $no "can't be checked (no owner or permissions)" }
        if ("$($cs.ItemType)" -ne 'Directory') { return & $no "isn't a directory ($($cs.ItemType))" }
        if ($cs.GetUserName() -cne $me) { return & $no "is owned by '$($cs.GetUserName())', not by '$me'" }
        if ($cs.Mode -band $GroupOrOtherWrite) { return & $no "($($cs.GetModeString())) is writable by group or others" }
        $snap.Add(". $($cs.Inode)")
    }

    # The whole tree, without following links: only regular files and folders, owned by you.
    $entries = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Stack[string]]::new(); $pending.Push($Candidate)
    while ($pending.Count) {
        foreach ($e in @([IO.Directory]::EnumerateFileSystemEntries($pending.Pop()))) {
            $rel = $e.Substring($Candidate.Length).TrimStart('/', '\') -replace '\\', '/'
            $fi = [IO.FileInfo]::new($e)
            if ($fi.LinkTarget -or ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return & $no "contains '$rel', which is a symbolic link or reparse point" }
            $isDir = [IO.Directory]::Exists($e)
            $inode = $null
            if (-not $IsWindows) {
                $st = Get-UnixStat $e
                if ($null -eq $st) { return & $no "contains '$rel', which can't be checked" }
                $type = "$($st.ItemType)"
                if ($type -notin 'File', 'Directory') { return & $no "contains '$rel', which is not a regular file or folder ($type)" }
                if ($st.GetUserName() -cne $me) { return & $no "contains '$rel', owned by '$($st.GetUserName())', not by '$me'" }
                $isDir = $type -eq 'Directory'; $inode = $st.Inode
            }
            $entries.Add([pscustomobject]@{ Rel = $rel; IsDir = $isDir })
            $snap.Add("$rel $(if ($isDir) { 'd' } else { 'f' }) $inode $(if (-not $isDir) { $fi.Length }) $($fi.LastWriteTimeUtc.Ticks)")
            if ($isDir) { $pending.Push($e) }
        }
    }

    $m = Test-ScratchMarker $Candidate
    if ($m.Problem) { return [pscustomobject]@{ Problem = "$($m.Problem) (report only; nothing deleted)"; Snapshot = $null } }
    $marker = $m.Marker
    if ($marker.uniqueName -isnot [string] -or $marker.uniqueName -cne "Scratch$Name") { return & $no "has a marker whose uniqueName isn't 'Scratch$Name' (got $(Get-JsonType $marker.uniqueName))" }
    $created = $marker.createdUtc
    if ($created -is [string]) {
        $parsed = [DateTime]::MinValue
        $created = if ([DateTime]::TryParse($created, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { $parsed } else { $null }
    }
    if ($created -isnot [DateTime]) { return & $no "has a marker whose createdUtc isn't a date (got $(Get-JsonType $marker.createdUtc))" }
    $created = $created.ToUniversalTime()

    $sr = Read-SolutionRootPath (Join-Path $Candidate "Scratch$Name.cdsproj")
    if ($sr.Problem) { return & $no "contains $($sr.Problem)" }
    $dirs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $parts = $sr.Value -split '/'
    for ($n = 1; $n -le $parts.Count; $n++) { $null = $dirs.Add(($parts[0..($n - 1)] -join '/')) }
    $null = $dirs.Add("$($sr.Value)/Other")
    $files = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($f in $MarkerFile, 'Directory.Build.props', 'Directory.Build.rsp', 'Directory.Build.targets', 'Directory.Packages.props',
        "Scratch$Name.cdsproj", 'global.json', 'nuget.config', 'packages.lock.json',
        "$($sr.Value)/Other/Solution.xml", "$($sr.Value)/Other/Customizations.xml", "$($sr.Value)/Other/Relationships.xml") { $null = $files.Add($f) }
    foreach ($e in $entries) {
        if (-not $(if ($e.IsDir) { $dirs.Contains($e.Rel) } else { $files.Contains($e.Rel) })) {
            return & $no "contains an unexpected $(if ($e.IsDir) { 'folder' } else { 'file' }) '$($e.Rel)' (New-ScratchSolution.ps1 doesn't write it)"
        }
    }

    $now = [DateTime]::UtcNow
    if ($created -gt $now.AddMinutes(5)) { return & $no "has a marker whose createdUtc ($($created.ToString('o'))) is in the future" }
    if ($now - $created -lt $StagingMinimumAge) { return & $no "is younger than 1 hour by its marker (created $($created.ToString('o')))" }
    $lastWrite = [IO.Directory]::GetLastWriteTimeUtc($Candidate)
    if ($now - $lastWrite -lt $StagingMinimumAge) { return & $no "is younger than 1 hour by its last-write time ($($lastWrite.ToString('o')))" }

    $snap.Sort([StringComparer]::Ordinal)
    [pscustomobject]@{ Problem = $null; Snapshot = ($snap -join "`n") }
}

function Remove-TreeSafely([string] $Path) {
    # Remove links first, as links (File.Delete and non-recursive Directory.Delete don't follow them).
    # The walk descends only into real directories, never into a link.
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($Path)
    while ($pending.Count) {
        foreach ($e in @([IO.Directory]::EnumerateFileSystemEntries($pending.Pop()))) {
            if ([IO.FileInfo]::new($e).LinkTarget) {
                if ([IO.Directory]::Exists($e)) { [IO.Directory]::Delete($e) } else { [IO.File]::Delete($e) }
            }
            elseif ([IO.Directory]::Exists($e)) { $pending.Push($e) }
        }
    }
    [IO.Directory]::Delete($Path, $true)
}

$repo = Resolve-RealPath (Join-Path $PSScriptRoot '..')

if ($AbandonedStaging) {
    $rootCheck = Assert-ScratchRoot
    $candidates = @(Get-StagingCandidate $rootCheck.RootFull)
    if (-not $candidates.Count) { Write-Host "No leftover staging folders for '$Name' in '$($rootCheck.RootFull)'."; return }
    $kept = [Collections.Generic.List[string]]::new()
    foreach ($c in $candidates) {
        $ev = Get-StagingEvidence $c $rootCheck.RootReal
        if ($ev.Problem) { $kept.Add($ev.Problem); Write-Host "Kept: $($ev.Problem)"; continue }
        if (-not $PSCmdlet.ShouldProcess($c, "Delete abandoned staging folder of scratch solution '$Name'")) { continue }
        # Check everything again (root, candidate, marker, every entry) right before the delete. This narrows
        # the window to the moment between this check and the delete; it doesn't close it.
        try {
            $rootAgain = Assert-ScratchRoot
            foreach ($k in 'RootFull', 'RootReal', 'RootInode') {
                if ("$($rootAgain.$k)" -cne "$($rootCheck.$k)") { throw "-Root $k was '$($rootCheck.$k)', now '$($rootAgain.$k)'." }
            }
        }
        catch { throw "'$c' changed after it was checked: $($_.Exception.Message) Nothing was deleted." }
        $again = Get-StagingEvidence $c $rootCheck.RootReal
        if ($again.Problem -or $again.Snapshot -cne $ev.Snapshot) {
            $why = if ($again.Problem) { $again.Problem } else { 'its entries are different now' }
            $kept.Add("'$c' changed after it was checked: $why"); Write-Host "Kept: '$c' changed after it was checked: $why"
            continue
        }
        Remove-TreeSafely $c
        Write-Host "Removed abandoned staging folder $c" -ForegroundColor Green
    }
    if ($kept.Count) {
        throw "Kept $($kept.Count) staging folder(s) for '$Name' whose evidence didn't hold; nothing in them was deleted. Check and remove them yourself if they are yours: $($kept -join ' | ')"
    }
    return
}

$checked = Assert-ScratchTarget
$target = $checked.Target

if ($PSCmdlet.ShouldProcess($target, "Delete scratch solution folder ($($checked.UniqueName))")) {
    # Check everything again: confirming can take as long as the user likes. This narrows the window to the
    # moment between this check and the delete; it doesn't close it (see the help above).
    try { $again = Assert-ScratchTarget }
    catch { throw "'$target' changed after it was checked: $($_.Exception.Message) Nothing was deleted." }
    foreach ($k in 'Target', 'RootReal', 'TargetReal', 'RootInode', 'TargetInode') {
        if ("$($again.$k)" -cne "$($checked.$k)") {
            throw "'$target' changed after it was checked ($k was '$($checked.$k)', now '$($again.$k)'). Nothing was deleted. Refusing."
        }
    }
    Remove-TreeSafely $target
    Write-Host "Removed scratch solution folder $target" -ForegroundColor Green
    Write-Host 'This removed local files only. A scratch solution you created in Dev is still there; delete it yourself if you no longer need it.'
}
$note = Get-StagingNote $checked.RootFull
if ($note) { Write-Host $note.Trim() }
