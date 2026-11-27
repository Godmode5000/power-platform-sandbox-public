#requires -Version 7.2
<#
.SYNOPSIS
    Offline fixture tests for scripts/Test-SolutionPackage.ps1.
.DESCRIPTION
    Builds small fixture solutions (a .cdsproj, src/Other/Solution.xml and the two zips) in a
    temporary folder and checks that the script passes or fails them as expected. It contacts
    nothing and writes nothing into the repository.

    The plugin-assembly cases use the REAL plugin build output, so build first:
        dotnet build HelloWorld.slnx -c Release
    They cover the state after the plugin is linked to the solution (docs/plugins.md), which the
    committed HelloWorld solution doesn't reach yet:
      - net462, strong-name signed      -> passes
      - net10.0 build                   -> fails (wrong target framework)
      - signed flag cleared             -> fails (not strong-name signed)
      - missing, or not linked, or outside PluginAssemblies/ -> fails
    The scratch identity cases add a .pp-scratch marker (as New-ScratchSolution.ps1 writes it) next
    to the fixture .cdsproj; without a marker the check must not appear at all.

    Exit code 0 = all tests passed.
.EXAMPLE
    pwsh tests/scripts/Test-SolutionPackage.Tests.ps1
#>
[CmdletBinding()]
param([string] $Configuration = 'Release')
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$script = Join-Path $root 'scripts' 'Test-SolutionPackage.ps1'
$pluginProject = Join-Path $root 'src' 'plugins' 'HelloWorld.Plugins' 'HelloWorld.Plugins.csproj'
$pluginBin = Join-Path $root 'src' 'plugins' 'HelloWorld.Plugins' 'bin' $Configuration
$sourceManifest = Get-Content -Raw (Join-Path $root 'src' 'solutions' 'HelloWorld' 'src' 'Other' 'Solution.xml')

$dll462 = Join-Path $pluginBin 'net462' 'HelloWorld.Plugins.dll'
$dll10 = Join-Path $pluginBin 'net10.0' 'HelloWorld.Plugins.dll'
foreach ($d in $dll462, $dll10) {
    if (-not (Test-Path $d)) { Write-Host "Missing $d. Build first: dotnet build HelloWorld.slnx -c $Configuration" -ForegroundColor Red; exit 1 }
}
$bytes462 = [IO.File]::ReadAllBytes($dll462)
$bytes10 = [IO.File]::ReadAllBytes($dll10)

# A copy of the net462 assembly with the CLR header's StrongNameSigned flag (0x8) cleared:
# it keeps its public key but is no longer marked as signed.
$bytesUnsigned = [byte[]]$bytes462.Clone()
$ms = [IO.MemoryStream]::new($bytes462)
$pe = [System.Reflection.PortableExecutable.PEReader]::new($ms)
$flagsAt = $pe.PEHeaders.CorHeaderStartOffset + 16   # cb(4) + major(2) + minor(2) + MetaData directory(8)
$pe.Dispose(); $ms.Dispose()
$bytesUnsigned[$flagsAt] = $bytesUnsigned[$flagsAt] -band 0xF7

$work = Join-Path ([IO.Path]::GetTempPath()) "solution-package-tests-$PID"
New-Item -ItemType Directory -Force $work | Out-Null

$script:failed = 0
function Assert-Case {
    param([string] $Name, [bool] $Condition, [string] $Detail = '')
    if ($Condition) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "FAIL  $Name  $Detail" -ForegroundColor Red }
}

function Get-BaseEntries([string] $Managed) {
    $utf8 = [Text.UTF8Encoding]::new($false)
    [ordered]@{
        'solution.xml'        = $utf8.GetBytes(($sourceManifest -replace '<Managed>\d</Managed>', "<Managed>$Managed</Managed>"))
        'customizations.xml'  = $utf8.GetBytes('<?xml version="1.0" encoding="utf-8"?><ImportExportXml><Entities /></ImportExportXml>')
        '[Content_Types].xml' = $utf8.GetBytes('<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="xml" ContentType="application/octet-stream" /></Types>')
    }
}

function Write-Zip([string] $Path, $Entries) {
    $fs = [IO.File]::Create($Path)
    $zip = [IO.Compression.ZipArchive]::new($fs, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($k in $Entries.Keys) {
            $s = $zip.CreateEntry($k).Open()
            try { $s.Write($Entries[$k], 0, $Entries[$k].Length) } finally { $s.Dispose() }
        }
    }
    finally { $zip.Dispose(); $fs.Dispose() }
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
        [pscustomobject]@{ TimedOut = -not $exited; Exit = $p.ExitCode; Text = $out.Result + $err.Result }
    }
    finally { if (-not $p.HasExited) { $p.Kill($true) }; $p.Dispose() }
}

function Invoke-Case {
    <#
      Builds a fixture solution and runs the script on it.
      -Reference: ProjectReference Include values to enable in the fixture .cdsproj ('plugin' = the real plugin project).
      -Change:    scriptblock receiving the unmanaged and managed entry tables, to break them.
      -ProjectName: base name of the fixture .cdsproj and its zips (default HelloWorld).
      -Marker:    text of a .pp-scratch marker next to the .cdsproj (omit for none).
      -MarkerKind: File (default), Link (symlink to a file holding -Marker) or Directory.
      -PresetExitCode: value of $LASTEXITCODE just before the in-process call (default 0), to show the
                  script sets its own exit code instead of leaving a stale one.
    #>
    param([Parameter(Position = 0)] [string] $Case, [Parameter(Position = 1)] [scriptblock] $Change,
        [string[]] $Reference = @(), [switch] $OmitManaged, [string] $ProjectName = 'HelloWorld',
        [AllowNull()] [string] $Marker = $null, [ValidateSet('File', 'Link', 'Directory')] [string] $MarkerKind = 'File',
        [int] $PresetExitCode = 0)
    $dir = Join-Path $work $Case 'HelloWorld'
    New-Item -ItemType Directory -Force (Join-Path $dir 'src' 'Other'), (Join-Path $dir 'bin' 'Release') | Out-Null
    Set-Content (Join-Path $dir 'src' 'Other' 'Solution.xml') $sourceManifest -NoNewline
    $refs = foreach ($r in $Reference) {
        $inc = if ($r -eq 'plugin') { [IO.Path]::GetRelativePath($dir, $pluginProject) } else { $r }
        "    <ProjectReference Include=`"$inc`" AdditionalProperties=`"TargetFramework=net462`" />"
    }
    $cdsproj = @"
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="15.0" DefaultTargets="Build" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup><SolutionRootPath>src</SolutionRootPath></PropertyGroup>
  <ItemGroup>
    <!-- <ProjectReference Include="commented/out/Ignored.csproj" /> -->
$($refs -join "`n")
  </ItemGroup>
</Project>
"@
    Set-Content (Join-Path $dir "$ProjectName.cdsproj") $cdsproj
    $markerPath = Join-Path $dir '.pp-scratch'
    if ($MarkerKind -eq 'Directory') { New-Item -ItemType Directory $markerPath | Out-Null }
    elseif ($PSBoundParameters.ContainsKey('Marker')) {
        $markerFile = if ($MarkerKind -eq 'Link') { Join-Path $work $Case 'marker-target.json' } else { $markerPath }
        [IO.File]::WriteAllText($markerFile, $Marker)
        if ($MarkerKind -eq 'Link') { New-Item -ItemType SymbolicLink -Path $markerPath -Target $markerFile | Out-Null }
    }
    $u = Get-BaseEntries '0'; $m = Get-BaseEntries '1'
    if ($Change) { & $Change $u $m }
    Write-Zip (Join-Path $dir 'bin' 'Release' "$ProjectName.zip") $u
    if (-not $OmitManaged) { Write-Zip (Join-Path $dir 'bin' 'Release' "${ProjectName}_managed.zip") $m }
    $global:LASTEXITCODE = $PresetExitCode
    $rows = @(& $script -SolutionProject (Join-Path $dir "$ProjectName.cdsproj") -PassThru)
    [pscustomobject]@{ Rows = $rows; Exit = $LASTEXITCODE }
}

function Test-Case {
    <#
      Expects: exit code ($Exit), and for package $Package (default: both) a row $Check with $Status
      whose Detail matches $Pattern. With -Exit 0, also expects no FAIL row at all.
    #>
    param([string] $Name, $Result, [int] $Exit, [string] $Check, [string] $Status, [string] $Pattern = '.',
        [string[]] $Package = @('HelloWorld.zip', 'HelloWorld_managed.zip'))
    $ok = $Result.Exit -eq $Exit
    if ($Exit -eq 0 -and ($Result.Rows | Where-Object Status -EQ 'FAIL')) { $ok = $false }
    $details = foreach ($p in $Package) {
        $row = $Result.Rows | Where-Object { $_.Package -eq $p -and $_.Check -eq $Check }
        if (-not ($row -and $row.Status -eq $Status -and $row.Detail -match $Pattern)) { $ok = $false }
        "$p/$Check = $($row.Status): $($row.Detail)"
    }
    Assert-Case $Name $ok "(exit $($Result.Exit); $($details -join ' | '))"
}

$pluginPath = 'PluginAssemblies/HelloWorldPlugins-2f6b0b6e-0000-0000-0000-000000000001/HelloWorldPlugins.dll'

try {
    Write-Host "`n== Test-SolutionPackage.ps1, plugin not linked (the committed HelloWorld state)" -ForegroundColor Cyan

    $r = Invoke-Case 'valid'
    Test-Case 'valid unmanaged + managed packages pass' $r 0 'manifest' 'OK' 'Managed [01]$'
    Test-Case 'no plugin linked: assembly check is SKIP, not OK' $r 0 'plugin assemblies' 'SKIP' 'plugin not linked yet'
    Assert-Case 'no .pp-scratch marker: no scratch identity row' (-not ($r.Rows | Where-Object Check -EQ 'scratch identity'))

    $r = Invoke-Case 'missing-managed' -OmitManaged
    Test-Case 'missing managed zip fails' $r 1 'package' 'FAIL' 'not found' -Package 'HelloWorld_managed.zip'

    $r = Invoke-Case 'swapped' { param($u, $m) $u['solution.xml'] = $m['solution.xml'] }
    Test-Case 'managed package under the unmanaged name fails' $r 1 'manifest' 'FAIL' "Managed is '1', expected '0'" -Package 'HelloWorld.zip'

    $r = Invoke-Case 'no-customizations' { param($u, $m) $u.Remove('customizations.xml'); $m.Remove('customizations.xml') }
    Test-Case 'missing customizations.xml fails' $r 1 'required files' 'FAIL' 'customizations\.xml'

    $r = Invoke-Case 'bad-xml' { param($u, $m) $u['customizations.xml'] = [Text.Encoding]::UTF8.GetBytes('<ImportExportXml><Entities>') }
    Test-Case 'malformed XML fails' $r 1 'well-formed XML' 'FAIL' 'customizations\.xml' -Package 'HelloWorld.zip'

    $r = Invoke-Case 'wrong-name' { param($u, $m)
        foreach ($t in $u, $m) { $t['solution.xml'] = [Text.Encoding]::UTF8.GetBytes(([Text.Encoding]::UTF8.GetString($t['solution.xml']) -replace '<UniqueName>HelloWorld</UniqueName>', '<UniqueName>Other</UniqueName>')) } }
    Test-Case 'UniqueName different from source fails' $r 1 'manifest' 'FAIL' "UniqueName 'Other'"

    $r = Invoke-Case 'bad-version' { param($u, $m)
        $u['solution.xml'] = [Text.Encoding]::UTF8.GetBytes(([Text.Encoding]::UTF8.GetString($u['solution.xml']) -replace '<Version>1.0</Version>', '<Version>1.0.x</Version>')) }
    Test-Case 'malformed Version fails' $r 1 'manifest' 'FAIL' "Version '1.0.x'" -Package 'HelloWorld.zip'

    $r = Invoke-Case 'other-version' { param($u, $m)
        $m['solution.xml'] = [Text.Encoding]::UTF8.GetBytes(([Text.Encoding]::UTF8.GetString($m['solution.xml']) -replace '<Version>1.0</Version>', '<Version>1.0.0.1</Version>')) }
    Test-Case 'Version different from source fails' $r 1 'manifest' 'FAIL' "isn't the source's '1.0'" -Package 'HelloWorld_managed.zip'

    $r = Invoke-Case 'pdb' { param($u, $m) $u['PluginAssemblies/x/HelloWorldPlugins.pdb'] = [byte[]](1, 2, 3); $m['Other/key.snk'] = [byte[]](1) }
    Test-Case 'build or secret files fail' $r 1 'no build or secret files' 'FAIL' '\.(pdb|snk)'

    $r = Invoke-Case 'dll-not-linked' { param($u, $m) $u[$pluginPath] = $bytes462 }
    Test-Case 'DLL in the package without a linked project fails' $r 1 'plugin assemblies' 'FAIL' "isn't built by an enabled ProjectReference" -Package 'HelloWorld.zip'

    Write-Host "`n== Test-SolutionPackage.ps1, exit codes (in-process and standalone)" -ForegroundColor Cyan
    # In-process: the caller's $LASTEXITCODE is stale (7) before the call; the script must set its own.
    $r = Invoke-Case 'exit-pass' -PresetExitCode 7
    Assert-Case '[regression] passing run in an existing session sets exit code 0 (was 7 before the call)' ($r.Exit -eq 0 -and -not ($r.Rows | Where-Object Status -EQ 'FAIL')) "(exit $($r.Exit))"
    $r = Invoke-Case 'exit-fail' -OmitManaged -PresetExitCode 7
    Assert-Case 'failing run in an existing session still sets exit code 1 (was 7 before the call)' ($r.Exit -eq 1 -and ($r.Rows | Where-Object Status -EQ 'FAIL')) "(exit $($r.Exit))"
    $r = Invoke-Case 'exit-fail-zero' -OmitManaged
    Assert-Case 'failing run in an existing session sets exit code 1 (was 0 before the call)' ($r.Exit -eq 1) "(exit $($r.Exit))"
    # Standalone, as CI and the docs run it: a new pwsh process; its exit code must be 0 or 1. Bounded.
    foreach ($sc in @(@('exit-pass', 0), @('exit-fail', 1))) {
        $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        foreach ($a in '-NoProfile', '-NonInteractive', '-File', $script, '-SolutionProject', (Join-Path $work $sc[0] 'HelloWorld' 'HelloWorld.cdsproj')) { $psi.ArgumentList.Add($a) }
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
        $proc = [Diagnostics.Process]::Start($psi)
        try {
            $o = $proc.StandardOutput.ReadToEndAsync(); $null = $proc.StandardError.ReadToEndAsync()
            $done = $proc.WaitForExit(60000); if (-not $done) { $proc.Kill($true); $proc.WaitForExit() }
            $table = $o.Wait(5000) -and $o.Result -match 'manifest'
            Assert-Case "standalone 'pwsh -File' run ($($sc[0])) exits with $($sc[1]) and prints the table" ($done -and $proc.ExitCode -eq $sc[1] -and $table) "(exited $done; exit $($proc.ExitCode); table $table)"
        }
        finally { if (-not $proc.HasExited) { $proc.Kill($true) }; $proc.Dispose() }
    }

    Write-Host "`n== Test-SolutionPackage.ps1, scratch identity (.pp-scratch marker next to the .cdsproj)" -ForegroundColor Cyan

    function New-Marker([string] $UniqueName, $Schema = 1) {
        [ordered]@{ schema = $Schema; name = 'X'; uniqueName = $UniqueName; baseSolution = 'HelloWorld' } | ConvertTo-Json
    }
    $id = 'scratch identity'

    $r = Invoke-Case 'scratch-ok' -Marker (New-Marker 'HelloWorld')
    Test-Case 'marker matching source and project passes' $r 0 $id 'OK' 'UniqueName HelloWorld' -Package 'HelloWorld.cdsproj'
    Assert-Case 'marker present: exactly one scratch identity row' (@($r.Rows | Where-Object Check -EQ $id).Count -eq 1)

    # M3: a non-scratch export unpacked into a scratch folder. The zip matches the source, so 'manifest' passes.
    $r = Invoke-Case 'scratch-wrong-export' -ProjectName 'ScratchX' -Marker (New-Marker 'ScratchX')
    Test-Case 'source UniqueName different from the marker fails' $r 1 $id 'FAIL' "source UniqueName 'HelloWorld' isn't the scratch solution's 'ScratchX'" -Package 'ScratchX.cdsproj'
    Test-Case '... while the manifest check alone passes' $r 1 'manifest' 'OK' 'UniqueName HelloWorld' -Package 'ScratchX.zip', 'ScratchX_managed.zip'

    $r = Invoke-Case 'scratch-wrong-project' -ProjectName 'Other' -Marker (New-Marker 'HelloWorld')
    Test-Case '.cdsproj name different from the marker fails' $r 1 $id 'FAIL' "project 'Other\.cdsproj' isn't named after the scratch solution 'HelloWorld'" -Package 'Other.cdsproj'

    $r = Invoke-Case 'scratch-case' -Marker (New-Marker 'helloworld')
    Test-Case 'case-only difference fails' $r 1 $id 'FAIL' "isn't the scratch solution's 'helloworld'" -Package 'HelloWorld.cdsproj'

    $r = Invoke-Case 'scratch-no-uniquename' -Marker '{ "schema": 1, "name": "X" }'
    Test-Case 'marker without uniqueName fails' $r 1 $id 'FAIL' 'no uniqueName' -Package 'HelloWorld.cdsproj'

    $r = Invoke-Case 'scratch-json' -Marker '{ not json'
    Test-Case 'marker that is not JSON fails' $r 1 $id 'FAIL' "isn't valid JSON" -Package 'HelloWorld.cdsproj'

    $r = Invoke-Case 'scratch-schema' -Marker (New-Marker 'HelloWorld' 2)
    Test-Case 'marker with another schema fails' $r 1 $id 'FAIL' "schema must be the JSON integer 1 \(got Int64 '2'\)" -Package 'HelloWorld.cdsproj'

    # Values that stringify to the expected text but have the wrong JSON type.
    $typeCases = [ordered]@{
        'schema as the string "1"'   = @('{ "schema": "1", "uniqueName": "HelloWorld" }', 'schema must be the JSON integer 1 \(got String')
        'schema as the array [1]'    = @('{ "schema": [1], "uniqueName": "HelloWorld" }', 'schema must be the JSON integer 1 \(got Object\[\]')
        'schema as the float 1.0'    = @('{ "schema": 1.0, "uniqueName": "HelloWorld" }', 'schema must be the JSON integer 1 \(got Double')
        'schema as true'             = @('{ "schema": true, "uniqueName": "HelloWorld" }', 'schema must be the JSON integer 1 \(got Boolean')
        'schema missing'             = @('{ "uniqueName": "HelloWorld" }', 'schema must be the JSON integer 1 \(got none\)')
        'uniqueName as a number'     = @('{ "schema": 1, "uniqueName": 42 }', 'uniqueName must be a non-empty JSON string \(got Int64')
        'uniqueName as an array'     = @('{ "schema": 1, "uniqueName": ["HelloWorld"] }', 'uniqueName must be a non-empty JSON string \(got Object\[\]')
        'uniqueName as an object'    = @('{ "schema": 1, "uniqueName": { "v": "HelloWorld" } }', 'uniqueName must be a non-empty JSON string \(got PSCustomObject')
        'uniqueName as true'         = @('{ "schema": 1, "uniqueName": true }', 'uniqueName must be a non-empty JSON string \(got Boolean')
        'uniqueName as empty string' = @('{ "schema": 1, "uniqueName": "" }', 'uniqueName must be a non-empty JSON string \(got String')
        'uniqueName as null'         = @('{ "schema": 1, "uniqueName": null }', 'no uniqueName')
    }
    $i = 0
    foreach ($k in $typeCases.Keys) {
        $r = Invoke-Case "scratch-type-$((++$i))" -Marker $typeCases[$k][0]
        Test-Case "marker with $k fails" $r 1 $id 'FAIL' $typeCases[$k][1] -Package 'HelloWorld.cdsproj'
    }

    # The marker must be a JSON object. A top-level array, even one holding an otherwise valid marker, and a bare
    # value are not: each gives one FAIL row saying so, before any identity comparison.
    $notObject = [ordered]@{
        'a valid marker wrapped in an array' = '[ { "schema": 1, "uniqueName": "HelloWorld" } ]'
        'an array holding one number'        = '[1]'
        'an array of numbers'                = '[1, 2]'
        'a bare number'                      = '1'
        'a bare string'                      = '"HelloWorld"'
    }
    $i = 0
    foreach ($k in $notObject.Keys) {
        $r = Invoke-Case "scratch-not-object-$((++$i))" -Marker $notObject[$k]
        Test-Case "marker that is $k fails as not a JSON object" $r 1 $id 'FAIL' "^\.pp-scratch isn't a JSON object$" -Package 'HelloWorld.cdsproj'
        Assert-Case "marker that is $k gives exactly one scratch identity row" (@($r.Rows | Where-Object Check -EQ $id).Count -eq 1)
    }

    $r = Invoke-Case 'scratch-large' -Marker ((New-Marker 'HelloWorld') + (' ' * 64KB))
    Test-Case 'marker over 64 KB fails' $r 1 $id 'FAIL' 'larger than 64 KB' -Package 'HelloWorld.cdsproj'

    $r = Invoke-Case 'scratch-empty' -Marker ''
    Test-Case 'empty marker fails without being read' $r 1 $id 'FAIL' 'is empty' -Package 'HelloWorld.cdsproj'

    $r = Invoke-Case 'scratch-dir' -MarkerKind Directory
    Test-Case 'marker that is a directory fails' $r 1 $id 'FAIL' 'is a directory' -Package 'HelloWorld.cdsproj'

    if ($IsWindows) { Write-Host 'SKIP  marker that is a symlink fails (symlinks need privileges on Windows)' -ForegroundColor Yellow }
    else {
        $r = Invoke-Case 'scratch-link' -MarkerKind Link -Marker (New-Marker 'HelloWorld')
        Test-Case 'marker that is a symlink fails (even to a valid marker)' $r 1 $id 'FAIL' 'symbolic link' -Package 'HelloWorld.cdsproj'
    }

    if ($IsWindows -or -not (Get-Command mkfifo -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Host 'SKIP  marker that is a FIFO (needs mkfifo; Unix only)' -ForegroundColor Yellow
    }
    else {
        # A real FIFO: reading it would block, so the validator runs in a child process with a time limit.
        $null = Invoke-Case 'scratch-fifo' -Marker (New-Marker 'HelloWorld')
        $fifoProject = Join-Path $work 'scratch-fifo' 'HelloWorld' 'HelloWorld.cdsproj'
        $fifo = Join-Path $work 'scratch-fifo' 'HelloWorld' '.pp-scratch'
        Remove-Item -Force -LiteralPath $fifo
        & mkfifo $fifo
        $cmd = "`$r = @(& '$($script -replace "'", "''")' -SolutionProject '$($fifoProject -replace "'", "''")' -PassThru); `$e = `$LASTEXITCODE; " +
            "`$r | Where-Object Check -EQ 'scratch identity' | ForEach-Object { 'ROW ' + `$_.Status + ': ' + `$_.Detail }; exit `$e"
        try { $c = Invoke-Bounded @('-Command', $cmd) }
        finally { Remove-Item -Force -LiteralPath $fifo -ErrorAction SilentlyContinue }
        Assert-Case 'marker that is a FIFO fails without blocking (child process, 30 s limit)' (
            -not $c.TimedOut -and $c.Exit -eq 1 -and $c.Text -match 'ROW FAIL: \.pp-scratch is empty') "(timed out: $($c.TimedOut); exit $($c.Exit); output: $($c.Text))"
    }

    Write-Host "`n== Test-SolutionPackage.ps1, plugin linked (state after docs/plugins.md, 'Linking the plugin')" -ForegroundColor Cyan

    $r = Invoke-Case 'linked-ok' -Reference 'plugin' { param($u, $m) $u[$pluginPath] = $bytes462; $m[$pluginPath] = $bytes462 }
    Test-Case 'linked: signed net462 assembly passes' $r 0 'plugin assemblies' 'OK' 'HelloWorld\.Plugins: \.NETFramework,Version=v4\.6\.2, strong-name signed'

    $r = Invoke-Case 'linked-missing' -Reference 'plugin'
    Test-Case 'linked: assembly missing from the package fails' $r 1 'plugin assemblies' 'FAIL' "HelloWorld\.Plugins\.dll .*isn't in the package"

    $r = Invoke-Case 'linked-net10' -Reference 'plugin' { param($u, $m) $u[$pluginPath] = $bytes10; $m[$pluginPath] = $bytes462 }
    Test-Case 'linked: net10.0 assembly fails' $r 1 'plugin assemblies' 'FAIL' "targets '\.NETCoreApp,Version=v10\.0'" -Package 'HelloWorld.zip'

    $r = Invoke-Case 'linked-unsigned' -Reference 'plugin' { param($u, $m) $u[$pluginPath] = $bytes462; $m[$pluginPath] = $bytesUnsigned }
    Test-Case 'linked: assembly without the strong-name-signed flag fails' $r 1 'plugin assemblies' 'FAIL' "isn't strong-name signed" -Package 'HelloWorld_managed.zip'

    $r = Invoke-Case 'linked-outside' -Reference 'plugin' { param($u, $m) $u['HelloWorldPlugins.dll'] = $bytes462; $m[$pluginPath] = $bytes462 }
    Test-Case 'linked: assembly outside PluginAssemblies/ fails' $r 1 'plugin assemblies' 'FAIL' 'outside PluginAssemblies/' -Package 'HelloWorld.zip'

    $r = Invoke-Case 'linked-macro' -Reference '$(PluginDir)/HelloWorld.Plugins.csproj'
    Test-Case 'ProjectReference with MSBuild properties fails' $r 1 'plugin assemblies' 'FAIL' "can't resolve"
}
finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "`n$script:failed test(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll tests passed." -ForegroundColor Green
# Explicit: otherwise $LASTEXITCODE from the last (deliberately failing) case leaks out, for example
# through the GitHub Actions pwsh wrapper, which exits with $LASTEXITCODE.
exit 0
