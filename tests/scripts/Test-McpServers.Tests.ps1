#requires -Version 7.2
<#
.SYNOPSIS
    Offline regression tests for the guards in scripts/Test-McpServers.ps1 and the
    PP_DEV_URL shape check in scripts/connect.ps1.
.DESCRIPTION
    Static tests (default) start NO MCP server and contact nothing:
      - Test-McpServers.ps1 runs with -ValidateOnly against generated configurations;
      - connect.ps1 runs with -Skip az, devops, pac, so only its URL check executes.
    Every server command, pac, dnx, dotnet and az is replaced by a stub on PATH that
    records any launch, and the run fails if anything was launched. The cases use
    generated configurations only; .mcp.json is not changed.

    -IncludeRuntime also runs the tools/list checks against a FAKE azure-devops server and
    a FAKE env-probe server (local scripts that answer initialize and tools/list). They
    contact nothing, but they do start local processes, so it's opt-in.

    Exit code 0 = all tests passed.
.EXAMPLE
    pwsh tests/scripts/Test-McpServers.Tests.ps1
.EXAMPLE
    pwsh tests/scripts/Test-McpServers.Tests.ps1 -IncludeRuntime
#>
[CmdletBinding()]
param([switch] $IncludeRuntime)
$ErrorActionPreference = 'Stop'

# Every environment variable this suite sets or clears. Their original state (present with its value,
# or absent) is saved here, before anything is changed, and restored exactly in `finally`, so a caller
# that runs the suite in its own session (`& ./Test-McpServers.Tests.ps1`) gets its environment back.
# Values are only held in memory, never printed. A self-check below fails if this list is incomplete.
$managedEnv = @(
    'PATH', 'PP_DEV_URL', 'PP_TEST_URL', 'AZDO_ORG',
    'FAKE_ENV_LAUNCH_LOG', 'GUARD_ENV_PROBE', 'GUARD_ENV_PROBE_SRC', 'GUARD_ENV_LITERAL'
)
$savedEnv = @{}
foreach ($n in $managedEnv) {
    $savedEnv[$n] = @{ Present = (Test-Path "env:$n"); Value = [Environment]::GetEnvironmentVariable($n) }
}
function Restore-ManagedEnv {
    foreach ($n in $managedEnv) {
        # Process scope only. Absent -> removed (Remove-Item: passing $null to SetEnvironmentVariable from
        # PowerShell becomes "" and would leave it present-but-empty). Present -> its exact value, even "".
        if ($savedEnv[$n].Present) { [Environment]::SetEnvironmentVariable($n, "$($savedEnv[$n].Value)") }
        else { Remove-Item "env:$n" -ErrorAction SilentlyContinue }
    }
}

$root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$smoke = Join-Path $root 'scripts' 'Test-McpServers.ps1'
$connect = Join-Path $root 'scripts' 'connect.ps1'
$repoConfig = Get-Content -Raw (Join-Path $root '.mcp.json') | ConvertFrom-Json -AsHashtable

$work = Join-Path ([IO.Path]::GetTempPath()) "mcp-guard-tests-$PID"
$stubs = Join-Path $work 'stubs'
$launchLog = Join-Path $work 'launches.log'
New-Item -ItemType Directory -Force $stubs | Out-Null

# Stubs that record a launch and fail. Nothing in the static tests may start them.
foreach ($n in 'pac', 'dnx', 'dotnet', 'az', 'dataverse', 'mcp-server-azuredevops', 'playwright-mcp') {
    if ($IsWindows) {
        Set-Content (Join-Path $stubs "$n.cmd") "@echo $n %* >> `"$launchLog`"`r`n@exit /b 1"
    }
    else {
        $p = Join-Path $stubs $n
        Set-Content $p "#!/bin/sh`necho `"$n `$*`" >> '$launchLog'`nexit 1`n"
        chmod +x $p
    }
}

$script:failed = 0
function Assert-Case {
    param([string] $Name, [bool] $Condition, [string] $Detail = '')
    if ($Condition) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "FAIL  $Name  $Detail" -ForegroundColor Red }
}

# Mutation scriptblocks ($Change, $Mutate) are invoked from inside these helpers, so PowerShell's
# dynamic scoping would resolve any free variable in them against the helpers' locals first
# (a loop variable `$c` once silently became the helper's own `$c`). Rule: a mutation block uses
# ONLY its parameters; per-case data goes in through -Value. The helpers' locals are prefixed
# (`$nc*`) so they can't collide with names used by callers.
function Save-Config {
    param([string] $File, $Config)
    $ncPath = Join-Path $work $File
    $Config | ConvertTo-Json -Depth 10 | Set-Content $ncPath
    $ncPath
}

function New-Config {
    <# Copy of the repository .mcp.json, changed by $Change (receives the mcpServers hashtable and $Value). #>
    param([string] $File, [scriptblock] $Change, $Value)
    $ncConfig = $repoConfig | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
    & $Change $ncConfig.mcpServers $Value
    Save-Config $File $ncConfig
}

function Invoke-Smoke {
    param([string] $Config, [string[]] $Server, [switch] $Runtime)
    $a = @{ ConfigPath = $Config; PassThru = $true }
    if (-not $Runtime) { $a.ValidateOnly = $true }
    if ($Server) { $a.Server = $Server }
    $global:LASTEXITCODE = 0
    $rows = @(& $smoke @a)
    [pscustomobject]@{ Rows = $rows; Exit = $LASTEXITCODE }
}

function Test-SmokeCase {
    <# Expects exit 1 and a FAIL row for $FailServer whose detail matches $Pattern. #>
    param([string] $Name, [string] $Config, [string] $FailServer, [string] $Pattern, [string[]] $Server)
    $r = Invoke-Smoke -Config $Config -Server $Server
    $row = $r.Rows | Where-Object Server -EQ $FailServer
    Assert-Case $Name (($r.Exit -eq 1) -and $row -and ($row.Status -eq 'FAIL') -and ($row.Detail -match $Pattern)) `
        "(exit $($r.Exit); $FailServer = $($row.Status): $($row.Detail))"
}

function Set-AdoArgs {
    param([hashtable] $Servers, [string[]] $Tail)
    $Servers['azure-devops'].args = @('${AZDO_ORG}', '--authentication', 'azcli') + $Tail
}

function Test-SmokePass {
    <# Expects exit 0 and an OK row for $Server. #>
    param([string] $Name, [string] $Config, [string] $Server)
    $r = Invoke-Smoke -Config $Config
    $row = $r.Rows | Where-Object Server -EQ $Server
    Assert-Case $Name (($r.Exit -eq 0) -and $row -and ($row.Status -eq 'OK')) "(exit $($r.Exit); $Server = $($row.Status): $($row.Detail))"
}

try {
    # Inside try, so `finally` restores PATH even if anything below fails.
    $env:PATH = $stubs + [IO.Path]::PathSeparator + $env:PATH

    Write-Host "`n== Test-McpServers.ps1, static checks (-ValidateOnly, no server started)" -ForegroundColor Cyan

    # Self-check: every assignment to an env: variable in this file must name a variable in $managedEnv
    # (otherwise `finally` would not restore it).
    $written = @([regex]::Matches((Get-Content -Raw $PSCommandPath), '\$env:([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)') |
            ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $unmanaged = @($written | Where-Object { $_ -notin $managedEnv })
    Assert-Case 'every environment variable the suite writes is saved and restored' (($written.Count -gt 0) -and -not $unmanaged) `
        "(not in `$managedEnv: $($unmanaged -join ', '))"

    $r = Invoke-Smoke -Config (Join-Path $root '.mcp.json')
    Assert-Case 'committed .mcp.json passes' (($r.Exit -eq 0) -and -not ($r.Rows | Where-Object Status -EQ 'FAIL')) "(exit $($r.Exit))"
    Assert-Case 'committed .mcp.json has exactly the four servers' `
        ((@($repoConfig.mcpServers.Keys | Sort-Object) -join ',') -eq 'azure-devops,dataverse,microsoft-learn,playwright')

    $cfg = New-Config 'pac.json' { param($s) $s['pac'] = @{ type = 'stdio'; command = 'pac'; args = @('copilot', 'mcp', '--run') } }
    Test-SmokeCase 'PAC server (pac copilot mcp) fails' $cfg 'pac' 'PAC MCP server'
    Test-SmokeCase 'PAC server fails with -Server excluding it' $cfg 'pac' 'PAC MCP server' -Server 'microsoft-learn'

    $cfg = New-Config 'dnx.json' { param($s) $s['pp'] = @{ type = 'stdio'; command = 'dnx'; args = @('Microsoft.PowerApps.CLI.Tool', '--yes', 'copilot', 'mcp', '--run') } }
    Test-SmokeCase 'PAC server via dnx fails' $cfg 'pp' 'PAC MCP server'
    Test-SmokeCase 'PAC server via dnx fails with -Server naming it' $cfg 'pp' 'PAC MCP server' -Server 'pp'

    $cfg = New-Config 'ado-unknown.json' { param($s) Set-AdoArgs $s @('--domains', 'core', 'serch') }
    Test-SmokeCase 'azure-devops: unknown domain fails' $cfg 'azure-devops' "unknown domain 'serch'"
    Test-SmokeCase 'azure-devops: unknown domain fails with -Server excluding it' $cfg 'azure-devops' 'unknown domain' -Server 'playwright'

    $cfg = New-Config 'ado-comma.json' { param($s) Set-AdoArgs $s @('--domains', 'core,search') }
    Test-SmokeCase 'azure-devops: comma-separated domains fail' $cfg 'azure-devops' 'comma-separated'

    $cfg = New-Config 'ado-missing.json' { param($s) Set-AdoArgs $s @() }
    Test-SmokeCase 'azure-devops: missing --domains fails' $cfg 'azure-devops' 'no --domains'

    $cfg = New-Config 'ado-all.json' { param($s) Set-AdoArgs $s @('--domains', 'all') }
    Test-SmokeCase "azure-devops: 'all' fails" $cfg 'azure-devops' "'all' enables ALL"

    $cfg = New-Config 'ado-extra.json' { param($s) Set-AdoArgs $s @('--domains', 'core', 'search', 'pipelines') }
    Test-SmokeCase 'azure-devops: an extra (known) domain fails' $cfg 'azure-devops' 'exactly'

    $cfg = New-Config 'ado-empty.json' { param($s) Set-AdoArgs $s @('--domains') }
    Test-SmokeCase 'azure-devops: --domains without values fails' $cfg 'azure-devops' 'no domains after'

    $cfg = New-Config 'ado-notlast.json' { param($s) $s['azure-devops'].args = @('${AZDO_ORG}', '--domains', 'core', 'search', '--authentication', 'azcli') }
    Test-SmokeCase 'azure-devops: --domains not last fails' $cfg 'azure-devops' 'last argument'

    $cfg = New-Config 'ado-equals.json' { param($s) Set-AdoArgs $s @('--domains=core', 'search') }
    Test-SmokeCase 'azure-devops: --domains=... fails' $cfg 'azure-devops' 'separate arguments'

    $cfg = New-Config 'ado-twice.json' { param($s) Set-AdoArgs $s @('-d', 'core', '--domains', 'search') }
    Test-SmokeCase 'azure-devops: --domains given twice fails' $cfg 'azure-devops' 'more than once'

    $cfg = New-Config 'ado-alias.json' { param($s) Set-AdoArgs $s @('-d', 'search', 'core') }
    $r = Invoke-Smoke -Config $cfg
    Assert-Case 'azure-devops: -d alias, any order, passes' ($r.Exit -eq 0) "(exit $($r.Exit))"

    # The committed servers pass static validation whether or not their ${...} variables are set.
    # Test values only; real values are saved and restored, never printed.
    $savedDev = $env:PP_DEV_URL; $savedOrg = $env:AZDO_ORG
    foreach ($state in 'set', 'unset') {
        if ($state -eq 'set') { $env:PP_DEV_URL = 'https://contoso.crm4.dynamics.com'; $env:AZDO_ORG = 'contoso' }
        else { $env:PP_DEV_URL = $null; $env:AZDO_ORG = $null }
        $r = Invoke-Smoke -Config (Join-Path $root '.mcp.json')
        foreach ($srv in 'dataverse', 'azure-devops') {
            $row = $r.Rows | Where-Object Server -EQ $srv
            Assert-Case "$srv with `${...} args passes static validation (variables $state)" (($r.Exit -eq 0) -and $row -and ($row.Status -eq 'OK')) `
                "(exit $($r.Exit); $srv = $($row.Status): $($row.Detail))"
        }
    }
    $env:PP_DEV_URL = $savedDev; $env:AZDO_ORG = $savedOrg

    # "env" structure: rejected, not ignored, for every server
    Test-SmokeCase 'env as an array fails' (New-Config 'env-array.json' { param($s) $s['playwright'].env = @('A=1') }) 'playwright' '"env" must be an object'
    Test-SmokeCase 'env as a string fails' (New-Config 'env-string.json' { param($s) $s['playwright'].env = 'A=1' }) 'playwright' '"env" must be an object'
    Test-SmokeCase 'env with a nested value fails' (New-Config 'env-nested.json' { param($s) $s['playwright'].env = @{ A = @{ b = 1 } } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env with an array value fails' (New-Config 'env-arrval.json' { param($s) $s['playwright'].env = @{ A = @('x', 'y') } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env with a numeric value fails' (New-Config 'env-number.json' { param($s) $s['playwright'].env = @{ A = 1 } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env with a decimal value fails' (New-Config 'env-decimal.json' { param($s) $s['playwright'].env = @{ A = 1.5 } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env with a boolean value fails' (New-Config 'env-bool.json' { param($s) $s['playwright'].env = @{ A = $true } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env with a null value fails' (New-Config 'env-null.json' { param($s) $s['playwright'].env = @{ A = $null } }) 'playwright' 'env value\(s\) A must be strings'
    Test-SmokeCase 'env lists every non-string value' (New-Config 'env-mixed.json' {
            param($s) $s['playwright'].env = [ordered]@{ A = 1; B = 'ok'; C = $false } }) 'playwright' 'env value\(s\) A, C must be strings'
    Test-SmokePass 'env with an empty-string value passes' (New-Config 'env-empty.json' { param($s) $s['playwright'].env = @{ A = '' } }) 'playwright'
    Test-SmokePass 'env: null section passes' (New-Config 'env-nullsec.json' { param($s) $s['playwright'].env = $null }) 'playwright'
    Test-SmokePass 'env with string values passes' (New-Config 'env-ok.json' { param($s) $s['playwright'].env = @{ GUARD_HARMLESS = '1' } }) 'playwright'


    Write-Host "`n== connect.ps1, PP_DEV_URL shape check (-Skip az, devops, pac)" -ForegroundColor Cyan
    $urlCases = @(
        @{ Url = 'https://contoso.crm.dynamics.com'; Ok = $true }
        @{ Url = 'https://contoso.crm4.dynamics.com/'; Ok = $true }
        @{ Url = 'https://Contoso-Dev.CRM11.dynamics.com'; Ok = $true }
        @{ Url = 'https://contoso.crm9.dynamics.com'; Ok = $true; Warn = 'GCC' }
        @{ Url = 'https://contoso.crm.microsoftdynamics.us'; Ok = $false; Match = 'sovereign' }
        @{ Url = 'https://contoso.crm.appsplatform.us'; Ok = $false; Match = 'sovereign' }
        @{ Url = 'https://contoso.crm.dynamics.cn'; Ok = $false; Match = 'sovereign' }
        @{ Url = 'https://contoso.crm4.dynamics.com/main.aspx'; Ok = $false; Match = 'public-cloud' }
        @{ Url = 'http://contoso.crm4.dynamics.com'; Ok = $false; Match = 'public-cloud' }
        @{ Url = 'https://contoso.api.crm4.dynamics.com'; Ok = $false; Match = 'public-cloud' }
        @{ Url = 'https://make.powerapps.com/environments/x'; Ok = $false; Match = 'public-cloud' }
    )
    $savedDev = $env:PP_DEV_URL; $savedTest = $env:PP_TEST_URL
    $env:PP_TEST_URL = $null
    $connectCmd = "& '$($connect -replace "'", "''")' -Skip az, devops, pac"
    foreach ($c in $urlCases) {
        $env:PP_DEV_URL = $c.Url
        $out = & pwsh -NoLogo -NoProfile -Command $connectCmd 2>&1 | Out-String
        $code = $LASTEXITCODE
        $leaks = $out -match [regex]::Escape(([uri]$c.Url).Host)
        if ($c.Ok) {
            $okWarn = (-not $c.Warn) -or ($out -match $c.Warn)
            Assert-Case "URL accepted: $($c.Url)" (($code -eq 0) -and $okWarn -and -not $leaks) "(exit $code; leaks host: $leaks)"
        }
        else {
            Assert-Case "URL refused: $($c.Url)" (($code -ne 0) -and ($out -match $c.Match) -and -not $leaks) "(exit $code; leaks host: $leaks)"
        }
    }
    $env:PP_DEV_URL = 'https://contoso.crm4.dynamics.com'; $env:PP_TEST_URL = 'https://contoso.crm4.dynamics.com/'
    $out = & pwsh -NoLogo -NoProfile -Command $connectCmd 2>&1 | Out-String
    Assert-Case 'PP_TEST_URL equal to PP_DEV_URL is refused' (($LASTEXITCODE -ne 0) -and ($out -match 'are the same'))
    $env:PP_DEV_URL = $savedDev; $env:PP_TEST_URL = $savedTest

    Assert-Case 'no stub (pac, dnx, az or any MCP server) was launched' (-not (Test-Path $launchLog)) `
        "($(if (Test-Path $launchLog) { (Get-Content $launchLog) -join '; ' }))"

    if ($IncludeRuntime) {
        Write-Host "`n== Test-McpServers.ps1, tools/list check against a FAKE azure-devops server" -ForegroundColor Cyan
        $fakeDir = Join-Path $work 'fake'
        New-Item -ItemType Directory -Force $fakeDir | Out-Null
        $fake = Join-Path $fakeDir 'fake-ado.ps1'
        Set-Content $fake @'
param([string] $ToolNames, [Parameter(ValueFromRemainingArguments)] [string[]] $Rest)
$tools = @($ToolNames -split ',' | ForEach-Object { @{ name = $_; inputSchema = @{ type = 'object' } } })
while ($null -ne ($line = [Console]::In.ReadLine())) {
    $m = $line | ConvertFrom-Json
    if (-not $m.PSObject.Properties['id']) { continue }
    $result = if ($m.method -eq 'initialize') {
        @{ protocolVersion = '2025-06-18'; capabilities = @{}; serverInfo = @{ name = 'fake-ado'; version = '0' } }
    } else { @{ tools = $tools } }
    [Console]::Out.WriteLine((@{ jsonrpc = '2.0'; id = $m.id; result = $result } | ConvertTo-Json -Depth 8 -Compress))
    [Console]::Out.Flush()
}
'@
        # Launch the fake with the pwsh that runs this test: exactly one path, even when PATH
        # holds several pwsh entries (e.g. the Microsoft Store app-execution aliases on Windows).
        $pwshPath = [Environment]::ProcessPath
        if (-not $pwshPath -or [IO.Path]::GetFileNameWithoutExtension($pwshPath) -ne 'pwsh') {
            $pwshPath = Get-Command pwsh -CommandType Application -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Source
        }
        foreach ($case in @(
                @{ Name = 'fake server offering pipelines_run fails'; Tools = 'core_list_projects,search_code,pipelines_run'; Exit = 1; Status = 'FAIL'
                    Match = 'tools outside the allowed --domains are offered: pipelines_run$' }
                @{ Name = 'fake server offering wit_work_item_write fails'; Tools = 'core_list_projects,wit_work_item_write'; Exit = 1; Status = 'FAIL'
                    Match = 'tools outside the allowed --domains are offered: wit_work_item_write$' }
                @{ Name = 'fake server offering only core/search tools passes'; Tools = 'core_list_projects,search_code'; Exit = 0; Status = 'OK'
                    Match = '^fake-ado 0; .*no tools outside the allowed --domains' }
            )) {
            $cfg = New-Config "fake-$($case.Exit)-$([guid]::NewGuid().ToString('n').Substring(0,6)).json" {
                param($s, $v)
                foreach ($k in @($s.Keys)) { if ($k -ne 'azure-devops') { $s.Remove($k) } }
                $s['azure-devops'] = @{ type = 'stdio'; command = $v.Pwsh
                    args = @('-NoLogo', '-NoProfile', '-File', $v.Fake, $v.Tools, '--domains', 'core', 'search') }
            } -Value @{ Pwsh = $pwshPath; Fake = $fake; Tools = $case.Tools }
            $r = Invoke-Smoke -Config $cfg -Runtime
            $row = $r.Rows | Where-Object Server -EQ 'azure-devops'
            Assert-Case $case.Name (($r.Exit -eq $case.Exit) -and $row -and ($row.Status -eq $case.Status) -and ($row.Detail -match $case.Match)) `
                "(exit $($r.Exit); $($row.Status): $($row.Detail))"
            Write-Host "      $($row.Status): $($row.Detail)"
        }

        Write-Host "`n== Test-StdioServer, env pass-through against a FAKE server" -ForegroundColor Cyan
        # The fake reports (hex-encoded) the env values it received in serverInfo.version. Test-only,
        # harmless values: spaces, quotes, shell metacharacters and a `$HOME` that must stay literal.
        $fakeEnv = Join-Path $fakeDir 'fake-env-probe.ps1'
        $envLog = Join-Path $work 'fake-env-launches.log'
        Set-Content $fakeEnv @'
Add-Content -Path $env:FAKE_ENV_LAUNCH_LOG -Value "env-probe $PID"
function ConvertTo-Hex { param($s) if ($null -eq $s) { 'unset' } else { [Convert]::ToHexString([Text.Encoding]::UTF8.GetBytes($s)) } }
$report = "$(ConvertTo-Hex $env:GUARD_ENV_PROBE).$(ConvertTo-Hex $env:GUARD_ENV_LITERAL)"
while ($null -ne ($line = [Console]::In.ReadLine())) {
    $m = $line | ConvertFrom-Json
    if (-not $m.PSObject.Properties['id']) { continue }
    $result = if ($m.method -eq 'initialize') {
        @{ protocolVersion = '2025-06-18'; capabilities = @{ tools = @{} }; serverInfo = @{ name = 'env-probe'; version = $report } }
    } else { @{ tools = @(@{ name = 'probe'; inputSchema = @{ type = 'object' } }) } }
    [Console]::Out.WriteLine((@{ jsonrpc = '2.0'; id = $m.id; result = $result } | ConvertTo-Json -Depth 8 -Compress))
    [Console]::Out.Flush()
}
'@
        $env:FAKE_ENV_LAUNCH_LOG = $envLog
        $probeValue = 'harmless test value with spaces & "quotes" ;| $HOME'
        $env:GUARD_ENV_PROBE_SRC = $probeValue
        $env:GUARD_ENV_PROBE = $null; $env:GUARD_ENV_LITERAL = $null   # must reach the child ONLY through "env"
        $toHex = { param($s) [Convert]::ToHexString([Text.Encoding]::UTF8.GetBytes($s)) }
        $expected = "$(& $toHex $probeValue).$(& $toHex 'literal-1')"
        $envChange = {
            param($s, $v)
            $s.Clear()
            $s['env-probe'] = [ordered]@{ type = 'stdio'; command = $v.Pwsh; args = @('-NoLogo', '-NoProfile', '-File', $v.Fake)
                env = [ordered]@{ GUARD_ENV_PROBE = '${GUARD_ENV_PROBE_SRC}'; GUARD_ENV_LITERAL = 'literal-1' } }
        }
        $cfg = New-Config 'env-probe.json' $envChange -Value @{ Pwsh = $pwshPath; Fake = $fakeEnv }
        $r = Invoke-Smoke -Config $cfg -Runtime
        $row = $r.Rows | Where-Object Server -EQ 'env-probe'
        Assert-Case 'env: expanded ${VAR} and literal values reach the child process unchanged' `
            (($r.Exit -eq 0) -and $row -and ($row.Status -eq 'OK') -and ($row.Detail -match "^env-probe $([regex]::Escape($expected));")) `
            "(exit $($r.Exit); $($row.Status): $($row.Detail))"
        Assert-Case 'env: the values were not set in the test process itself' ($null -eq $env:GUARD_ENV_PROBE -and $null -eq $env:GUARD_ENV_LITERAL)

        $env:GUARD_ENV_PROBE_SRC = $null
        $r = Invoke-Smoke -Config $cfg -Runtime
        $row = $r.Rows | Where-Object Server -EQ 'env-probe'
        $envLaunches = if (Test-Path $envLog) { @(Get-Content $envLog).Count } else { 0 }
        Assert-Case 'env: an unset ${VAR} in env gives SKIP and the server is not started' `
            (($r.Exit -eq 0) -and $row -and ($row.Status -eq 'SKIP') -and ($row.Detail -eq 'unset: GUARD_ENV_PROBE_SRC') -and ($envLaunches -eq 1)) `
            "(exit $($r.Exit); $($row.Status): $($row.Detail); launches: $envLaunches)"

        Assert-Case 'no stub (pac, dnx, az or any real MCP server) was launched during the runtime checks' (-not (Test-Path $launchLog)) `
            "($(if (Test-Path $launchLog) { (Get-Content $launchLog) -join '; ' }))"
    }
}
finally {
    Restore-ManagedEnv   # exact original state of every variable in $managedEnv, including PATH
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "`n$script:failed test(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll tests passed." -ForegroundColor Green
# Explicit: otherwise $LASTEXITCODE from the last (deliberately failing) case leaks out, for example
# through the GitHub Actions pwsh wrapper, which exits with $LASTEXITCODE.
exit 0
