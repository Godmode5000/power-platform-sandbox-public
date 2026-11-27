#requires -Version 7.4
<#
.SYNOPSIS
    Offline tests for scripts/New-ScratchSolution.ps1 and scripts/Remove-ScratchSolution.ps1.
.DESCRIPTION
    Works in a temporary folder outside the repository and never in /tmp/pp-scratch itself.
    pac, az and dnx are replaced by stubs on PATH that record any launch and
    fail; the run fails if one was launched. PP_DEV_URL, PP_TENANT_ID and AZDO_ORG are set to dummy
    values, and the run fails if one of them appears in a generated file or package.

    Without -SkipBuild it also builds a scratch solution with the real `dotnet build` (NuGet restore of
    the pinned packages; nothing else is contacted) and validates both packages with
    scripts/Test-SolutionPackage.ps1, then checks that a package version drift fails the locked restore.
    Before that build it plants Directory.Build.targets, Directory.Packages.props, Directory.Build.rsp and
    nuget.config in the scratch root and its parent, and checks that none of them takes effect (and, as a
    control, that they would without the scaffold's stopper files).

    On Linux and macOS it also checks the scratch root permissions (0700, owner, parent not open to others).

    The repository's `git status` must be the same before and after. Exit code 0 = all tests passed.
.EXAMPLE
    pwsh tests/scripts/Test-ScratchSolution.Tests.ps1
.EXAMPLE
    pwsh tests/scripts/Test-ScratchSolution.Tests.ps1 -SkipBuild   # scaffold and removal checks only
#>
[CmdletBinding()]
param([switch] $SkipBuild)
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$newScript = Join-Path $root 'scripts' 'New-ScratchSolution.ps1'
$removeScript = Join-Path $root 'scripts' 'Remove-ScratchSolution.ps1'
$validator = Join-Path $root 'scripts' 'Test-SolutionPackage.ps1'
$baseDir = Join-Path $root 'src' 'solutions' 'HelloWorld'

$work = Join-Path ([IO.Path]::GetTempPath()) "scratch-solution-tests-$PID"
$scratch = Join-Path $work 'pp-scratch'
$stubs = Join-Path $work 'stubs'
$launchLog = Join-Path $work 'launches.log'
$sentinel = Join-Path $work 'sentinel'

$dummyUrl = 'https://dummyorg-7e2d.crm4.dynamics.com'
$dummyTenant = '7e2daaaa-bbbb-cccc-dddd-eeeeffff0000'
$dummyOrg = 'dummyadoorg-7e2d'
$leakPattern = ($dummyUrl, 'dummyorg-7e2d', $dummyTenant, $dummyOrg | ForEach-Object { [regex]::Escape($_) }) -join '|'

$savedEnv = @{}
foreach ($n in 'PATH', 'PP_DEV_URL', 'PP_TENANT_ID', 'AZDO_ORG') { $savedEnv[$n] = [Environment]::GetEnvironmentVariable($n) }

$script:failed = 0
function Assert-Case {
    param([string] $Name, [bool] $Condition, [string] $Detail = '')
    if ($Condition) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "FAIL  $Name  $Detail" -ForegroundColor Red }
}

function Invoke-Script {
    <# Runs a script in-process. Returns Ok (no exception), Error (message) and Text (all output streams). #>
    param([string] $Script, [hashtable] $Arguments)
    try {
        $text = (& $Script @Arguments *>&1 | Out-String)
        [pscustomobject]@{ Ok = $true; Error = ''; Text = $text }
    }
    catch { [pscustomobject]@{ Ok = $false; Error = "$($_.Exception.Message)"; Text = '' } }
}

function New-Scratch([string] $Name, [hashtable] $Extra = @{}) {
    $a = @{ Name = $Name; Root = $scratch } + $Extra
    Invoke-Script $newScript $a
}

function Remove-Scratch([string] $Name, [hashtable] $Extra = @{}) {
    $a = @{ Name = $Name; Root = $scratch; Confirm = $false } + $Extra
    Invoke-Script $removeScript $a
}

function Test-Refused {
    <# Expects the call to fail with a message matching $Pattern. #>
    param([string] $Name, $Result, [string] $Pattern)
    Assert-Case $Name ((-not $Result.Ok) -and $Result.Error -match $Pattern) "(ok: $($Result.Ok); error: '$($Result.Error)')"
}

function Invoke-Bounded {
    <#
      Runs pwsh with $Arguments in a CHILD process with a hard timeout, for cases that could block
      (a FIFO marker). A hung child is killed, so the test run itself can never hang.
    #>
    param([string[]] $Arguments, [int] $TimeoutSeconds = 30)
    $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
    foreach ($a in @('-NoProfile', '-NonInteractive') + $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        $exited = $p.WaitForExit($TimeoutSeconds * 1000)
        if (-not $exited) { $p.Kill($true); $p.WaitForExit() }
        # Without colour codes and with the error view's wrapped lines ("\n     | ") joined, so message checks
        # don't depend on where PowerShell happens to wrap.
        $text = (($out.Result + $err.Result) -replace '\x1b\[[0-9;]*m', '') -replace '\r?\n\s*\|\s?', ' '
        [pscustomobject]@{ TimedOut = -not $exited; Exit = $p.ExitCode; Text = $text }
    }
    finally { if (-not $p.HasExited) { $p.Kill($true) }; $p.Dispose() }
}

function Invoke-AtConfirmPrompt {
    <#
      Starts Remove-ScratchSolution.ps1 -Confirm in a CHILD pwsh, waits until its confirmation prompt has
      actually been printed (every check has passed by then), runs $AtPrompt, then answers Y. This
      reproduces the check-to-delete window deterministically, without sleeps. Everything is bounded by
      $TimeoutSeconds: if the prompt never appears or the child doesn't exit, the child is killed.
    #>
    param([string[]] $Arguments, [scriptblock] $AtPrompt, [int] $TimeoutSeconds = 30)
    $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
    foreach ($a in @('-NoProfile', '-File', $removeScript) + $Arguments + @('-Confirm')) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $err = $p.StandardError.ReadToEndAsync()
        $sb = [Text.StringBuilder]::new(); $buf = [char[]]::new(4096); $prompted = $false
        while (-not $prompted) {
            $left = ($deadline - [DateTime]::UtcNow).TotalMilliseconds
            if ($left -le 0) { break }
            $t = $p.StandardOutput.ReadAsync($buf, 0, $buf.Length)
            if (-not $t.Wait([int]$left) -or $t.Result -eq 0) { break }
            [void]$sb.Append($buf, 0, $t.Result)
            $prompted = $sb.ToString() -match '\[Y\] Yes'
        }
        if ($prompted) {
            & $AtPrompt
            $p.StandardInput.WriteLine('Y'); $p.StandardInput.Close()
            $rest = $p.StandardOutput.ReadToEndAsync()
        }
        $left = [Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        $exited = $p.WaitForExit([int]$left)
        if (-not $exited) { $p.Kill($true); $p.WaitForExit() }
        $text = $sb.ToString() + $(if ($prompted -and $rest.Wait(5000)) { $rest.Result }) + $(if ($err.Wait(5000)) { $err.Result })
        [pscustomobject]@{ Prompted = $prompted; TimedOut = -not $exited; Exit = $p.ExitCode; Text = $text }
    }
    finally { if (-not $p.HasExited) { $p.Kill($true) }; $p.Dispose() }
}

function Get-Entries([string] $Directory) {
    if (-not (Test-Path -LiteralPath $Directory)) { return @() }
    @([IO.Directory]::EnumerateFileSystemEntries($Directory) | ForEach-Object { [IO.Path]::GetFileName($_) } | Sort-Object)
}

function Read-Xml([string] $Path) { $d = [xml]::new(); $d.XmlResolver = $null; $d.Load($Path); $d }

function Remove-WorkDirectory {
    <# Deletes the test folder. Symlinks go first with `find -type l -delete`, which never follows them (one points at the repository). #>
    if (-not (Test-Path -LiteralPath $work)) { return }
    if (-not $IsWindows) { find $work -type l -delete }
    Remove-Item -LiteralPath $work -Recurse -Force
}

$repoBefore = (@(git -C $root status --porcelain --untracked-files=all) -join "`n")
Remove-WorkDirectory
New-Item -ItemType Directory -Force $work | Out-Null
# Owner-only: in some containers new directories are writable by others by default, and the scaffold
# refuses a root whose parent is (that's one of the checks under test).
if (-not $IsWindows) { [IO.File]::SetUnixFileMode($work, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
New-Item -ItemType Directory -Force $stubs, $sentinel | Out-Null
Set-Content (Join-Path $sentinel 'keep.txt') 'must survive'
foreach ($n in 'pac', 'az', 'dnx') {
    if ($IsWindows) { Set-Content (Join-Path $stubs "$n.cmd") "@echo $n %* >> `"$launchLog`"`r`n@exit /b 1" }
    else { $p = Join-Path $stubs $n; Set-Content $p "#!/bin/sh`necho `"$n `$*`" >> '$launchLog'`nexit 1`n"; chmod +x $p }
}

try {
    $env:PATH = $stubs + [IO.Path]::PathSeparator + $env:PATH
    $env:PP_DEV_URL = $dummyUrl
    $env:PP_TENANT_ID = $dummyTenant
    $env:AZDO_ORG = $dummyOrg

    Write-Host "`n== Static checks (the scripts are not run)" -ForegroundColor Cyan
    $allowed = @{
        $newScript    = @('Resolve-RealPath', 'Test-InsidePath', 'Test-PathEntry', 'Initialize-ScratchRoot', 'Read-Xml', 'Save-Xml', 'Join-Path',
            'Where-Object', 'ForEach-Object', 'Select-Object', 'Get-Item', 'ConvertTo-Json', 'Write-Host', 'Write-Warning', 'git')
        $removeScript = @('Resolve-RealPath', 'Test-InsidePath', 'Get-JsonType', 'Get-UnixStat', 'Assert-UnixDirectory', 'Assert-ScratchRoot',
            'Assert-ScratchTarget', 'Test-ScratchMarker', 'Get-StagingCandidate', 'Get-StagingNote', 'Get-StagingEvidence', 'Remove-TreeSafely', 'Read-SolutionRootPath',
            'Join-Path', 'Where-Object', 'Sort-Object', 'ConvertFrom-Json', 'Get-Item', 'Write-Host')
    }
    foreach ($s in $newScript, $removeScript) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($s, [ref]$null, [ref]$null)
        $commands = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Sort-Object -Unique)
        $unexpected = @($commands | Where-Object { $_ -notin $allowed[$s] })
        Assert-Case "$([IO.Path]::GetFileName($s)) calls only file and formatting commands (no pac, az, dotnet or web)" (($commands.Count -gt 0) -and -not $unexpected) "(unexpected: $($unexpected -join ', '))"
    }

    Write-Host "`n== New-ScratchSolution.ps1" -ForegroundColor Cyan
    $r = New-Scratch 'Demo'
    $demo = Join-Path $scratch 'Demo'
    Assert-Case 'valid name creates the scratch folder' ($r.Ok -and (Test-Path (Join-Path $demo 'ScratchDemo.cdsproj'))) "(error: '$($r.Error)')"
    $expectedFiles = @('.pp-scratch', 'Directory.Build.props', 'Directory.Build.rsp', 'Directory.Build.targets', 'Directory.Packages.props',
        'ScratchDemo.cdsproj', 'global.json', 'nuget.config', 'packages.lock.json', 'src') | Sort-Object
    Assert-Case 'scratch folder holds exactly the expected files' (((Get-Entries $demo) -join ',') -ceq ($expectedFiles -join ',')) "(found: $((Get-Entries $demo) -join ', '))"
    Assert-Case 'no staging folder is left behind' (@(Get-Entries $scratch | Where-Object { $_ -like '.staging-*' }).Count -eq 0)
    Assert-Case "next steps don't call the build offline and mention the NuGet restore" (($r.Text -notmatch '(?i)offline') -and ($r.Text -match 'NuGet restore may need nuget\.org')) "(output: $($r.Text))"

    $m = (Read-Xml (Join-Path $demo 'src' 'Other' 'Solution.xml')).ImportExportXml.SolutionManifest
    $b = (Read-Xml (Join-Path $baseDir 'src' 'Other' 'Solution.xml')).ImportExportXml.SolutionManifest
    Assert-Case 'UniqueName is Scratch<Name>' ($m.UniqueName -ceq 'ScratchDemo') "(got '$($m.UniqueName)')"
    Assert-Case 'version is 0.0.0.1' ($m.Version -ceq '0.0.0.1') "(got '$($m.Version)')"
    Assert-Case 'display name marks it as scratch, not for deployment' ($m.LocalizedNames.LocalizedName.description -match '^SCRATCH Demo - not for deployment$')
    Assert-Case 'publisher (name, prefix, option value prefix) is the base solution''s' (
        $m.Publisher.UniqueName -ceq $b.Publisher.UniqueName -and $m.Publisher.CustomizationPrefix -ceq $b.Publisher.CustomizationPrefix -and
        $m.Publisher.CustomizationOptionValuePrefix -ceq $b.Publisher.CustomizationOptionValuePrefix) "(got '$($m.Publisher.UniqueName)')"
    Assert-Case 'no root components' (-not $m.SelectSingleNode('RootComponents').HasChildNodes)
    foreach ($f in 'Customizations.xml', 'Relationships.xml') {
        $ok = try { $null = Read-Xml (Join-Path $demo 'src' 'Other' $f); $true } catch { $false }
        Assert-Case "$f is well-formed" $ok
    }
    $p = Read-Xml (Join-Path $demo 'ScratchDemo.cdsproj')
    $bp = Read-Xml (Join-Path $baseDir 'HelloWorld.cdsproj')
    $guid = $p.SelectSingleNode("//*[local-name()='ProjectGuid']").InnerText
    Assert-Case 'project has a new ProjectGuid' (($guid -as [guid]) -and $guid -ne $bp.SelectSingleNode("//*[local-name()='ProjectGuid']").InnerText) "(got '$guid')"
    Assert-Case 'project has no enabled ProjectReference' ($p.SelectNodes("//*[local-name()='ProjectReference']").Count -eq 0)
    Assert-Case 'package references are the base solution''s' (
        (($p.SelectNodes("//*[local-name()='PackageReference']") | ForEach-Object { "$($_.Include)=$($_.Version)" }) -join ';') -ceq
        (($bp.SelectNodes("//*[local-name()='PackageReference']") | ForEach-Object { "$($_.Include)=$($_.Version)" }) -join ';'))
    Assert-Case 'packages.lock.json is the base solution''s' ((Get-FileHash (Join-Path $demo 'packages.lock.json')).Hash -eq (Get-FileHash (Join-Path $baseDir 'packages.lock.json')).Hash)
    Assert-Case 'global.json is the repository''s' ((Get-FileHash (Join-Path $demo 'global.json')).Hash -eq (Get-FileHash (Join-Path $root 'global.json')).Hash)
    $props = Get-Content -Raw (Join-Path $demo 'Directory.Build.props')
    Assert-Case 'Directory.Build.props imports the repository''s and forces locked restore' (
        $props.Contains("<Import Project=`"$(Join-Path $root 'Directory.Build.props')`" />") -and $props -match '<RestoreLockedMode>true</RestoreLockedMode>')
    Assert-Case 'Directory.Build.props points NuGet at the folder''s own nuget.config only' ($props -match '<RestoreConfigFile>\$\(MSBuildThisFileDirectory\)nuget\.config</RestoreConfigFile>')
    $nc = Read-Xml (Join-Path $demo 'nuget.config')
    Assert-Case 'nuget.config clears inherited sources and lists nuget.org only' (
        $nc.SelectSingleNode('/configuration/packageSources/clear') -and
        (@($nc.SelectNodes('/configuration/packageSources/add') | ForEach-Object { $_.value }) -join ',') -ceq 'https://api.nuget.org/v3/index.json')
    foreach ($f in 'Directory.Build.targets', 'Directory.Packages.props') {
        $x = Read-Xml (Join-Path $demo $f)
        Assert-Case "$f is an empty stopper project" ($x.DocumentElement.Name -eq 'Project' -and -not $x.DocumentElement.SelectNodes('*').Count)
    }
    Assert-Case 'Directory.Build.rsp is an empty stopper (comment only)' (@(Get-Content (Join-Path $demo 'Directory.Build.rsp') | Where-Object { $_ -notmatch '^\s*(#|$)' }).Count -eq 0)

    if (-not $IsWindows) {
        Write-Host "`n== Scratch root permissions (Unix)" -ForegroundColor Cyan
        $ownerOnly = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        Assert-Case 'new scratch root is created owner-only (0700)' ((Get-Item -LiteralPath $scratch -Force).UnixFileMode -eq $ownerOnly) "(got $((Get-Item -LiteralPath $scratch -Force).UnixMode))"
        Assert-Case 'new scratch folder is owner-only (0700)' ((Get-Item -LiteralPath $demo -Force).UnixFileMode -eq $ownerOnly) "(got $((Get-Item -LiteralPath $demo -Force).UnixMode))"

        $open = Join-Path $work 'open-root'
        New-Item -ItemType Directory -Force $open | Out-Null
        [IO.File]::SetUnixFileMode($open, [IO.UnixFileMode]0x1FF)   # 0777
        $r = Invoke-Script $newScript @{ Name = 'Tight'; Root = $open }
        Assert-Case 'existing open root (0777) owned by the user is tightened to 0700, with a warning' (
            $r.Ok -and $r.Text -match 'Tightened -Root' -and (Get-Item -LiteralPath $open -Force).UnixFileMode -eq $ownerOnly) "(error: '$($r.Error)'; mode $((Get-Item -LiteralPath $open -Force).UnixMode))"

        $loose = Join-Path $work 'loose-parent'
        New-Item -ItemType Directory -Force $loose | Out-Null
        [IO.File]::SetUnixFileMode($loose, [IO.UnixFileMode]0x1FF)   # 0777, not sticky
        Test-Refused 'root whose parent is writable by others and not sticky is refused' (Invoke-Script $newScript @{ Name = 'Loose'; Root = (Join-Path $loose 'r') }) 'writable by others and not sticky'
        Assert-Case 'refused root under a loose parent holds no scratch folder' (-not (Test-Path (Join-Path $loose 'r' 'Loose')))

        $sticky = Join-Path $work 'sticky-parent'
        New-Item -ItemType Directory -Force $sticky | Out-Null
        [IO.File]::SetUnixFileMode($sticky, [IO.UnixFileMode]0x3FF)  # 1777, like /tmp
        $r = Invoke-Script $newScript @{ Name = 'Sticky'; Root = (Join-Path $sticky 'r') }
        Assert-Case 'root under a sticky, world-writable parent (like /tmp) is accepted' ($r.Ok) "(error: '$($r.Error)')"

        if ([Environment]::UserName -ne 'root') {
            $foreign = @('/usr', '/var', '/etc' | Where-Object { (Test-Path -LiteralPath $_) -and (Get-Item -LiteralPath $_ -Force).User -ne [Environment]::UserName }) | Select-Object -First 1
            if ($foreign) {
                Test-Refused "root owned by another user ($foreign) is refused" (Invoke-Script $newScript @{ Name = 'Foreign'; Root = $foreign }) 'is owned by'
                Assert-Case 'nothing was created in the foreign root' (-not (Test-Path -LiteralPath (Join-Path $foreign 'Foreign')))
            }
        }
    }
    $marker = Get-Content -Raw (Join-Path $demo '.pp-scratch') | ConvertFrom-Json
    Assert-Case 'marker records schema 1, name and base solution' ($marker.schema -eq 1 -and $marker.name -ceq 'Demo' -and $marker.uniqueName -ceq 'ScratchDemo' -and $marker.baseSolution -ceq 'HelloWorld')

    $before = Get-Entries $scratch
    foreach ($bad in '', '..', 'a/b', '../Demo', '1abc', 'Demo-1', 'Demo ', 'Dé', ('x' * 41)) {
        $r = New-Scratch $bad
        Assert-Case "invalid name '$bad' is rejected" (-not $r.Ok)
    }
    Assert-Case 'rejected names created nothing' (((Get-Entries $scratch) -join ',') -ceq ($before -join ','))

    Set-Content (Join-Path $demo 'src' 'mine.txt') 'user work'
    Test-Refused 'existing target folder is refused' (New-Scratch 'Demo') 'already exists'
    Assert-Case 'existing target folder is left untouched' ((Get-Content (Join-Path $demo 'src' 'mine.txt')) -eq 'user work')
    Set-Content (Join-Path $scratch 'AFile') 'x'
    Test-Refused 'existing file with the target name is refused' (New-Scratch 'AFile') 'already exists'
    if (-not $IsWindows) {
        New-Item -ItemType SymbolicLink -Path (Join-Path $scratch 'Broken') -Target (Join-Path $work 'does-not-exist') | Out-Null
        Test-Refused 'existing broken symlink with the target name is refused' (New-Scratch 'Broken') 'already exists'
    }

    Test-Refused 'relative root is refused' (Invoke-Script $newScript @{ Name = 'Rel'; Root = 'pp-scratch' }) 'must be an absolute path'
    $fileRoot = Join-Path $work 'root-is-a-file'
    [IO.File]::WriteAllText($fileRoot, 'keep')
    Test-Refused 'root that is a file is refused' (Invoke-Script $newScript @{ Name = 'FileRoot'; Root = $fileRoot }) "-Root '.*root-is-a-file' is a file, not a directory"
    Assert-Case 'root that is a file is left unchanged' ([IO.File]::Exists($fileRoot) -and [IO.File]::ReadAllText($fileRoot) -ceq 'keep')
    $inRepo = Join-Path $root ".scratch-test-$PID"
    Test-Refused 'root inside the repository is refused' (Invoke-Script $newScript @{ Name = 'InRepo'; Root = $inRepo }) 'inside \(or contains\) the repository'
    Assert-Case 'root inside the repository was not created' (-not (Test-Path -LiteralPath $inRepo))
    Test-Refused 'root inside the repository via .. is refused' (Invoke-Script $newScript @{ Name = 'InRepo'; Root = (Join-Path $root 'src' '..' "x-$PID") }) 'inside \(or contains\) the repository'
    Test-Refused 'root that contains the repository is refused' (Invoke-Script $newScript @{ Name = 'Wide'; Root = [IO.Path]::GetPathRoot($root) }) 'inside \(or contains\) the repository'
    if (-not $IsWindows) {
        $links = Join-Path $work 'links'; New-Item -ItemType Directory -Force $links | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $links 'to-repo') -Target $root | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $links 'to-sentinel') -Target $sentinel | Out-Null
        Test-Refused 'root under a symlink that points into the repository is refused' (Invoke-Script $newScript @{ Name = 'Linked'; Root = (Join-Path $links 'to-repo' 'pp') }) 'inside \(or contains\) the repository'
        Test-Refused 'root that is a symlink is refused' (Invoke-Script $newScript @{ Name = 'Linked'; Root = (Join-Path $links 'to-sentinel') }) 'symbolic link'
    }

    Test-Refused 'missing base solution is refused' (New-Scratch 'NoBase' @{ BaseSolution = 'DoesNotExist' }) 'not found'
    Assert-Case 'missing base solution created nothing' (-not (Test-Path (Join-Path $scratch 'NoBase')))

    # Fixture base solutions (outside the repository) for the cases the committed HelloWorld doesn't reach.
    $fixtures = Join-Path $work 'solutions'
    function New-FixtureBase([string] $Name, [string] $RootPath = 'src', [string] $References = '') {
        $d = Join-Path $fixtures $Name
        New-Item -ItemType Directory -Force (Join-Path $d 'src' 'Other') | Out-Null
        Copy-Item (Join-Path $baseDir 'packages.lock.json') $d
        Copy-Item (Join-Path $baseDir 'src' 'Other' 'Solution.xml') (Join-Path $d 'src' 'Other')
        $proj = (Get-Content -Raw (Join-Path $baseDir 'HelloWorld.cdsproj')) -replace '<SolutionRootPath>src</SolutionRootPath>', "<SolutionRootPath>$RootPath</SolutionRootPath>"
        if ($References) { $proj = $proj -replace '</Project>', "<ItemGroup>$References</ItemGroup></Project>" }
        Set-Content (Join-Path $d "$Name.cdsproj") $proj
    }
    New-FixtureBase 'WithPlugin' -References '<ProjectReference Include="../../plugins/X/X.csproj" />'
    $r = New-Scratch 'FromLinked' @{ BaseSolution = 'WithPlugin'; SolutionsDirectory = $fixtures }
    $fp = if ($r.Ok) { Read-Xml (Join-Path $scratch 'FromLinked' 'ScratchFromLinked.cdsproj') }
    Assert-Case 'base with an enabled ProjectReference: reference removed, with a warning' (
        $r.Ok -and $r.Text -match 'Removed 1 ProjectReference' -and $fp.SelectNodes("//*[local-name()='ProjectReference']").Count -eq 0) "(error: '$($r.Error)')"
    New-FixtureBase 'EscapingRoot' -RootPath '..'
    Test-Refused 'base with SolutionRootPath .. is refused' (New-Scratch 'Escape' @{ BaseSolution = 'EscapingRoot'; SolutionsDirectory = $fixtures }) 'unsupported SolutionRootPath'

    if (-not $SkipBuild) {
        Write-Host "`n== Parent-folder build configuration is ignored (planted in the scratch root and its parent)" -ForegroundColor Cyan
        $plantedRan = Join-Path $work 'planted-targets-ran.txt'
        $plantedPackages = Join-Path $work 'planted-packages'
        $plantedFeed = Join-Path $work 'planted-feed'
        foreach ($d in $work, $scratch) {
            Set-Content (Join-Path $d 'Directory.Build.targets') "<Project><Target Name=`"Planted`" BeforeTargets=`"Build`"><Message Importance=`"high`" Text=`"PLANTED-TARGETS-RAN`" /><WriteLinesToFile File=`"$plantedRan`" Lines=`"ran`" /></Target></Project>"
            Set-Content (Join-Path $d 'Directory.Packages.props') '<Project><PropertyGroup><PlantedPackagesProps>yes</PlantedPackagesProps></PropertyGroup></Project>'
            Set-Content (Join-Path $d 'Directory.Build.rsp') '-p:PlantedRsp=yes'
            Set-Content (Join-Path $d 'nuget.config') "<?xml version=`"1.0`" encoding=`"utf-8`"?><configuration><config><add key=`"globalPackagesFolder`" value=`"$plantedPackages`" /></config><packageSources><add key=`"planted`" value=`"$plantedFeed`" /></packageSources></configuration>"
        }
        function Get-MSBuildProperty([string] $Directory, [string] $Project) {
            Push-Location $Directory
            try { $global:LASTEXITCODE = 0; (& dotnet msbuild $Project -nologo -getProperty:PlantedPackagesProps -getProperty:PlantedRsp 2>&1 | Out-String | ConvertFrom-Json).Properties }
            finally { Pop-Location }
        }

        # Control: the same scaffold WITHOUT the stopper files, to show the planted files are live.
        $null = New-Scratch 'Control'
        $control = Join-Path $scratch 'Control'
        foreach ($f in 'Directory.Build.targets', 'Directory.Packages.props', 'Directory.Build.rsp') { Remove-Item -Force (Join-Path $control $f) }
        $cp = Get-MSBuildProperty $control 'ScratchControl.cdsproj'
        Push-Location $control
        try {
            $ctlTargets = (& dotnet msbuild ScratchControl.cdsproj -nologo -t:Planted 2>&1 | Out-String)
            $ctlNuGet = (& dotnet nuget config paths 2>&1 | Out-String)
        }
        finally { Pop-Location }
        Remove-Item -Force -ErrorAction SilentlyContinue $plantedRan
        Assert-Case 'control: without stoppers, the planted Directory.Build.targets is imported' ($ctlTargets -match 'PLANTED-TARGETS-RAN')
        Assert-Case 'control: without stoppers, the planted Directory.Packages.props and Directory.Build.rsp apply' ($cp.PlantedPackagesProps -eq 'yes' -and $cp.PlantedRsp -eq 'yes') "(got '$($cp.PlantedPackagesProps)', '$($cp.PlantedRsp)')"
        Assert-Case 'control: NuGet''s default hierarchy would read the planted nuget.config' ($ctlNuGet.Contains((Join-Path $scratch 'nuget.config')) -and $ctlNuGet.Contains((Join-Path $work 'nuget.config')))

        Write-Host "`n== Build and validate a scratch solution (real dotnet build, offline validator)" -ForegroundColor Cyan
        Push-Location $demo
        try {
            $global:LASTEXITCODE = 0
            $out = (& dotnet build . -c Release -p:SolutionPackageType=Both -nologo 2>&1 | Out-String)
            $buildExit = $LASTEXITCODE
        }
        finally { Pop-Location }
        Assert-Case 'scratch solution builds (warnings are errors, locked restore)' ($buildExit -eq 0) "(exit $buildExit)`n$out"
        Assert-Case 'planted Directory.Build.targets did not run' (($out -notmatch 'PLANTED-TARGETS-RAN') -and -not (Test-Path $plantedRan))
        $dp = Get-MSBuildProperty $demo 'ScratchDemo.cdsproj'
        Assert-Case 'planted Directory.Packages.props and Directory.Build.rsp have no effect' (-not $dp.PlantedPackagesProps -and -not $dp.PlantedRsp) "(got '$($dp.PlantedPackagesProps)', '$($dp.PlantedRsp)')"
        $assets = (Get-Content -Raw (Join-Path $demo 'obj' 'project.assets.json') | ConvertFrom-Json).project.restore
        Assert-Case 'restore read only the scratch folder''s nuget.config' ((@($assets.configFilePaths) -join ',') -ceq (Join-Path $demo 'nuget.config')) "(got $(@($assets.configFilePaths) -join ', '))"
        Assert-Case 'planted nuget.config did not move the packages folder or add a source' (
            -not "$($assets.packagesPath)".StartsWith($plantedPackages) -and -not (Test-Path $plantedPackages) -and
            (@($assets.sources.PSObject.Properties.Name) -join ',') -ceq 'https://api.nuget.org/v3/index.json') "(packagesPath $($assets.packagesPath); sources $(@($assets.sources.PSObject.Properties.Name) -join ', '))"
        $global:LASTEXITCODE = 0
        $rows = @(& $validator -SolutionProject (Join-Path $demo 'ScratchDemo.cdsproj') -PassThru)
        $valExit = $LASTEXITCODE
        Assert-Case 'Test-SolutionPackage.ps1 passes both scratch packages' ($valExit -eq 0 -and -not ($rows | Where-Object Status -EQ 'FAIL')) "(exit $valExit; $(($rows | Where-Object Status -EQ 'FAIL' | ForEach-Object { "$($_.Package)/$($_.Check): $($_.Detail)" }) -join ' | '))"
        $man = @($rows | Where-Object { $_.Check -eq 'manifest' -and $_.Status -eq 'OK' -and $_.Detail -match 'UniqueName ScratchDemo, Version 0\.0\.0\.1' })
        Assert-Case 'both manifests are ScratchDemo 0.0.0.1 (unmanaged 0, managed 1)' ($man.Count -eq 2)
        $ident = @($rows | Where-Object Check -EQ 'scratch identity')
        Assert-Case 'scratch identity is OK for ScratchDemo' ($ident.Count -eq 1 -and $ident[0].Status -eq 'OK' -and $ident[0].Detail -match 'UniqueName ScratchDemo') "(got $($ident | ForEach-Object { "$($_.Status): $($_.Detail)" }))"
        Assert-Case 'build output stays in the scratch folder' ((Test-Path (Join-Path $demo 'bin' 'Release' 'ScratchDemo.zip')) -and (Test-Path (Join-Path $demo 'bin' 'Release' 'ScratchDemo_managed.zip')))

        $r = New-Scratch 'Drift'
        $driftProj = Join-Path $scratch 'Drift' 'ScratchDrift.cdsproj'
        (Get-Content -Raw $driftProj) -replace 'Include="Microsoft.PowerApps.MSBuild.Solution" Version="[^"]+"', 'Include="Microsoft.PowerApps.MSBuild.Solution" Version="1.0.0"' | Set-Content $driftProj
        Push-Location (Join-Path $scratch 'Drift')
        try { $global:LASTEXITCODE = 0; $out = (& dotnet restore . -nologo 2>&1 | Out-String); $driftExit = $LASTEXITCODE }
        finally { Pop-Location }
        Assert-Case 'a package version that differs from the lock file fails the locked restore' ($r.Ok -and $driftExit -ne 0 -and $out -match 'NU1004') "(exit $driftExit)"

        # M3: the wrong export (here: the base solution's identity) unpacked over a scratch folder's source.
        $r = New-Scratch 'Wrong'
        $wrong = Join-Path $scratch 'Wrong'
        $wrongManifest = Join-Path $wrong 'src' 'Other' 'Solution.xml'
        (Get-Content -Raw $wrongManifest) -replace '<UniqueName>ScratchWrong</UniqueName>', "<UniqueName>$($b.UniqueName)</UniqueName>" | Set-Content -NoNewline $wrongManifest
        Push-Location $wrong
        try { $global:LASTEXITCODE = 0; $out = (& dotnet build . -c Release -p:SolutionPackageType=Both -nologo 2>&1 | Out-String); $wrongBuild = $LASTEXITCODE }
        finally { Pop-Location }
        $global:LASTEXITCODE = 0
        $rows = @(& $validator -SolutionProject (Join-Path $wrong 'ScratchWrong.cdsproj') -PassThru)
        $wrongExit = $LASTEXITCODE
        $ident = @($rows | Where-Object Check -EQ 'scratch identity')
        $man = @($rows | Where-Object { $_.Check -eq 'manifest' -and $_.Status -eq 'OK' })
        Assert-Case 'wrong export in a scratch folder: build succeeds, manifest check still passes' ($r.Ok -and $wrongBuild -eq 0 -and $man.Count -eq 2) "(build exit $wrongBuild; manifest OK rows $($man.Count))"
        Assert-Case 'wrong export in a scratch folder: scratch identity FAILs and validation exits non-zero' (
            $wrongExit -ne 0 -and $ident.Count -eq 1 -and $ident[0].Status -eq 'FAIL' -and $ident[0].Detail -match "source UniqueName '$($b.UniqueName)'") "(exit $wrongExit; $($ident | ForEach-Object { "$($_.Status): $($_.Detail)" }))"
    }

    Write-Host "`n== No environment values in generated files or packages" -ForegroundColor Cyan
    $leaks = [System.Collections.Generic.List[string]]::new()
    foreach ($f in Get-ChildItem -LiteralPath $scratch -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.LinkType }) {
        if ($f.Extension -eq '.zip') {
            $z = [IO.Compression.ZipFile]::OpenRead($f.FullName)
            try {
                foreach ($e in $z.Entries) {
                    $sr = [IO.StreamReader]::new($e.Open()); try { if ($sr.ReadToEnd() -match $leakPattern) { $leaks.Add("$($f.FullName)!$($e.FullName)") } } finally { $sr.Dispose() }
                }
            }
            finally { $z.Dispose() }
        }
        elseif ($f.Length -lt 5MB -and ([IO.File]::ReadAllText($f.FullName) -match $leakPattern)) { $leaks.Add($f.FullName) }
    }
    Assert-Case 'no PP_DEV_URL, PP_TENANT_ID or AZDO_ORG value in any scratch file or package entry' ($leaks.Count -eq 0) "(found in: $($leaks -join ', '))"

    Write-Host "`n== Remove-ScratchSolution.ps1" -ForegroundColor Cyan
    $r = Remove-Scratch 'Demo' @{ WhatIf = $true }
    Assert-Case '-WhatIf deletes nothing' ($r.Ok -and (Test-Path (Join-Path $demo '.pp-scratch'))) "(error: '$($r.Error)')"

    if (-not $IsWindows) {
        New-Item -ItemType SymbolicLink -Path (Join-Path $demo 'src' 'dir-link') -Target $sentinel | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $demo 'file-link') -Target (Join-Path $sentinel 'keep.txt') | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $demo 'broken-link') -Target (Join-Path $work 'nowhere') | Out-Null
    }
    $r = Remove-Scratch 'Demo'
    Assert-Case 'marked scratch folder is removed' ($r.Ok -and -not (Test-Path -LiteralPath $demo)) "(error: '$($r.Error)')"
    Assert-Case 'link targets outside the scratch folder survive' ((Get-Content (Join-Path $sentinel 'keep.txt')) -eq 'must survive')
    Assert-Case 'removal reminds that Dev is not touched' ($r.Text -match 'local files only')

    New-Item -ItemType Directory -Force (Join-Path $scratch 'Plain') | Out-Null
    Test-Refused 'folder without a marker is refused' (Remove-Scratch 'Plain') 'no \.pp-scratch marker'
    Assert-Case 'folder without a marker is left in place' (Test-Path (Join-Path $scratch 'Plain'))

    $null = New-Scratch 'Other'
    $otherMarker = Join-Path $scratch 'Other' '.pp-scratch'
    $good = Get-Content -Raw $otherMarker
    Set-Content $otherMarker ($good -replace '"name": "Other"', '"name": "Different"')
    Test-Refused 'marker with another name is refused' (Remove-Scratch 'Other') "doesn't describe scratch solution 'Other'"
    Set-Content $otherMarker ($good -replace '"name": "Other"', '"name": "other"')
    Test-Refused 'marker name comparison is case-sensitive' (Remove-Scratch 'Other') "doesn't describe"
    Set-Content $otherMarker ($good -replace '"schema": 1', '"schema": 2')
    Test-Refused 'marker with another schema is refused' (Remove-Scratch 'Other') "doesn't describe"
    Set-Content $otherMarker '{ not json'
    Test-Refused 'marker that is not JSON is refused' (Remove-Scratch 'Other') "isn't valid JSON"

    # Writes the Other marker, recreating the folder first if a (buggy) removal deleted it.
    function Set-OtherMarker([string] $Content) {
        if (-not (Test-Path -LiteralPath (Join-Path $scratch 'Other' 'ScratchOther.cdsproj'))) { $null = New-Scratch 'Other' }
        if (Test-Path -LiteralPath $otherMarker) { Remove-Item -Force -LiteralPath $otherMarker }
        [IO.File]::WriteAllText($otherMarker, $Content)
    }
    # Values that stringify to the expected text but have the wrong JSON type: refused, folder kept.
    $typeCases = [ordered]@{
        'schema as the string "1"' = @('{ "schema": "1", "name": "Other" }', 'schema must be the JSON integer 1 \(got String')
        'schema as the array [1]'  = @('{ "schema": [1], "name": "Other" }', 'schema must be the JSON integer 1 \(got Object\[\]')
        'schema as the float 1.0'  = @('{ "schema": 1.0, "name": "Other" }', 'schema must be the JSON integer 1 \(got Double')
        'schema missing'           = @('{ "name": "Other" }', 'schema must be the JSON integer 1 \(got none\)')
        'name as an array'         = @('{ "schema": 1, "name": ["Other"] }', 'name must be a non-empty JSON string \(got Object\[\]')
        'name as a number'         = @('{ "schema": 1, "name": 42 }', 'name must be a non-empty JSON string \(got Int64')
        'name as an empty string'  = @('{ "schema": 1, "name": "" }', 'name must be a non-empty JSON string \(got String')
        'name missing'             = @('{ "schema": 1 }', 'name must be a non-empty JSON string \(got none\)')
        'a JSON array'             = @('[1]', "isn't a JSON object")
        'a JSON number'            = @('1', "isn't a JSON object")
        'a valid marker in an array' = @('[{ "schema": 1, "name": "Other" }]', "isn't a JSON object")
    }
    foreach ($k in $typeCases.Keys) {
        Set-OtherMarker $typeCases[$k][0]
        $r = Remove-Scratch 'Other'
        Assert-Case "marker with $k is refused and the folder kept" (
            (-not $r.Ok) -and $r.Error -match $typeCases[$k][1] -and (Test-Path (Join-Path $scratch 'Other' 'ScratchOther.cdsproj'))) "(ok: $($r.Ok); error: '$($r.Error)')"
    }

    Set-OtherMarker ''
    Test-Refused 'empty marker is refused before it is read' (Remove-Scratch 'Other') 'is empty'
    if ($IsWindows -or -not (Get-Command mkfifo -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Host 'SKIP  marker that is a FIFO (needs mkfifo; Unix only)' -ForegroundColor Yellow
    }
    else {
        Remove-Item -Force -LiteralPath $otherMarker
        & mkfifo $otherMarker
        try { $c = Invoke-Bounded @('-File', $removeScript, '-Name', 'Other', '-Root', $scratch, '-Confirm:$false') }
        finally { Remove-Item -Force -LiteralPath $otherMarker -ErrorAction SilentlyContinue }
        Assert-Case 'marker that is a FIFO is refused without blocking (child process, 30 s limit)' (
            -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'is empty' -and (Test-Path (Join-Path $scratch 'Other' 'ScratchOther.cdsproj'))) "(timed out: $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"
    }
    Set-OtherMarker $good
    Assert-Case 'refused folder is left in place' (Test-Path (Join-Path $scratch 'Other' 'ScratchOther.cdsproj'))

    if (-not $IsWindows) {
        $elsewhere = Join-Path $work 'elsewhere'
        $null = Invoke-Script $newScript @{ Name = 'Real'; Root = $elsewhere }
        New-Item -ItemType SymbolicLink -Path (Join-Path $scratch 'Real') -Target (Join-Path $elsewhere 'Real') | Out-Null
        Test-Refused 'target that is a symlink to a marked folder is refused' (Remove-Scratch 'Real') 'symbolic link'
        Assert-Case 'symlinked folder and its target are left in place' ((Test-Path (Join-Path $scratch 'Real')) -and (Test-Path (Join-Path $elsewhere 'Real' '.pp-scratch')))

        Set-Content $otherMarker $good
        Remove-Item -Force $otherMarker
        New-Item -ItemType SymbolicLink -Path $otherMarker -Target (Join-Path $elsewhere 'Real' '.pp-scratch') | Out-Null
        Test-Refused 'marker that is a symlink is refused' (Remove-Scratch 'Other') 'symbolic link'

        Test-Refused 'root that is a symlink is refused' (Invoke-Script $removeScript @{ Name = 'Real'; Root = (Join-Path $work 'links' 'to-sentinel'); Confirm = $false }) 'symbolic link'
        Test-Refused 'root under a symlink into the repository is refused' (Invoke-Script $removeScript @{ Name = 'NotThere'; Root = (Join-Path $work 'links' 'to-repo'); Confirm = $false }) 'symbolic link|inside \(or contains\) the repository'
    }
    Set-Content (Join-Path $scratch 'File') 'x'
    Test-Refused 'target that is a file is refused' (Remove-Scratch 'File') 'is a file'
    Test-Refused 'missing scratch solution is reported' (Remove-Scratch 'Missing') "No scratch solution 'Missing'"
    Test-Refused 'relative root is refused' (Invoke-Script $removeScript @{ Name = 'Demo'; Root = 'pp-scratch'; Confirm = $false }) 'must be an absolute path'
    Test-Refused 'root inside the repository is refused' (Invoke-Script $removeScript @{ Name = 'NotThere'; Root = $root; Confirm = $false }) 'inside \(or contains\) the repository'
    Test-Refused 'root that contains the repository is refused' (Invoke-Script $removeScript @{ Name = 'NotThere'; Root = [IO.Path]::GetPathRoot($root); Confirm = $false }) 'inside \(or contains\) the repository'
    foreach ($bad in '..', '../x', 'a/b', '') {
        Assert-Case "invalid name '$bad' is rejected" (-not (Remove-Scratch $bad).Ok)
    }

    Write-Host "`n== Remove-ScratchSolution.ps1: root and ancestor permissions, re-check before delete (M4)" -ForegroundColor Cyan
    if ($IsWindows) {
        Write-Host 'SKIP  root and ancestor permission checks (Unix only; Windows changes and checks no permissions)' -ForegroundColor Yellow
    }
    else {
        $m4 = Join-Path $work 'm4'
        $mode = { param([string] $Path, [string] $Octal) [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode][Convert]::ToInt32($Octal, 8)) }
        # Fixture folders are created owner-only (0700) from $m4 down: in some containers new folders are
        # writable by others by default, which the checks under test would (rightly) refuse. Each case then
        # sets only the mode it is about.
        function New-OwnerOnlyDirectory([string] $Path) {
            $null = New-Item -ItemType Directory -Force $Path
            $p = $Path
            while ($p -and $p.Length -ge $m4.Length) { & $mode $p '700'; $p = [IO.Path]::GetDirectoryName($p) }
        }
        New-OwnerOnlyDirectory $m4
        # A marked scratch folder written directly (New-ScratchSolution.ps1 would refuse these layouts).
        function New-Marked([string] $RootPath, [string] $Name = 'Demo') {
            New-OwnerOnlyDirectory (Join-Path $RootPath $Name 'src')
            [IO.File]::WriteAllText((Join-Path $RootPath $Name '.pp-scratch'), "{ `"schema`": 1, `"name`": `"$Name`", `"uniqueName`": `"Scratch$Name`" }")
            Join-Path $RootPath $Name
        }
        function Remove-At([string] $RootPath, [hashtable] $Extra = @{}) {
            Invoke-Script $removeScript (@{ Name = 'Demo'; Root = $RootPath; Confirm = $false } + $Extra)
        }

        # The PowerShell 7.4 behaviour the checks rely on: UnixStat is lstat data (links not followed).
        $probe = Join-Path $m4 'api'
        foreach ($o in '777', '770', '1777', '755') { $null = New-Item -ItemType Directory -Force (Join-Path $probe "d$o"); & $mode (Join-Path $probe "d$o") $o }
        New-Item -ItemType SymbolicLink -Path (Join-Path $probe 'link') -Target (Join-Path $probe 'd777') | Out-Null
        $st = @{}; foreach ($n in 'd777', 'd770', 'd1777', 'd755', 'link') { $st[$n] = (Get-Item -LiteralPath (Join-Path $probe $n) -Force).UnixStat }
        Assert-Case 'UnixStat reports mode bits, sticky bit, owner and item type as set' (
            ($st.Values | Where-Object { $null -eq $_ }).Count -eq 0 -and
            ($st.d777.Mode -band 0xFFF) -eq 0x1FF -and ($st.d770.Mode -band 0xFFF) -eq 0x1F8 -and ($st.d755.Mode -band 0x12) -eq 0 -and
            $st.d1777.IsSticky -and -not $st.d777.IsSticky -and $st.d777.GetUserName() -ceq [Environment]::UserName -and
            "$($st.link.ItemType)" -eq 'SymbolicLink' -and "$($st.d777.ItemType)" -eq 'Directory')

        $r777 = Join-Path $m4 'root777'; $d = New-Marked $r777; & $mode $r777 '777'
        Test-Refused 'root with mode 0777 is refused' (Remove-At $r777) 'writable by group or others'
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $d '.pp-scratch'))

        $r770 = Join-Path $m4 'root770'; $d = New-Marked $r770; & $mode $r770 '770'
        Test-Refused 'root with mode 0770 is refused' (Remove-At $r770) 'writable by group or others'
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $d '.pp-scratch'))

        $r755 = Join-Path $m4 'root755'; $d = New-Marked $r755; & $mode $r755 '755'
        $r = Remove-At $r755
        Assert-Case 'root with mode 0755 (not writable by others) is accepted' ($r.Ok -and -not (Test-Path -LiteralPath $d)) "(error: '$($r.Error)')"

        $pLoose = Join-Path $m4 'parent777'; $rootP = Join-Path $pLoose 'root'; $d = New-Marked $rootP; & $mode $rootP '700'; & $mode $pLoose '777'
        Test-Refused 'root whose parent is writable by others and not sticky is refused' (Remove-At $rootP) "'$([regex]::Escape($pLoose))'.*writable by group or others"
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $d '.pp-scratch'))

        $pGroup = Join-Path $m4 'parent770'; $rootG = Join-Path $pGroup 'root'; $d = New-Marked $rootG; & $mode $rootG '700'; & $mode $pGroup '770'
        Test-Refused 'root whose parent is group-writable (even if owned by you) is refused' (Remove-At $rootG) "'$([regex]::Escape($pGroup))'.*writable by group or others"
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $d '.pp-scratch'))

        $gLoose = Join-Path $m4 'grand777'; $rootGG = Join-Path $gLoose 'parent' 'root'; $d = New-Marked $rootGG
        & $mode $rootGG '700'; & $mode (Join-Path $gLoose 'parent') '700'; & $mode $gLoose '777'
        Test-Refused 'root whose grandparent is writable by others and not sticky is refused' (Remove-At $rootGG) "'$([regex]::Escape($gLoose))'.*writable by group or others"
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $d '.pp-scratch'))

        $pSticky = Join-Path $m4 'parent1777'; $rootS = Join-Path $pSticky 'root'; $d = New-Marked $rootS; & $mode $rootS '700'; & $mode $pSticky '1777'
        $r = Remove-At $rootS
        Assert-Case 'root whose parent is writable by others but sticky (owned by you) is accepted' ($r.Ok -and -not (Test-Path -LiteralPath $d)) "(error: '$($r.Error)')"

        $tmpStat = (Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($work)) -Force).UnixStat
        if ($tmpStat -and $tmpStat.IsSticky -and ($tmpStat.Mode -band 0x2) -and $tmpStat.UserId -eq 0) {
            $rootT = Join-Path $m4 'under-tmp'; $d = New-Marked $rootT; & $mode $rootT '700'
            $r = Remove-At $rootT
            Assert-Case "root under the sticky, world-writable, root-owned $([IO.Path]::GetDirectoryName($work)) is accepted" ($r.Ok -and -not (Test-Path -LiteralPath $d)) "(error: '$($r.Error)')"
        }
        else { Write-Host "SKIP  root under a sticky, world-writable, root-owned temp folder ($([IO.Path]::GetDirectoryName($work)) isn't one here)" -ForegroundColor Yellow }

        $r = Invoke-Script $removeScript @{ Name = 'Demo'; Root = $r777; WhatIf = $true }
        Test-Refused '-WhatIf on a root writable by others is refused, not just previewed' $r 'writable by group or others'
        Assert-Case '... and its folder is left in place' (Test-Path (Join-Path $r777 'Demo' '.pp-scratch'))

        if ([Environment]::UserName -eq 'root') { Write-Host 'SKIP  root owned by another user (/usr) is refused (running as root, so /usr is your own)' -ForegroundColor Yellow }
        else { Test-Refused 'root owned by another user (/usr) is refused before any lookup' (Invoke-Script $removeScript @{ Name = 'Demo'; Root = '/usr'; Confirm = $false }) "'/usr' is owned by 'root'" }
        Write-Host 'NOT RUN  an ancestor owned by another non-root user (needs a second account or sudo; the check exists but has no fixture)' -ForegroundColor Yellow

        # Check-to-delete window: swap a path component AFTER all checks passed, at the -Confirm prompt.
        $sw = Join-Path $m4 'swap-root'; $rootW = Join-Path $sw 'parent' 'root'; $dW = New-Marked $rootW
        $victimW = Join-Path $sw 'elsewhere' 'Demo'; New-OwnerOnlyDirectory $victimW; Set-Content (Join-Path $victimW 'victim.txt') 'unmarked'
        $c = Invoke-AtConfirmPrompt @('-Name', 'Demo', '-Root', $rootW) {
            [IO.Directory]::Move($rootW, "$rootW.checked")
            New-Item -ItemType SymbolicLink -Path $rootW -Target (Join-Path $sw 'elsewhere') | Out-Null
        }
        Assert-Case 'root swapped for a link at the confirmation prompt: refused, nothing deleted' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $victimW 'victim.txt')) -and (Test-Path (Join-Path "$rootW.checked" 'Demo' '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); victim kept $(Test-Path (Join-Path $victimW 'victim.txt')); output: $($c.Text))"

        $sg = Join-Path $m4 'swap-grand'; $rootX = Join-Path $sg 'gp' 'parent' 'root'; $null = New-Marked $rootX
        $victimX = Join-Path $sg 'alt' 'parent' 'root' 'Demo'; New-OwnerOnlyDirectory $victimX; Set-Content (Join-Path $victimX 'victim.txt') 'unmarked'
        $c = Invoke-AtConfirmPrompt @('-Name', 'Demo', '-Root', $rootX) {
            [IO.Directory]::Move((Join-Path $sg 'gp'), (Join-Path $sg 'gp.checked'))
            New-Item -ItemType SymbolicLink -Path (Join-Path $sg 'gp') -Target (Join-Path $sg 'alt') | Out-Null
        }
        Assert-Case 'grandparent swapped for a link at the confirmation prompt: refused, nothing deleted' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $victimX 'victim.txt')) -and (Test-Path (Join-Path $sg 'gp.checked' 'parent' 'root' 'Demo' '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); victim kept $(Test-Path (Join-Path $victimX 'victim.txt')); output: $($c.Text))"

        $si = Join-Path $m4 'swap-target'; $null = New-Marked $si
        $c = Invoke-AtConfirmPrompt @('-Name', 'Demo', '-Root', $si) {
            [IO.Directory]::Move((Join-Path $si 'Demo'), (Join-Path $si 'Demo.checked'))
            $null = New-Marked $si   # a different folder with a valid marker, at the same path
        }
        Assert-Case 'scratch folder replaced by another marked folder at the prompt: refused, both kept' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $si 'Demo' '.pp-scratch')) -and (Test-Path (Join-Path $si 'Demo.checked' '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"

        $sn = Join-Path $m4 'confirm-plain'; $dN = New-Marked $sn
        $c = Invoke-AtConfirmPrompt @('-Name', 'Demo', '-Root', $sn) { }
        Assert-Case 'unchanged folder confirmed at the prompt is removed' ($c.Prompted -and -not $c.TimedOut -and $c.Exit -eq 0 -and -not (Test-Path -LiteralPath $dN)) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"
    }

    Write-Host "`n== Abandoned staging folders (M5)" -ForegroundColor Cyan
    # Labels: [regression] fails on the baseline for a real reason; [safety] would also "pass" on the baseline
    # only because -AbandonedStaging doesn't exist there (its guard is covered by mutation testing instead).
    if ($IsWindows -or -not (Get-Command mkfifo -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Host 'SKIP  abandoned staging folders (needs Linux or macOS and mkfifo)' -ForegroundColor Yellow
    }
    else {
        $m5 = Join-Path $work 'm5'
        $ownerOnly = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        function New-PrivateDir([string] $Path) {
            $null = New-Item -ItemType Directory -Force $Path
            $q = $Path
            while ($q -and $q.Length -ge $m5.Length) { [IO.File]::SetUnixFileMode($q, $ownerOnly); $q = [IO.Path]::GetDirectoryName($q) }
        }
        New-PrivateDir $m5
        function New-Hex { [guid]::NewGuid().ToString('N') }
        function Test-IsRegularFile([string] $Path) { $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue; $i -and "$($i.UnixStat.ItemType)" -eq 'File' }
        # Ages a staging folder: the marker's createdUtc (if it is a readable JSON object) and the folder's last-write time.
        function Set-StagingAge([string] $Staging, [double] $MarkerHours, [double] $FolderHours = $MarkerHours) {
            $mk = Join-Path $Staging '.pp-scratch'
            if (Test-IsRegularFile $mk) {
                try {
                    $m = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($mk)) -NoEnumerate -ErrorAction Stop
                    if ($m -is [System.Management.Automation.PSCustomObject] -and $m.PSObject.Properties['createdUtc']) {
                        $m.createdUtc = [DateTime]::UtcNow.AddHours(-$MarkerHours).ToString('o')
                        [IO.File]::WriteAllText($mk, ($m | ConvertTo-Json))
                    }
                }
                catch { }
            }
            [IO.Directory]::SetLastWriteTimeUtc($Staging, [DateTime]::UtcNow.AddHours(-$FolderHours))
        }
        # A realistic staging folder: a real scaffold renamed to .staging-<Name>-<hex>, aged 2 hours by default.
        function New-StagingFixture([string] $RootPath, [string] $Name, [string] $Hex = (New-Hex), [double] $Hours = 2) {
            $r = Invoke-Script $newScript @{ Name = $Name; Root = $RootPath }
            if (-not $r.Ok) { throw "staging fixture: $($r.Error)" }
            $st = Join-Path $RootPath ".staging-$Name-$Hex"
            [IO.Directory]::Move((Join-Path $RootPath $Name), $st)
            Set-StagingAge $st $Hours
            $st
        }
        function Remove-Staging([string] $RootPath, [string] $Name, [hashtable] $Extra = @{}) {
            Invoke-Script $removeScript (@{ Name = $Name; Root = $RootPath; AbandonedStaging = $true; Confirm = $false } + $Extra)
        }
        function Test-Kept([string] $Label, $Result, [string] $Pattern, [string[]] $MustExist) {
            $kept = $MustExist.Count -gt 0 -and @($MustExist | Where-Object { -not $_ -or -not (Test-Path -LiteralPath $_) }).Count -eq 0
            Assert-Case $Label ((-not $Result.Ok) -and $Result.Error -match $Pattern -and $kept) "(ok: $($Result.Ok); kept: $kept; error: '$($Result.Error)')"
        }
        # Runs New-ScratchSolution.ps1 in a child pwsh against a base whose lock file is a FIFO, so it blocks
        # inside the staging folder at the lock-file copy, then interrupts it. Waits for that state by polling
        # the file system against a deadline (no fixed sleeps); everything is killed on timeout.
        function Invoke-InterruptedNew([string] $Name, [ValidateSet('KILL', 'INT')] [string] $Signal, [int] $TimeoutSeconds = 30) {
            $fix = Join-Path $m5 "fixture-$Name"
            New-PrivateDir (Join-Path $fix 'HelloWorld')
            Copy-Item -LiteralPath (Join-Path $baseDir 'HelloWorld.cdsproj') -Destination (Join-Path $fix 'HelloWorld')
            Copy-Item -LiteralPath (Join-Path $baseDir 'src') -Destination (Join-Path $fix 'HelloWorld') -Recurse
            $fifo = Join-Path $fix 'HelloWorld' 'packages.lock.json'
            & mkfifo $fifo
            $rootI = Join-Path $m5 "int-$Name"
            $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            foreach ($a in '-NoProfile', '-NonInteractive', '-File', $newScript, '-Name', $Name, '-Root', $rootI, '-SolutionsDirectory', $fix) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
            $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
            $p = [Diagnostics.Process]::Start($psi)
            try {
                $null = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
                $reached = $false
                while (-not $reached -and -not $p.HasExited -and [DateTime]::UtcNow -lt $deadline) {
                    $reached = @(Get-ChildItem -LiteralPath $rootI -Force -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -like ".staging-$Name-*" -and (Test-Path -LiteralPath (Join-Path $_.FullName "Scratch$Name.cdsproj")) }).Count -gt 0
                    if (-not $reached) { $null = $p.WaitForExit(50) }
                }
                if ($reached) {
                    if ($Signal -eq 'KILL') { $p.Kill() }
                    else {
                        & kill -INT $p.Id
                        # Unblock the FIFO copy so the stop request can be handled, in a bounded child of its own.
                        $wsi = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
                        foreach ($a in '-c', 'printf "{}" > "$1"', 'sh', $fifo) { $wsi.ArgumentList.Add($a) }
                        $wsi.UseShellExecute = $false
                        $w = [Diagnostics.Process]::Start($wsi)
                        if (-not $w.WaitForExit(10000)) { $w.Kill() }
                        $w.Dispose()
                    }
                }
                $left = [Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                $exited = $p.WaitForExit([int]$left)
                if (-not $exited) { $p.Kill(); $p.WaitForExit() }
                $st = @(Get-ChildItem -LiteralPath $rootI -Force -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ".staging-$Name-*" })
                [pscustomobject]@{ Reached = $reached; TimedOut = -not $exited; Exit = $p.ExitCode; Root = $rootI; Staging = @($st | ForEach-Object FullName); Target = (Test-Path -LiteralPath (Join-Path $rootI $Name)) }
            }
            finally { if (-not $p.HasExited) { $p.Kill() }; $p.Dispose() }
        }

        # --- New-ScratchSolution.ps1 interrupted mid-staging ----------------------------------------------
        $k = Invoke-InterruptedNew 'Killed' 'KILL'
        $km = if ($k.Staging.Count -eq 1) { Join-Path $k.Staging[0] '.pp-scratch' }
        $kmOk = $km -and (Test-IsRegularFile $km) -and $(try { $j = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($km)) -NoEnumerate; $j.schema -eq 1 -and $j.name -ceq 'Killed' -and $j.uniqueName -ceq 'ScratchKilled' } catch { $false })
        Assert-Case '[regression] SIGKILL mid-staging leaves a staging folder that carries a complete marker' ($k.Reached -and -not $k.TimedOut -and $kmOk -and -not $k.Target) "(reached $($k.Reached); timed out $($k.TimedOut); staging $($k.Staging -join ', '); marker ok $kmOk)"

        $i = Invoke-InterruptedNew 'Stopped' 'INT'
        Assert-Case '[regression] SIGINT (Ctrl+C) mid-staging leaves no staging folder' ($i.Reached -and -not $i.TimedOut -and $i.Staging.Count -eq 0 -and -not $i.Target) "(reached $($i.Reached); timed out $($i.TimedOut); exit $($i.Exit); staging $($i.Staging -join ', '))"

        if ($k.Staging.Count -eq 1) {
            Set-StagingAge $k.Staging[0] 2
            $r = Remove-Staging $k.Root 'Killed'
            Assert-Case '[regression] -AbandonedStaging removes that real leftover once it is over 1 hour old' ($r.Ok -and -not (Test-Path -LiteralPath $k.Staging[0])) "(error: '$($r.Error)')"
        }
        else { Assert-Case '[regression] -AbandonedStaging removes that real leftover once it is over 1 hour old' $false '(no leftover from the SIGKILL case to clean up)' }

        # --- Eligible candidates, normal removal, -WhatIf, exact names ------------------------------------
        $rs = Join-Path $m5 'root'; New-PrivateDir $rs
        $old = New-StagingFixture $rs 'Old'
        $null = Invoke-Script $newScript @{ Name = 'Old'; Root = $rs }   # the main folder, created after the leftover
        $r = Remove-Staging $rs 'Old'
        Assert-Case '[regression] -AbandonedStaging removes an eligible staging folder and leaves the main folder alone' (
            $r.Ok -and -not (Test-Path -LiteralPath $old) -and (Test-Path (Join-Path $rs 'Old' '.pp-scratch'))) "(error: '$($r.Error)')"

        $noted = New-StagingFixture $rs 'Noted'
        $null = Invoke-Script $newScript @{ Name = 'Noted'; Root = $rs }
        $r = Invoke-Script $removeScript @{ Name = 'Noted'; Root = $rs; Confirm = $false }
        Assert-Case '[regression] normal removal leaves staging folders and prints a note about them' (
            $r.Ok -and -not (Test-Path -LiteralPath (Join-Path $rs 'Noted')) -and (Test-Path -LiteralPath $noted) -and $r.Text -match 'leftover staging folder') "(ok $($r.Ok); output: $($r.Text); error: '$($r.Error)')"

        $wi = New-StagingFixture $rs 'WhatIf'
        $r = Invoke-Script $removeScript @{ Name = 'WhatIf'; Root = $rs; AbandonedStaging = $true; WhatIf = $true }
        Assert-Case '[safety] -AbandonedStaging -WhatIf deletes nothing' ($r.Ok -and (Test-Path -LiteralPath $wi)) "(error: '$($r.Error)')"

        $hex = New-Hex
        $look = foreach ($n in ".staging-Look-$($hex.Substring(1))", ".staging-Look-$($hex.ToUpperInvariant())", ".staging-Look-$hex-x", ".staging-look-$hex", ".staging-Looks-$hex", "x.staging-Look-$hex", ".staging-Look-$hex.bak") {
            $d = Join-Path $rs $n; New-PrivateDir $d; [IO.File]::WriteAllText((Join-Path $d '.pp-scratch'), '{ "schema": 1, "name": "Look", "uniqueName": "ScratchLook" }'); Set-StagingAge $d 2; $d
        }
        $r = Remove-Staging $rs 'Look'
        Assert-Case '[safety] only exact .staging-<Name>-<32 lowercase hex> names are candidates; lookalikes are untouched' (
            $r.Ok -and $r.Text -match 'No leftover staging folders' -and @($look | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0) "(error: '$($r.Error)'; output: $($r.Text))"

        # --- Candidates that must be kept (report-only), each with its own -Name ---------------------------
        $st = New-StagingFixture $rs 'Young' -Hours 0
        Test-Kept '[safety] too young by marker and folder: kept' (Remove-Staging $rs 'Young') 'younger than 1 hour' $st
        $st = New-StagingFixture $rs 'YoungDir'; [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow)
        Test-Kept '[safety] folder last-write time under 1 hour (marker old): kept' (Remove-Staging $rs 'YoungDir') 'younger than 1 hour' $st
        $st = New-StagingFixture $rs 'YoungMarker'; Set-StagingAge $st 0 2
        Test-Kept '[safety] marker createdUtc under 1 hour (folder old): kept' (Remove-Staging $rs 'YoungMarker') 'younger than 1 hour' $st
        $st = New-StagingFixture $rs 'Future'; Set-StagingAge $st -3 2
        Test-Kept '[safety] marker createdUtc in the future: kept' (Remove-Staging $rs 'Future') 'in the future' $st

        $markerCases = [ordered]@{
            'NoMarker'    = @($null, 'no \.pp-scratch marker')
            'Partial'     = @('{ "schema": 1, "name": "Partial", "uniq', "isn't valid JSON")
            'WrongName'   = @('{ "schema": 1, "name": "Other", "uniqueName": "ScratchWrongName", "createdUtc": "2000-01-01T00:00:00.0000000Z" }', "its name is 'Other'")
            'WrongUnique' = @('{ "schema": 1, "name": "WrongUnique", "uniqueName": "ScratchOther", "createdUtc": "2000-01-01T00:00:00.0000000Z" }', 'uniqueName')
            'SchemaText'  = @('{ "schema": "1", "name": "SchemaText", "uniqueName": "ScratchSchemaText", "createdUtc": "2000-01-01T00:00:00.0000000Z" }', 'schema must be the JSON integer 1')
            'ArrayMarker' = @('[ { "schema": 1, "name": "ArrayMarker", "uniqueName": "ScratchArrayMarker", "createdUtc": "2000-01-01T00:00:00.0000000Z" } ]', "isn't a JSON object")
            'EmptyMarker' = @('', 'is empty')
            'NoCreated'   = @('{ "schema": 1, "name": "NoCreated", "uniqueName": "ScratchNoCreated" }', 'createdUtc')
            'BadCreated'  = @('{ "schema": 1, "name": "BadCreated", "uniqueName": "ScratchBadCreated", "createdUtc": "yesterday" }', 'createdUtc')
        }
        foreach ($n in $markerCases.Keys) {
            $st = New-StagingFixture $rs $n
            $mk = Join-Path $st '.pp-scratch'
            if ($null -eq $markerCases[$n][0]) { Remove-Item -LiteralPath $mk -Force } else { [IO.File]::WriteAllText($mk, $markerCases[$n][0]) }
            [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow.AddHours(-2))
            Test-Kept "[safety] marker case '$n': kept, report only" (Remove-Staging $rs $n) $markerCases[$n][1] $st
        }
        $st = New-StagingFixture $rs 'TmpMarker'
        [IO.File]::Move((Join-Path $st '.pp-scratch'), (Join-Path $st '.pp-scratch.tmp')); [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow.AddHours(-2))
        Test-Kept '[safety] only a half-written .pp-scratch.tmp (no marker): kept' (Remove-Staging $rs 'TmpMarker') 'no \.pp-scratch marker|unexpected' $st

        $st = New-StagingFixture $rs 'ExtraTop'; [IO.File]::WriteAllText((Join-Path $st 'evil.txt'), 'x'); [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow.AddHours(-2))
        Test-Kept '[safety] unexpected top-level file: kept' (Remove-Staging $rs 'ExtraTop') "unexpected.*evil\.txt" $st
        $st = New-StagingFixture $rs 'ExtraNested'; [IO.File]::WriteAllText((Join-Path $st 'src' 'Other' 'evil.txt'), 'x')
        Test-Kept '[safety] unexpected nested file (src/Other/evil.txt): kept' (Remove-Staging $rs 'ExtraNested') "unexpected.*src/Other/evil\.txt" $st
        $st = New-StagingFixture $rs 'ExtraDir'; $null = New-Item -ItemType Directory (Join-Path $st 'src' 'Other' 'sub')
        Test-Kept '[safety] unexpected nested folder: kept' (Remove-Staging $rs 'ExtraDir') "unexpected.*src/Other/sub" $st
        $victimFile = Join-Path $m5 'victim-file.txt'; Set-Content $victimFile 'must survive'
        $st = New-StagingFixture $rs 'NestedLink'; New-Item -ItemType SymbolicLink -Path (Join-Path $st 'src' 'Other' 'link') -Target $victimFile | Out-Null
        Test-Kept '[safety] symbolic link inside (src/Other/link): kept, target untouched' (Remove-Staging $rs 'NestedLink') 'symbolic link' @($st, $victimFile)
        $st = New-StagingFixture $rs 'LinkedXml'; Remove-Item -LiteralPath (Join-Path $st 'src' 'Other' 'Solution.xml'); New-Item -ItemType SymbolicLink -Path (Join-Path $st 'src' 'Other' 'Solution.xml') -Target $victimFile | Out-Null
        Test-Kept '[safety] expected file name that is a symbolic link: kept' (Remove-Staging $rs 'LinkedXml') 'symbolic link' @($st, $victimFile)

        $real = New-StagingFixture (Join-Path $m5 'linked-target') 'LinkSt' -Hex ($hexL = New-Hex)
        New-Item -ItemType SymbolicLink -Path (Join-Path $rs ".staging-LinkSt-$hexL") -Target $real | Out-Null
        Test-Kept '[safety] staging folder that is a symbolic link: kept, its target untouched' (Remove-Staging $rs 'LinkSt') 'symbolic link' @((Join-Path $rs ".staging-LinkSt-$hexL"), (Join-Path $real '.pp-scratch'))
        $sf = Join-Path $rs ".staging-FileSt-$(New-Hex)"; Set-Content $sf 'x'
        Test-Kept '[safety] file with a staging name: kept' (Remove-Staging $rs 'FileSt') "isn't a directory" $sf
        $st = New-StagingFixture $rs 'Loose'; [IO.File]::SetUnixFileMode($st, [IO.UnixFileMode][Convert]::ToInt32('777', 8)); [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow.AddHours(-2))
        Test-Kept '[safety] staging folder writable by group or others: kept' (Remove-Staging $rs 'Loose') 'writable by group or others' $st

        # FIFOs: run in a bounded child, because reading one would block.
        foreach ($fc in @(@('FifoMarker', '.pp-scratch', 'not a regular file|is empty'), @('FifoNested', 'src/Other/Solution.xml', 'not a regular file'), @('FifoProject', 'ScratchFifoProject.cdsproj', 'not a regular file'))) {
            $st = New-StagingFixture $rs $fc[0]
            $f = Join-Path $st $fc[1]; Remove-Item -LiteralPath $f -Force; & mkfifo $f
            [IO.Directory]::SetLastWriteTimeUtc($st, [DateTime]::UtcNow.AddHours(-2))
            $c = Invoke-Bounded @('-File', $removeScript, '-Name', $fc[0], '-Root', $rs, '-AbandonedStaging', '-Confirm:$false')
            Assert-Case "[safety] FIFO at $($fc[1]): kept without blocking (child process, 30 s limit)" (
                -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match $fc[2] -and (Test-Path -LiteralPath $st)) "(timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"
        }

        $loose = Join-Path $m5 'loose-root'; $looseSt = New-StagingFixture (New-Item -ItemType Directory -Force $loose).FullName 'LooseRoot'
        [IO.File]::SetUnixFileMode($loose, [IO.UnixFileMode][Convert]::ToInt32('777', 8))
        Test-Kept '[safety] root writable by others (M4): refused before any candidate is touched' (Remove-Staging $loose 'LooseRoot') 'writable by group or others' $looseSt

        # --- Swaps at the confirmation prompt ------------------------------------------------------------
        $sw = Join-Path $m5 'swap-cand'; New-PrivateDir $sw; $hexA = New-Hex; $candA = New-StagingFixture $sw 'SwapCand' -Hex $hexA
        $victimA = Join-Path $m5 'victim-a'; New-PrivateDir $victimA; Set-Content (Join-Path $victimA 'victim.txt') 'unmarked'
        $c = Invoke-AtConfirmPrompt @('-Name', 'SwapCand', '-Root', $sw, '-AbandonedStaging') {
            [IO.Directory]::Move($candA, "$candA.checked"); New-Item -ItemType SymbolicLink -Path $candA -Target $victimA | Out-Null
        }
        Assert-Case '[safety] candidate swapped for a link at the prompt: refused, victim and original kept' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $victimA 'victim.txt')) -and (Test-Path (Join-Path "$candA.checked" '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"

        $sw = Join-Path $m5 'swap-content'; New-PrivateDir $sw; $candC = New-StagingFixture $sw 'SwapContent'
        $c = Invoke-AtConfirmPrompt @('-Name', 'SwapContent', '-Root', $sw, '-AbandonedStaging') { [IO.File]::WriteAllText((Join-Path $candC 'added-late.txt'), 'x') }
        Assert-Case '[safety] file added to the candidate at the prompt: refused, candidate kept' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and (Test-Path (Join-Path $candC 'added-late.txt'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"

        $sr = Join-Path $m5 'swap-root'; $rootR = Join-Path $sr 'parent' 'root'; New-PrivateDir $rootR; $hexR = New-Hex; $null = New-StagingFixture $rootR 'SwapRoot' -Hex $hexR
        $victimR = Join-Path $sr 'elsewhere' ".staging-SwapRoot-$hexR"; New-PrivateDir $victimR; Set-Content (Join-Path $victimR 'victim.txt') 'unmarked'
        $c = Invoke-AtConfirmPrompt @('-Name', 'SwapRoot', '-Root', $rootR, '-AbandonedStaging') {
            [IO.Directory]::Move($rootR, "$rootR.checked"); New-Item -ItemType SymbolicLink -Path $rootR -Target (Join-Path $sr 'elsewhere') | Out-Null
        }
        Assert-Case '[safety] root swapped for a link at the prompt: refused, victim and original kept' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $victimR 'victim.txt')) -and (Test-Path (Join-Path "$rootR.checked" ".staging-SwapRoot-$hexR" '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"

        $sg = Join-Path $m5 'swap-grand'; $rootG = Join-Path $sg 'gp' 'parent' 'root'; New-PrivateDir $rootG; $hexG = New-Hex; $null = New-StagingFixture $rootG 'SwapGrand' -Hex $hexG
        $victimG = Join-Path $sg 'alt' 'parent' 'root' ".staging-SwapGrand-$hexG"; New-PrivateDir $victimG; Set-Content (Join-Path $victimG 'victim.txt') 'unmarked'
        $c = Invoke-AtConfirmPrompt @('-Name', 'SwapGrand', '-Root', $rootG, '-AbandonedStaging') {
            [IO.Directory]::Move((Join-Path $sg 'gp'), (Join-Path $sg 'gp.checked')); New-Item -ItemType SymbolicLink -Path (Join-Path $sg 'gp') -Target (Join-Path $sg 'alt') | Out-Null
        }
        Assert-Case '[safety] grandparent swapped for a link at the prompt: refused, victim and original kept' (
            $c.Prompted -and -not $c.TimedOut -and $c.Exit -ne 0 -and $c.Text -match 'changed after it was checked' -and
            (Test-Path (Join-Path $victimG 'victim.txt')) -and (Test-Path (Join-Path $sg 'gp.checked' 'parent' 'root' ".staging-SwapGrand-$hexG" '.pp-scratch'))) "(prompted $($c.Prompted); timed out $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"
    }

    Write-Host "`n== Nothing else was touched" -ForegroundColor Cyan
    Assert-Case 'no pac, az or dnx was launched' (-not (Test-Path $launchLog)) "($(if (Test-Path $launchLog) { (Get-Content $launchLog) -join '; ' }))"
    $repoAfter = (@(git -C $root status --porcelain --untracked-files=all) -join "`n")
    Assert-Case 'repository git status is unchanged' ($repoAfter -ceq $repoBefore) "(before: '$repoBefore'; after: '$repoAfter')"
}
finally {
    foreach ($n in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($n, $savedEnv[$n]) }
    Remove-WorkDirectory
}

if ($script:failed) { Write-Host "`n$script:failed test(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll tests passed." -ForegroundColor Green
exit 0
