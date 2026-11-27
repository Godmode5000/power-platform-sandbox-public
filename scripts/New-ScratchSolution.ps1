#requires -Version 7.4
<#
.SYNOPSIS
    Creates a local, throwaway scratch solution project under /tmp/pp-scratch.
.DESCRIPTION
    Pure file operations: it starts no pac, az or dotnet process, contacts no network and
    never touches Dataverse. Its only process is a best-effort `git rev-parse HEAD` for the marker.
    See docs/scratch-solutions.md.

    Creates <Root>/<Name>/ with:
      Scratch<Name>.cdsproj    copied from the base solution's .cdsproj, with a new ProjectGuid and
                               without enabled ProjectReference items (no plugin assemblies in scratch)
      packages.lock.json       copied from the base solution, so the package pins stay single-sourced
      Directory.Build.props    imports the repository's Directory.Build.props (warnings as errors,
                               NuGetAudit, lock files), always restores in locked mode, and points
                               NuGet at the folder's own nuget.config only (RestoreConfigFile)
      Directory.Build.targets, Directory.Packages.props, Directory.Build.rsp
                               empty stoppers: MSBuild stops searching parent folders for these, so a
                               file planted in /tmp or /tmp/pp-scratch is not imported
      nuget.config             the repository's nuget.config if it has one, otherwise nuget.org only
      global.json              copied from the repository (same .NET SDK); also stops the upward search
      src/Other/Solution.xml   UniqueName Scratch<Name>, version 0.0.0.1, publisher from the base solution,
                               no root components
      src/Other/Customizations.xml, Relationships.xml   empty
      .pp-scratch              marker for Remove-ScratchSolution.ps1 (name, base, creation time, commit;
                               never any environment value)

    The root must be outside the repository. The target folder must not exist yet; nothing is
    overwritten. The folder is assembled in a staging directory (.staging-<Name>-<32 hex>) and renamed
    into place at the end. The marker is written into it first, complete or not at all. A failed or
    Ctrl+C'd run removes the staging folder; a killed one leaves it, and
    Remove-ScratchSolution.ps1 -Name <Name> -AbandonedStaging can remove it later.

    On Linux and macOS the root is created with mode 0700 (owner only). An existing root must be
    owned by the current user (otherwise the script refuses) and is tightened to 0700 if it was
    more open. Its parent must not be writable by others unless it has the sticky bit (as /tmp has).
    This keeps OTHER users out. It doesn't protect against processes running as the same user,
    which can change anything the user can. Windows: no permissions are changed.
.EXAMPLE
    pwsh scripts/New-ScratchSolution.ps1 -Name Demo
    cd /tmp/pp-scratch/Demo
    dotnet build . -c Release -p:SolutionPackageType=Both
    pwsh <repo>/scripts/Test-SolutionPackage.ps1 -SolutionProject ./ScratchDemo.cdsproj
#>
[CmdletBinding()]
param(
    # Letters and digits, starting with a letter. Becomes the folder name and UniqueName Scratch<Name>.
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z][A-Za-z0-9]{0,39}$')] [string] $Name,
    # The scratch root. Must be outside the repository.
    [string] $Root = '/tmp/pp-scratch',
    # The solution under -SolutionsDirectory to copy the project, lock file and publisher from.
    [ValidatePattern('^[A-Za-z][A-Za-z0-9_.-]{0,99}$')] [string] $BaseSolution = 'HelloWorld',
    # Where base solutions live. Default: src/solutions in this repository (the tests pass a fixture folder).
    [string] $SolutionsDirectory
)
$ErrorActionPreference = 'Stop'

$MarkerFile = '.pp-scratch'
$ScratchVersion = '0.0.0.1'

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

function Test-PathEntry([string] $Path) {
    <# True if anything exists at $Path, including a broken symlink. #>
    [IO.Directory]::Exists($Path) -or [IO.File]::Exists($Path) -or [bool][IO.FileInfo]::new($Path).LinkTarget
}

function Read-Xml([string] $Path) {
    $doc = [xml]::new()
    $doc.XmlResolver = $null
    $doc.PreserveWhitespace = $false
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create($Path, $settings)
    try { $doc.Load($reader) } finally { $reader.Dispose() }
    $doc
}

function Save-Xml([xml] $Doc, [string] $Path) {
    $settings = [Xml.XmlWriterSettings]::new()
    $settings.Indent = $true
    $settings.Encoding = [Text.UTF8Encoding]::new($true)   # with BOM, like the files pac and SolutionPackager write
    $writer = [Xml.XmlWriter]::Create($Path, $settings)
    try { $Doc.Save($writer) } finally { $writer.Dispose() }
}

$OwnerOnly = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
$GroupOrOther = [IO.UnixFileMode]'GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute'
$GroupOrOtherWrite = [IO.UnixFileMode]'GroupWrite, OtherWrite'

function Initialize-ScratchRoot([string] $Path) {
    <#
      Creates the root (0700) if needed, then checks it: owned by the current user, and the parent not
      writable by others unless sticky. The checks run AFTER the create, so a root that someone else
      created in the meantime is refused too. Unix only.
    #>
    if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($Path); return }
    $null = [IO.Directory]::CreateDirectory($Path, $OwnerOnly)
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.LinkType) { throw "-Root '$Path' is a symbolic link. Use a real directory." }
    $me = [Environment]::UserName
    if ($item.User -cne $me) {
        throw "-Root '$Path' is owned by '$($item.User)', not by '$me'. Refusing: another user could change your scratch builds. Use another -Root."
    }
    if ($item.UnixFileMode -band $GroupOrOther) {
        [IO.File]::SetUnixFileMode($Path, $OwnerOnly)
        Write-Warning "Tightened -Root '$Path' from $($item.UnixMode) to owner-only (0700). Scratch folders created in it before may have been changed by others; recreate them if in doubt."
    }
    if ((Get-Item -LiteralPath $Path -Force).UnixFileMode -band $GroupOrOther) { throw "-Root '$Path' could not be restricted to owner-only (0700)." }
    $parent = Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($Path)) -Force
    if (($parent.UnixFileMode -band $GroupOrOtherWrite) -and -not $parent.UnixStat.IsSticky) {
        throw "The parent of -Root ('$($parent.FullName)', $($parent.UnixMode)) is writable by others and not sticky, so another user could replace the root. Use another -Root."
    }
    if ($parent.User -cne $me -and $parent.UnixStat.UserId -ne 0) {
        throw "The parent of -Root ('$($parent.FullName)') is owned by '$($parent.User)', so that user could replace the root. Use another -Root."
    }
}

$repo = Resolve-RealPath (Join-Path $PSScriptRoot '..')
if (-not $SolutionsDirectory) { $SolutionsDirectory = Join-Path $repo 'src' 'solutions' }

# ---- Root: absolute, outside the repository, not a symlink -------------------------------------
if (-not [IO.Path]::IsPathFullyQualified($Root)) { throw "-Root '$Root' must be an absolute path." }
$rootFull = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Root))
$rootReal = Resolve-RealPath $rootFull
if ((Test-InsidePath $rootFull $repo) -or (Test-InsidePath $rootReal $repo) -or (Test-InsidePath $repo $rootReal)) {
    throw "-Root '$rootFull' is inside (or contains) the repository. Scratch solutions live outside it, for example /tmp/pp-scratch."
}
if ([IO.FileInfo]::new($rootFull).LinkTarget) { throw "-Root '$rootFull' is a symbolic link. Use a real directory." }
if ([IO.File]::Exists($rootFull)) { throw "-Root '$rootFull' is a file, not a directory." }

$target = Join-Path $rootFull $Name
if (Test-PathEntry $target) {
    throw "'$target' already exists. Nothing was changed. Pick another -Name, or remove it first with scripts/Remove-ScratchSolution.ps1 -Name $Name."
}

# ---- Base solution -----------------------------------------------------------------------------
$baseDir = Join-Path $SolutionsDirectory $BaseSolution
$baseProj = Join-Path $baseDir "$BaseSolution.cdsproj"
$baseLock = Join-Path $baseDir 'packages.lock.json'
foreach ($f in $baseProj, $baseLock) {
    if (-not [IO.File]::Exists($f)) { throw "Base solution '$BaseSolution': '$f' not found." }
}
$proj = Read-Xml $baseProj
$rootPathNode = $proj.SelectSingleNode("//*[local-name()='SolutionRootPath']")
$solutionRoot = if ($rootPathNode -and $rootPathNode.InnerText.Trim()) { $rootPathNode.InnerText.Trim() } else { 'src' }
if ($solutionRoot -notmatch '^[A-Za-z0-9_.-]+$' -or $solutionRoot -match '^\.+$') { throw "Base solution '$BaseSolution': unsupported SolutionRootPath '$solutionRoot'." }
$baseManifestPath = Join-Path $baseDir $solutionRoot 'Other' 'Solution.xml'
if (-not [IO.File]::Exists($baseManifestPath)) { throw "Base solution '$BaseSolution': '$baseManifestPath' not found." }
$manifestDoc = Read-Xml $baseManifestPath
$manifest = $manifestDoc.SelectSingleNode('/ImportExportXml/SolutionManifest')
if (-not $manifest -or -not $manifest.SelectSingleNode('Publisher/UniqueName')) {
    throw "Base solution '$BaseSolution': Solution.xml has no SolutionManifest/Publisher."
}
$publisher = $manifest.SelectSingleNode('Publisher/UniqueName').InnerText.Trim()
$language = $manifestDoc.DocumentElement.GetAttribute('languagecode')
if ($language -notmatch '^\d{4,5}$') { $language = '1033' }

$uniqueName = "Scratch$Name"
$displayName = "SCRATCH $Name - not for deployment"

# ---- Project: new GUID, no enabled ProjectReference ---------------------------------------------
$guidNode = $proj.SelectSingleNode("//*[local-name()='ProjectGuid']")
if ($guidNode) { $guidNode.InnerText = [guid]::NewGuid().ToString() }
$removedRefs = @(foreach ($ref in @($proj.SelectNodes("//*[local-name()='ProjectReference']"))) {
        $ref.GetAttribute('Include'); $null = $ref.ParentNode.RemoveChild($ref)
    })

# ---- Manifest: scratch identity, publisher kept, no components ---------------------------------
$manifest.SelectSingleNode('UniqueName').InnerText = $uniqueName
$names = $manifest.SelectSingleNode('LocalizedNames')
if ($names) { $names.RemoveAll() } else { $names = $manifest.InsertAfter($manifestDoc.CreateElement('LocalizedNames'), $manifest.SelectSingleNode('UniqueName')) }
$ln = $manifestDoc.CreateElement('LocalizedName'); $ln.SetAttribute('description', $displayName); $ln.SetAttribute('languagecode', $language)
$null = $names.AppendChild($ln)
$descs = $manifest.SelectSingleNode('Descriptions')
if ($descs) { $descs.RemoveAll() } else { $descs = $manifest.InsertAfter($manifestDoc.CreateElement('Descriptions'), $names) }
$d = $manifestDoc.CreateElement('Description')
$d.SetAttribute('description', "Scratch solution created by scripts/New-ScratchSolution.ps1 from $BaseSolution. Local experiments only. Never import into Test, UAT or Production.")
$d.SetAttribute('languagecode', $language)
$null = $descs.AppendChild($d)
$versionNode = $manifest.SelectSingleNode('Version')
if (-not $versionNode) { throw "Base solution '$BaseSolution': Solution.xml has no Version." }
$versionNode.InnerText = $ScratchVersion
foreach ($n in 'RootComponents', 'MissingDependencies') {
    $node = $manifest.SelectSingleNode($n)
    if ($node) { $node.RemoveAll() } else { $null = $manifest.AppendChild($manifestDoc.CreateElement($n)) }
}

$customizations = @"
<?xml version="1.0" encoding="utf-8"?>
<ImportExportXml xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <Entities />
  <Roles />
  <Workflows />
  <FieldSecurityProfiles />
  <Templates />
  <EntityMaps />
  <EntityRelationships />
  <OrganizationSettings />
  <optionsets />
  <CustomControls />
  <SolutionPluginAssemblies />
  <EntityDataProviders />
  <Languages>
    <Language>$language</Language>
  </Languages>
</ImportExportXml>
"@
$relationships = @'
<?xml version="1.0" encoding="utf-8"?>
<EntityRelationships xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" />
'@
$repoProps = Join-Path $repo 'Directory.Build.props'
$buildProps = @"
<Project>
  <!--
    Scratch solution (scripts/New-ScratchSolution.ps1). It lives outside the repository, so MSBuild
    wouldn't find the repository's Directory.Build.props on its own. Import it explicitly: warnings
    are errors, NuGetAudit and lock files apply here too.
  -->
  <Import Project="$([Security.SecurityElement]::Escape($repoProps))" />
  <PropertyGroup>
    <!-- Always locked: the copied packages.lock.json pins the same packages as the base solution. -->
    <RestoreLockedMode>true</RestoreLockedMode>
    <!--
      NuGet merges every nuget.config from this folder up to the file-system root, so one planted in
      /tmp could add package sources or move the packages folder. RestoreConfigFile makes restore use
      this folder's nuget.config ONLY (user-level NuGet.Config settings don't apply to scratch builds).
    -->
    <RestoreConfigFile>`$(MSBuildThisFileDirectory)nuget.config</RestoreConfigFile>
  </PropertyGroup>
</Project>
"@
# Empty stoppers. MSBuild imports the FIRST of each it finds walking up from the project folder, so
# these keep files planted in parent folders (/tmp is writable by everyone) out of the scratch build.
$stopperTargets = @'
<Project>
  <!-- Stopper (scripts/New-ScratchSolution.ps1): keeps a Directory.Build.targets in a parent folder out of this build. -->
</Project>
'@
$stopperPackagesProps = @'
<Project>
  <!-- Stopper (scripts/New-ScratchSolution.ps1): keeps a Directory.Packages.props in a parent folder out of this build. -->
</Project>
'@
$stopperRsp = "# Stopper (scripts/New-ScratchSolution.ps1): keeps a Directory.Build.rsp in a parent folder out of this build.`n"
$repoNuGetConfig = @('nuget.config', 'NuGet.config', 'NuGet.Config' | ForEach-Object { Join-Path $repo $_ } | Where-Object { [IO.File]::Exists($_) }) | Select-Object -First 1
$nugetConfig = @'
<?xml version="1.0" encoding="utf-8"?>
<!-- Scratch solution (scripts/New-ScratchSolution.ps1): the only NuGet configuration this build reads (RestoreConfigFile). -->
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" protocolVersion="3" />
  </packageSources>
</configuration>
'@

$commit = $null
try {
    $c = (& git -C $repo rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -eq 0 -and "$c" -match '^[0-9a-f]{40}$') { $commit = "$c" }
}
catch { $commit = $null }
$global:LASTEXITCODE = 0
$marker = [ordered]@{
    schema       = 1
    name         = $Name
    uniqueName   = $uniqueName
    baseSolution = $BaseSolution
    createdUtc   = [DateTime]::UtcNow.ToString('o')
    repoCommit   = $commit
} | ConvertTo-Json

# ---- Write into a staging folder, then rename into place ---------------------------------------
Initialize-ScratchRoot $rootFull
$staging = Join-Path $rootFull ".staging-$Name-$([guid]::NewGuid().ToString('N'))"
$utf8 = [Text.UTF8Encoding]::new($false)
$moved = $false
try {
    if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($staging) } else { $null = [IO.Directory]::CreateDirectory($staging, $OwnerOnly) }
    # The marker comes first, so a run that is killed half-way leaves a staging folder that
    # Remove-ScratchSolution.ps1 -AbandonedStaging can recognise. It is written to a temporary name and
    # renamed into place, so .pp-scratch is either complete or absent, never half-written.
    $markerTemp = Join-Path $staging "$MarkerFile.tmp"
    [IO.File]::WriteAllText($markerTemp, $marker + "`n", $utf8)
    [IO.File]::Move($markerTemp, (Join-Path $staging $MarkerFile))
    $other = Join-Path $staging $solutionRoot 'Other'
    $null = [IO.Directory]::CreateDirectory($other)
    [IO.File]::WriteAllText((Join-Path $staging 'Directory.Build.targets'), $stopperTargets + "`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $staging 'Directory.Packages.props'), $stopperPackagesProps + "`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $staging 'Directory.Build.rsp'), $stopperRsp, $utf8)
    if ($repoNuGetConfig) { [IO.File]::Copy($repoNuGetConfig, (Join-Path $staging 'nuget.config')) }
    else { [IO.File]::WriteAllText((Join-Path $staging 'nuget.config'), $nugetConfig + "`n", $utf8) }
    Save-Xml $proj (Join-Path $staging "$uniqueName.cdsproj")
    [IO.File]::Copy($baseLock, (Join-Path $staging 'packages.lock.json'))
    [IO.File]::Copy((Join-Path $repo 'global.json'), (Join-Path $staging 'global.json'))
    [IO.File]::WriteAllText((Join-Path $staging 'Directory.Build.props'), $buildProps + "`n", $utf8)
    Save-Xml $manifestDoc (Join-Path $other 'Solution.xml')
    [IO.File]::WriteAllText((Join-Path $other 'Customizations.xml'), $customizations + "`n", [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $other 'Relationships.xml'), $relationships + "`n", [Text.UTF8Encoding]::new($true))
    if (Test-PathEntry $target) { throw "'$target' appeared while the scratch solution was being created. Nothing was changed." }
    [IO.Directory]::Move($staging, $target)
    $moved = $true
}
finally {
    # finally, not catch: Ctrl+C stops the script without running catch blocks. A kill (SIGKILL, SIGTERM)
    # runs neither and leaves the staging folder; see docs/scratch-solutions.md (abandoned staging folders).
    if (-not $moved -and [IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging, $true) }
}

$projectFile = Join-Path $target "$uniqueName.cdsproj"
$rootArg = if ($rootFull -ne '/tmp/pp-scratch') { " -Root '$rootFull'" } else { '' }
if ($removedRefs) {
    Write-Warning "Removed $($removedRefs.Count) ProjectReference item(s) from the scratch project ($($removedRefs -join ', ')). Scratch solutions contain no plugin assemblies."
}
Write-Host "Created scratch solution $uniqueName (publisher $publisher, version $ScratchVersion) in $target" -ForegroundColor Green
Write-Host @"

Next steps (no Dataverse; the build's NuGet restore may need nuget.org unless the packages are cached):
  cd $target
  dotnet build . -c Release -p:SolutionPackageType=Both
  pwsh $(Join-Path $repo 'scripts' 'Test-SolutionPackage.ps1') -SolutionProject $projectFile
Clean up:
  pwsh $(Join-Path $repo 'scripts' 'Remove-ScratchSolution.ps1') -Name $Name$rootArg

Anything that touches Dev (export, unpack of an export, import) is manual and needs explicit approval.
See docs/scratch-solutions.md.
"@
