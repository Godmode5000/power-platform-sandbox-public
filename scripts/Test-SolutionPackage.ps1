#requires -Version 7.2
<#
.SYNOPSIS
    Offline checks on the solution packages (.zip) built from a Dataverse solution project (.cdsproj).
.DESCRIPTION
    Reads the zips that `dotnet build <cdsproj> -c <Configuration> -p:SolutionPackageType=Both`
    writes to bin/<Configuration>/:
        <Name>.zip           unmanaged
        <Name>_managed.zip   managed
    It contacts nothing, needs no sign-in and doesn't import anything. It is NOT the Solution
    Checker (`pac solution check`), which is an online service.

    Checks per package:
      - the zip exists and opens
      - solution.xml, customizations.xml and [Content_Types].xml are present, and every .xml entry is well-formed
      - solution.xml: UniqueName and Version match the source (src/Other/Solution.xml),
        Version has 2 to 4 numeric parts, and Managed is 0 (unmanaged zip) or 1 (managed zip).
        Watch out: a plain `-c Release` build (no SolutionPackageType) writes a MANAGED package to <Name>.zip,
        and this check fails on it.
      - no build or secret files (.pdb, .snk, .pfx, .key, bin/, obj/ ...)
      - plugin assemblies. The expected set comes from the ProjectReference items that are
        ENABLED (not commented out) in the .cdsproj:
          * none enabled: the package must contain no .dll. Reported as SKIP ("not linked"), because
            there is nothing to check yet. It is NOT a claim that a plugin is included.
          * enabled: each referenced assembly must be in the package under PluginAssemblies/, target
            .NETFramework v4.6.2, carry the strong-name-signed flag and be at most 16 MB. Any other .dll fails.
        The strong-name check reads the assembly's public key and its CLR header flag. It doesn't verify the
        signature cryptographically, and it can't tell the SAMPLE key from a customer key.

    Scratch identity (scratch solutions only, docs/scratch-solutions.md): if a .pp-scratch marker
    (written by New-ScratchSolution.ps1) sits next to the .cdsproj, one extra project-level row,
    "scratch identity", checks that the marker's uniqueName equals both the source UniqueName and the
    .cdsproj name (case-sensitive). That catches the wrong Dev export unpacked into a scratch folder,
    which the manifest check can't see, because the package then matches its (wrong) source.
    The marker is read defensively: a symbolic link, a directory, an empty file, a file over 64 KB,
    invalid JSON, JSON that isn't an object (a top-level array is refused even if it holds a valid
    marker), a schema that isn't the JSON integer 1, or a uniqueName that isn't a non-empty JSON
    string all FAIL. The empty check keeps the script from blocking on
    a FIFO; it doesn't prove the marker is a regular file. The version isn't checked (Dev may change it).
    This is a guard against mistakes, not a security boundary: deleting or editing the marker defeats it.
    Without a marker, nothing changes and the row doesn't appear.

    Exit code 0 = no FAIL, 1 = at least one FAIL, set explicitly in both cases (also when the script is
    called from an existing PowerShell session, where it sets $LASTEXITCODE). Run it, don't dot-source it:
    exit would end the calling session. tests/scripts/Test-SolutionPackage.Tests.ps1 covers the checks with fixtures.
.EXAMPLE
    dotnet build src/solutions/HelloWorld -c Release -p:SolutionPackageType=Both
    ./scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/HelloWorld/HelloWorld.cdsproj
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SolutionProject,
    [string] $Configuration = 'Release',
    [ValidateSet('Both', 'Unmanaged', 'Managed')] [string] $PackageType = 'Both',
    [switch] $PassThru   # return the result objects instead of a table (used by the tests)
)
$ErrorActionPreference = 'Stop'

$RequiredTargetFramework = '.NETFramework,Version=v4.6.2'   # the plugin's deployed target (AGENTS.md)
$MaxAssemblyBytes = 16MB                                      # Dataverse plugin assembly size limit
$ForbiddenEntry = '(?i)(\.(pdb|snk|pfx|p12|pem|key|user|binlog)$)|((^|/)(bin|obj)/)'

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result([string] $Package, [string] $Check, [string] $Status, [string] $Detail) {
    $results.Add([pscustomobject]@{ Package = $Package; Check = $Check; Status = $Status; Detail = $Detail })
}

function Read-Xml([byte[]] $Bytes) {
    $doc = [xml]::new()
    $doc.XmlResolver = $null
    $ms = [IO.MemoryStream]::new($Bytes)
    try { $doc.Load($ms) } finally { $ms.Dispose() }
    $doc
}

function Get-AssemblyFact([byte[]] $Bytes) {
    <# Name, target framework, strong-name state of a .NET assembly, read from metadata only (never loaded). #>
    $ms = [IO.MemoryStream]::new($Bytes)
    $pe = [System.Reflection.PortableExecutable.PEReader]::new($ms, [System.Reflection.PortableExecutable.PEStreamOptions]::PrefetchEntireImage)
    try {
        if (-not $pe.HasMetadata) { return $null }
        $md = [System.Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
        $asm = $md.GetAssemblyDefinition()
        $tfm = $null
        foreach ($h in $asm.GetCustomAttributes()) {
            $ca = $md.GetCustomAttribute($h)
            if ($ca.Constructor.Kind -ne [System.Reflection.Metadata.HandleKind]::MemberReference) { continue }
            $mr = $md.GetMemberReference([System.Reflection.Metadata.MemberReferenceHandle]$ca.Constructor)
            if ($mr.Parent.Kind -ne [System.Reflection.Metadata.HandleKind]::TypeReference) { continue }
            $tr = $md.GetTypeReference([System.Reflection.Metadata.TypeReferenceHandle]$mr.Parent)
            if ($md.GetString($tr.Namespace) -eq 'System.Runtime.Versioning' -and $md.GetString($tr.Name) -eq 'TargetFrameworkAttribute') {
                $blob = $md.GetBlobReader($ca.Value)
                if ($blob.ReadUInt16() -eq 1) { $tfm = $blob.ReadSerializedString() }   # 0x0001 prolog, then the string argument
            }
        }
        $flags = $pe.PEHeaders.CorHeader.Flags
        [pscustomobject]@{
            Name            = $md.GetString($asm.Name)
            TargetFramework = $tfm
            HasPublicKey    = -not $asm.PublicKey.IsNil
            SignedFlag      = [bool]($flags -band [System.Reflection.PortableExecutable.CorFlags]::StrongNameSigned)
        }
    }
    finally { $pe.Dispose(); $ms.Dispose() }
}

$projPath = (Resolve-Path $SolutionProject).Path
$projDir = Split-Path $projPath
$name = [IO.Path]::GetFileNameWithoutExtension($projPath)
$proj = Read-Xml ([IO.File]::ReadAllBytes($projPath))

# Source manifest: <SolutionRootPath>/Other/Solution.xml (SolutionRootPath defaults to "src").
$rootNode = $proj.SelectSingleNode("//*[local-name()='SolutionRootPath']")
$solutionRoot = if ($rootNode -and $rootNode.InnerText.Trim()) { $rootNode.InnerText.Trim() } else { 'src' }
$sourceManifestPath = Join-Path $projDir $solutionRoot 'Other' 'Solution.xml'
$sourceManifest = (Read-Xml ([IO.File]::ReadAllBytes($sourceManifestPath))).SelectSingleNode('/ImportExportXml/SolutionManifest')
$sourceName = $sourceManifest.SelectSingleNode('UniqueName').InnerText.Trim()
$sourceVersion = $sourceManifest.SelectSingleNode('Version').InnerText.Trim()

# Scratch identity: only when a .pp-scratch marker sits next to the .cdsproj (see the help above).
$markerPath = Join-Path $projDir '.pp-scratch'
$markerInfo = [IO.FileInfo]::new($markerPath)
if ($markerInfo.LinkTarget -or $markerInfo.Exists -or [IO.Directory]::Exists($markerPath)) {
    $idProject = "$name.cdsproj"
    $idProblem = $null
    $marker = $null
    if ($markerInfo.LinkTarget) { $idProblem = '.pp-scratch is a symbolic link' }
    elseif ([IO.Directory]::Exists($markerPath)) { $idProblem = '.pp-scratch is a directory, not a marker file' }
    elseif ($markerInfo.Length -eq 0) { $idProblem = '.pp-scratch is empty' }   # also avoids blocking on a FIFO
    elseif ($markerInfo.Length -gt 64KB) { $idProblem = '.pp-scratch is larger than 64 KB' }
    else {
        # -NoEnumerate keeps a top-level array an array, so [ {...} ] isn't unrolled into the object inside it.
        try { $marker = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($markerPath)) -NoEnumerate -ErrorAction Stop }
        catch { $idProblem = ".pp-scratch isn't valid JSON" }
        if (-not $idProblem) {
            # The full type name matters: [pscustomobject] is an alias of [psobject], which any wrapped value matches.
            if ($marker -isnot [System.Management.Automation.PSCustomObject]) { $idProblem = ".pp-scratch isn't a JSON object" }
            # Types are checked as parsed, not as strings: "1", [1] and 1.0 all stringify to "1".
            # ConvertFrom-Json returns a JSON integer as Int64 (Int32 accepted too, in case a version differs).
            elseif (-not (($marker.schema -is [long] -or $marker.schema -is [int]) -and $marker.schema -eq 1)) {
                $got = if ($null -eq $marker.schema) { 'none' } else { "$($marker.schema.GetType().Name) '$($marker.schema)'" }
                $idProblem = ".pp-scratch schema must be the JSON integer 1 (got $got)"
            }
            elseif ($null -eq $marker.uniqueName) { $idProblem = '.pp-scratch has no uniqueName' }
            elseif ($marker.uniqueName -isnot [string] -or $marker.uniqueName.Length -eq 0) {
                $idProblem = ".pp-scratch uniqueName must be a non-empty JSON string (got $($marker.uniqueName.GetType().Name) '$($marker.uniqueName)')"
            }
        }
    }
    if ($idProblem) { Add-Result $idProject 'scratch identity' 'FAIL' $idProblem }
    else {
        $want = $marker.uniqueName
        $problems = @(
            if ($sourceName -cne $want) { "source UniqueName '$sourceName' isn't the scratch solution's '$want' (was the wrong export unpacked?)" }
            if ($name -cne $want) { "project '$idProject' isn't named after the scratch solution '$want'" }
        )
        if ($problems) { Add-Result $idProject 'scratch identity' 'FAIL' ($problems -join '; ') }
        else { Add-Result $idProject 'scratch identity' 'OK' "UniqueName $want matches .pp-scratch and the project name" }
    }
}

# Expected plugin assemblies: ENABLED ProjectReference items only (the XML parser skips commented-out ones).
$expected = [ordered]@{}
$refProblem = $null
foreach ($ref in $proj.SelectNodes("//*[local-name()='ProjectReference']")) {
    $include = $ref.GetAttribute('Include')
    if ($include -match '\$\(') { $refProblem = "ProjectReference '$include' uses MSBuild properties; this script can't resolve it"; continue }
    $refPath = Join-Path $projDir $include
    if (-not (Test-Path $refPath)) { $refProblem = "ProjectReference '$include' doesn't exist"; continue }
    $refXml = Read-Xml ([IO.File]::ReadAllBytes((Resolve-Path $refPath).Path))
    $asmNode = $refXml.SelectSingleNode("//*[local-name()='AssemblyName']")
    $asmName = if ($asmNode -and $asmNode.InnerText.Trim()) { $asmNode.InnerText.Trim() } else { [IO.Path]::GetFileNameWithoutExtension($refPath) }
    $expected[$asmName] = $include
}

$packages = @(
    if ($PackageType -in 'Both', 'Unmanaged') { @{ File = "$name.zip"; Managed = '0' } }
    if ($PackageType -in 'Both', 'Managed') { @{ File = "${name}_managed.zip"; Managed = '1' } }
)
$outDir = Join-Path $projDir 'bin' $Configuration

foreach ($p in $packages) {
    $pkg = $p.File
    $zipPath = Join-Path $outDir $pkg
    if (-not (Test-Path $zipPath)) {
        Add-Result $pkg 'package' 'FAIL' "not found in bin/$Configuration. Build with: dotnet build <cdsproj> -c $Configuration -p:SolutionPackageType=Both"
        continue
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entries = @{}
        foreach ($e in $zip.Entries) {
            if ($e.FullName.EndsWith('/')) { continue }
            $ms = [IO.MemoryStream]::new()
            $s = $e.Open(); try { $s.CopyTo($ms) } finally { $s.Dispose() }
            $entries[$e.FullName.Replace('\', '/')] = $ms.ToArray()
        }
        Add-Result $pkg 'package' 'OK' "$($entries.Count) files"

        # Required files and well-formed XML.
        $missing = @('solution.xml', 'customizations.xml', '[Content_Types].xml' | Where-Object { -not $entries.ContainsKey($_) })
        if ($missing) { Add-Result $pkg 'required files' 'FAIL' "missing: $($missing -join ', ')" }
        else { Add-Result $pkg 'required files' 'OK' 'solution.xml, customizations.xml, [Content_Types].xml' }
        $badXml = @(foreach ($k in $entries.Keys | Where-Object { $_ -match '(?i)\.xml$' } | Sort-Object) {
                try { $null = Read-Xml $entries[$k] } catch { "$k ($($_.Exception.InnerException.Message ?? $_.Exception.Message))" }
            })
        if ($badXml) { Add-Result $pkg 'well-formed XML' 'FAIL' ($badXml -join '; ') }
        else { Add-Result $pkg 'well-formed XML' 'OK' 'every .xml entry parses' }

        # Manifest.
        if ($entries.ContainsKey('solution.xml') -and -not ($badXml -match '^solution\.xml ')) {
            $m = (Read-Xml $entries['solution.xml']).SelectSingleNode('/ImportExportXml/SolutionManifest')
            $problems = @(
                if (-not $m) { 'no /ImportExportXml/SolutionManifest' }
                else {
                    $u = "$($m.SelectSingleNode('UniqueName').InnerText)".Trim()
                    $v = "$($m.SelectSingleNode('Version').InnerText)".Trim()
                    $mg = "$($m.SelectSingleNode('Managed').InnerText)".Trim()
                    if ($u -ne $sourceName) { "UniqueName '$u' isn't the source's '$sourceName'" }
                    if ($v -notmatch '^\d+(\.\d+){1,3}$') { "Version '$v' isn't major.minor[.build[.revision]]" }
                    elseif ($v -ne $sourceVersion) { "Version '$v' isn't the source's '$sourceVersion'" }
                    if ($mg -ne $p.Managed) {
                        $kind = if ($p.Managed -eq '1') { 'managed' } else { 'unmanaged' }
                        "Managed is '$mg', expected '$($p.Managed)' for the $kind package (a plain -c Release build packs MANAGED into $name.zip; build with -p:SolutionPackageType=Both)"
                    }
                }
            )
            if ($problems) { Add-Result $pkg 'manifest' 'FAIL' ($problems -join '; ') }
            else { Add-Result $pkg 'manifest' 'OK' "UniqueName $sourceName, Version $sourceVersion, Managed $($p.Managed)" }
        }

        # Build output and secrets.
        $forbidden = @($entries.Keys | Where-Object { $_ -match $ForbiddenEntry } | Sort-Object)
        if ($forbidden) { Add-Result $pkg 'no build or secret files' 'FAIL' ($forbidden -join ', ') }
        else { Add-Result $pkg 'no build or secret files' 'OK' '' }

        # Plugin assemblies.
        $dlls = @($entries.Keys | Where-Object { $_ -match '(?i)\.dll$' } | Sort-Object)
        if ($refProblem) { Add-Result $pkg 'plugin assemblies' 'FAIL' $refProblem }
        elseif ($expected.Count -eq 0 -and $dlls.Count -eq 0) {
            Add-Result $pkg 'plugin assemblies' 'SKIP' "no plugin assembly in the package and none expected: no ProjectReference is enabled in $name.cdsproj (plugin not linked yet, see docs/plugins.md)"
        }
        else {
            $problems = [System.Collections.Generic.List[string]]::new()
            $found = @{}
            foreach ($d in $dlls) {
                if ($d -notmatch '^PluginAssemblies/') { $problems.Add("$d is outside PluginAssemblies/") }
                $f = try { Get-AssemblyFact $entries[$d] } catch { $null }
                if (-not $f) { $problems.Add("$d isn't a readable .NET assembly"); continue }
                if (-not $expected.Contains($f.Name)) {
                    $problems.Add("$d (assembly $($f.Name)) isn't built by an enabled ProjectReference in $name.cdsproj; the package would ship a DLL that wasn't built from this source")
                    continue
                }
                $found[$f.Name] = $true
                if ($f.TargetFramework -ne $RequiredTargetFramework) { $problems.Add("$d targets '$($f.TargetFramework)', expected '$RequiredTargetFramework'") }
                if (-not ($f.HasPublicKey -and $f.SignedFlag)) { $problems.Add("$d isn't strong-name signed (public key: $($f.HasPublicKey), signed flag: $($f.SignedFlag))") }
                if ($entries[$d].Length -gt $MaxAssemblyBytes) { $problems.Add("$d is $([math]::Round($entries[$d].Length / 1MB, 1)) MB, over the 16 MB limit") }
            }
            foreach ($n in $expected.Keys) { if (-not $found[$n]) { $problems.Add("$n.dll (from $($expected[$n])) isn't in the package") } }
            if ($problems.Count) { Add-Result $pkg 'plugin assemblies' 'FAIL' ($problems -join '; ') }
            else { Add-Result $pkg 'plugin assemblies' 'OK' "$(@($expected.Keys) -join ', '): $RequiredTargetFramework, strong-name signed, under PluginAssemblies/" }
        }
    }
    finally { $zip.Dispose() }
}

if ($PassThru) { $results } else { $results | Format-Table -AutoSize -Wrap }
if ($results.Status -contains 'FAIL') { exit 1 }
# Explicit: without it, a passing run called from an existing PowerShell session would leave the caller's
# $LASTEXITCODE as it was (for example 1 from an earlier failing run).
exit 0
