#requires -Version 7.2
<#
.SYNOPSIS
    Smoke-tests every server in .mcp.json with MCP `initialize` + `tools/list`.
.DESCRIPTION
    Reads the portable .mcp.json (top-level "mcpServers") and expands ${VAR} and
    ${VAR:-default} from the environment, the same way Copilot and Claude Code do.
    Then it talks to each server directly. It only LISTS tools and never calls one,
    so it never changes anything in Dataverse, Azure DevOps or anywhere else.

    A server that needs an unset variable is reported as SKIP.

    The PAC MCP server (`pac copilot mcp`) is intentionally NOT configured: pac
    offers every tool and can't filter them, and the client-side "tools" property
    is not enforced by the server. Before contacting any server, the script FAILS
    if .mcp.json defines a server that launches pac (see docs/mcp.md).

    Server-side restrictions ($ServerPolicy, below) are checked twice:
      - statically, before any server starts: the azure-devops server must be
        started with exactly `--domains core search`. That server enables ALL
        domains when a domain name is unknown, and treats "core,search" as one
        unknown name, so a typo would silently widen it.
      - against the tools the server actually offers: the check FAILS if any
        tool of an excluded domain (for example pipelines_run) is offered.

    For every server, "env" must be absent, null, or an object whose values are all
    strings (numbers, booleans, null values, arrays and nested objects fail; a
    malformed "env" fails instead of being ignored). For stdio servers its
    expanded values are passed to the server process, as clients do.

    Reported tool counts are what each SERVER offers. They say nothing about what a
    given client (Copilot, Claude Code) exposes to the model.

    -ValidateOnly runs only the static checks and starts no server.
    tests/scripts/Test-McpServers.Tests.ps1 covers the checks offline.
.EXAMPLE
    ./scripts/Test-McpServers.ps1
.EXAMPLE
    ./scripts/Test-McpServers.ps1 -ValidateOnly   # configuration checks only; starts nothing
.EXAMPLE
    ./scripts/Test-McpServers.ps1 -Server playwright, azure-devops -TimeoutSeconds 60
.EXAMPLE
    ./scripts/Test-McpServers.ps1 -Server playwright -ListTools   # print every tool name and its readOnly hint
#>
[CmdletBinding()]
param(
    [string[]] $Server,
    [int] $TimeoutSeconds = 45,
    [switch] $ListTools,
    [switch] $ValidateOnly,
    [switch] $PassThru,   # return the result objects instead of a table (used by the tests)
    [string] $ConfigPath = (Join-Path $PSScriptRoot '..' '.mcp.json')
)
$ErrorActionPreference = 'Stop'

function Expand-McpValue {
    param([string] $Value)
    $missing = [System.Collections.Generic.List[string]]::new()
    $pattern = '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}'
    $out = [regex]::Replace($Value, $pattern, {
            param($m)
            $v = [Environment]::GetEnvironmentVariable($m.Groups[1].Value)
            if ($null -ne $v) { return $v }
            if ($m.Groups[2].Success) { return $m.Groups[2].Value }
            $missing.Add($m.Groups[1].Value)
            return $m.Value
        })
    [pscustomobject]@{ Value = $out; Missing = @($missing) }
}

function New-RpcMessage {
    param([int] $Id, [string] $Method, $Params)
    $msg = [ordered]@{ jsonrpc = '2.0' }
    if ($Id -gt 0) { $msg.id = $Id }
    $msg.method = $Method
    if ($null -ne $Params) { $msg.params = $Params }
    $msg | ConvertTo-Json -Depth 10 -Compress
}

$initParams = @{
    protocolVersion = '2025-06-18'
    capabilities    = @{}
    clientInfo      = @{ name = 'Test-McpServers'; version = '1.0' }
}

function Read-RpcResponse {
    param($Process, [int] $Id, [System.Diagnostics.Stopwatch] $Clock)
    while ($Clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $remaining = [int][Math]::Max(1, $TimeoutSeconds * 1000 - $Clock.ElapsedMilliseconds)
        $line = $Process.StandardOutput.ReadLineAsync()
        if (-not $line.Wait($remaining) -or $null -eq $line.Result) { break }
        try { $msg = $line.Result | ConvertFrom-Json -Depth 20 } catch { continue }   # skip non-JSON log lines
        if ($msg.PSObject.Properties['id'] -and $msg.id -eq $Id) { return $msg }
    }
    return $null
}

function Test-StdioServer {
    param([string] $Command, [string[]] $Arguments, [hashtable] $Environment = @{})
    $cmd = Get-Command $Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw "command '$Command' not found on PATH" }
    $psi = [System.Diagnostics.ProcessStartInfo]::new($cmd.Source)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    # The server's "env" from .mcp.json, as Copilot and Claude Code pass it.
    foreach ($k in $Environment.Keys) { $psi.Environment[$k] = $Environment[$k] }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $stderr = $p.StandardError.ReadToEndAsync()
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $p.StandardInput.WriteLine((New-RpcMessage -Id 1 -Method 'initialize' -Params $initParams))
        $p.StandardInput.Flush()
        $init = Read-RpcResponse -Process $p -Id 1 -Clock $clock
        if (-not $init) { throw "no initialize response within $TimeoutSeconds s" }
        if ($init.PSObject.Properties['error']) { throw "initialize error: $($init.error.message)" }

        $p.StandardInput.WriteLine((New-RpcMessage -Id 0 -Method 'notifications/initialized'))
        $p.StandardInput.WriteLine((New-RpcMessage -Id 2 -Method 'tools/list' -Params @{}))
        $p.StandardInput.Flush()
        $tools = Read-RpcResponse -Process $p -Id 2 -Clock $clock
        $list = if ($tools -and $tools.PSObject.Properties['result']) { @($tools.result.tools) } else { @() }
        $toolInfo = if ($tools -and $tools.PSObject.Properties['result']) { $list.Count }
        elseif ($tools) { "error: $($tools.error.message)" }
        else { 'no tools/list response' }
        [pscustomobject]@{
            Version = "$($init.result.serverInfo.name) $($init.result.serverInfo.version)"; Tools = $toolInfo; List = $list
        }
    }
    catch {
        $tail = ''
        if ($stderr.Wait(2000)) { $tail = (($stderr.Result -split "`n") | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | ' }
        if ($tail) { throw "$($_.Exception.Message) (stderr: $tail)" }
        throw
    }
    finally {
        try { $p.StandardInput.Close() } catch { }
        if (-not $p.WaitForExit(3000)) { try { $p.Kill($true) } catch { } }
    }
}

function Invoke-HttpRpc {
    param([string] $Url, [string] $Body, [hashtable] $Headers)
    $h = @{ Accept = 'application/json, text/event-stream' }
    foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
    $r = Invoke-WebRequest -Uri $Url -Method Post -Body $Body -ContentType 'application/json' -Headers $h -TimeoutSec $TimeoutSeconds
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
    # Streamable HTTP may answer as Server-Sent Events: take the JSON from the `data:` lines.
    if ("$($r.Headers['Content-Type'])" -match 'text/event-stream') {
        $text = (($text -split "`n") | Where-Object { $_ -like 'data:*' } | ForEach-Object { $_.Substring(5).Trim() }) -join ''
    }
    $json = if ($text) { $text | ConvertFrom-Json -Depth 20 } else { $null }
    [pscustomobject]@{ Json = $json; Session = ($r.Headers['Mcp-Session-Id'] | Select-Object -First 1) }
}

function Test-HttpServer {
    param([string] $Url, [hashtable] $Headers)
    $init = Invoke-HttpRpc -Url $Url -Body (New-RpcMessage -Id 1 -Method 'initialize' -Params $initParams) -Headers $Headers
    if ($init.Json.PSObject.Properties['error']) { throw "initialize error: $($init.Json.error.message)" }
    $h = @{}
    foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
    if ($init.Session) { $h['Mcp-Session-Id'] = $init.Session }
    $h['MCP-Protocol-Version'] = $init.Json.result.protocolVersion
    try { $null = Invoke-HttpRpc -Url $Url -Body (New-RpcMessage -Id 0 -Method 'notifications/initialized') -Headers $h } catch { }
    $tools = Invoke-HttpRpc -Url $Url -Body (New-RpcMessage -Id 2 -Method 'tools/list' -Params @{}) -Headers $h
    [pscustomobject]@{
        Version = "$($init.Json.result.serverInfo.name) $($init.Json.result.serverInfo.version)"
        Tools   = @($tools.Json.result.tools).Count
        List    = @($tools.Json.result.tools)
    }
}

$config = Get-Content -Raw $ConfigPath | ConvertFrom-Json -AsHashtable

# The PAC MCP server must not be configured (docs/mcp.md, "PAC is not an MCP server").
# pac offers all of its tools and can't filter them; the "tools" property is only a
# client-side selection. Checked for EVERY server, regardless of -Server, and the
# offending server is never started.
function Test-LaunchesPac {
    param($Definition)
    $cmd = [IO.Path]::GetFileNameWithoutExtension("$($Definition.command)")
    $argLine = (@($Definition.args) -join ' ')
    ($cmd -ieq 'pac') -or ($argLine -match '(?i)Microsoft\.PowerApps\.CLI|\bcopilot\s+mcp\b')
}
$pacServers = @($config.mcpServers.Keys | Where-Object { Test-LaunchesPac $config.mcpServers[$_] })

# Server-side restrictions this template requires (docs/mcp.md, "Azure DevOps domains").
# Enforced by the server's own options, not by the client-side "tools" property.
$ServerPolicy = @{
    'azure-devops' = @{
        Domains        = @('core', 'search')
        # Tool-name prefixes of the excluded domains: pipelines, repositories, wiki,
        # test-plans, work-items, work, advanced-security, mcp-apps.
        ForbiddenTools = '^(pipelines|repo|wiki|testplan|wit|work|advsec|mcp_apps)_'
    }
}
# Domains known to @azure-devops/mcp 2.11.0 (dist/shared/domains.js); used for messages only.
$KnownAdoDomains = @('advanced-security', 'pipelines', 'core', 'repositories', 'search',
    'test-plans', 'wiki', 'work', 'work-items', 'mcp-apps')

function Get-DomainProblem {
    <# Returns $null if the server's --domains arguments match the policy, otherwise the reason. #>
    param([string] $Name, $Definition)
    $policy = $ServerPolicy[$Name]
    if (-not $policy) { return $null }
    $argv = @($Definition.args | ForEach-Object { "$_" })
    if ($argv | Where-Object { $_ -match '^(--domains|-d)=' }) {
        return 'pass --domains and each domain as separate arguments, not --domains=...'
    }
    $at = @(for ($i = 0; $i -lt $argv.Count; $i++) { if ($argv[$i] -in '--domains', '-d') { $i } })
    if ($at.Count -eq 0) { return 'no --domains argument: the server would enable ALL domains' }
    if ($at.Count -gt 1) { return '--domains is given more than once' }
    $values = @(if ($at[0] -lt $argv.Count - 1) { $argv[($at[0] + 1)..($argv.Count - 1)] })
    if ($values.Count -eq 0) { return 'no domains after --domains: the server would enable ALL domains' }
    if ($values | Where-Object { $_ -like '-*' }) { return '--domains must be the last argument (it takes every argument after it)' }
    if ($values | Where-Object { $_ -ieq 'all' }) { return "'all' enables ALL domains" }
    $comma = @($values | Where-Object { $_ -match ',' })
    if ($comma) { return "comma-separated domains '$($comma -join ' ')' are one unknown name to the server, which then enables ALL domains. Pass each domain as its own argument" }
    $unknown = @($values | Where-Object { $_.ToLowerInvariant() -notin $KnownAdoDomains })
    if ($unknown) { return "unknown domain '$($unknown -join "', '")': the server ignores it and, if no valid domain remains, enables ALL domains" }
    $want = ($policy.Domains | Sort-Object) -join ' '
    $have = ($values | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique) -join ' '
    if ($have -ne $want) { return "--domains must be exactly '$($policy.Domains -join ' ')', found '$($values -join ' ')'" }
    return $null
}

function Get-EnvShapeProblem {
    <#
    "env" must be absent, null, or an object whose values are all strings. Applies to EVERY server.
    Numbers, booleans, null values, arrays and nested objects are rejected: clients differ in how (or
    whether) they convert them, so what the server would receive is not well defined.
    #>
    param($Definition)
    if ($Definition.Keys -notcontains 'env' -or $null -eq $Definition.env) { return $null }
    if ($Definition.env -isnot [System.Collections.IDictionary]) { return '"env" must be an object of NAME: value pairs' }
    $bad = @($Definition.env.Keys | Where-Object { $Definition.env[$_] -isnot [string] })
    if ($bad) { return "env value(s) $($bad -join ', ') must be strings" }
    return $null
}

$results = foreach ($name in $config.mcpServers.Keys) {
    $def = $config.mcpServers[$name]
    $row = [ordered]@{ Server = $name; Type = $def.type; Status = ''; Detail = '' }
    # Static checks run for EVERY server, regardless of -Server, and a failing server is never started.
    $problem = if ($name -in $pacServers) {
        'launches the PAC MCP server, which this template does not configure (see docs/mcp.md). Remove it from .mcp.json; use pac in the terminal'
    }
    else { Get-DomainProblem -Name $name -Definition $def }
    if (-not $problem) { $problem = Get-EnvShapeProblem $def }   # a malformed "env" is never silently ignored
    if ($problem) {
        $row.Status = 'FAIL'; $row.Detail = $problem
        [pscustomobject]$row
        continue
    }
    if ($Server -and $name -notin $Server) { continue }
    if ($ValidateOnly) {
        $row.Status = 'OK'; $row.Detail = 'configuration valid; not started (-ValidateOnly)'
        [pscustomobject]$row
        continue
    }
    try {
        $missing = @()
        $r = $null
        if ($def.type -eq 'http') {
            $u = Expand-McpValue $def.url
            $missing += $u.Missing
            $headers = @{}
            if ($def.headers) {
                foreach ($k in @($def.headers.Keys)) {
                    $e = Expand-McpValue $def.headers[$k]; $missing += $e.Missing; $headers[$k] = $e.Value
                }
            }
            if (-not $missing) { $r = Test-HttpServer -Url $u.Value -Headers $headers }
        }
        elseif (-not $def.type -or $def.type -eq 'stdio') {
            $c = Expand-McpValue $def.command
            $missing += $c.Missing
            $argv = @(foreach ($a in @($def.args | Where-Object { $null -ne $_ })) { $e = Expand-McpValue $a; $missing += $e.Missing; $e.Value })
            $envVars = @{}
            if ($def.env -is [System.Collections.IDictionary]) {
                foreach ($k in @($def.env.Keys)) { $e = Expand-McpValue "$($def.env[$k])"; $missing += $e.Missing; $envVars[$k] = $e.Value }
            }
            if (-not $missing) { $r = Test-StdioServer -Command $c.Value -Arguments $argv -Environment $envVars }
        }
        else { throw "unsupported type '$($def.type)'" }

        if ($missing) { $row.Status = 'SKIP'; $row.Detail = "unset: $(($missing | Select-Object -Unique) -join ', ')" }
        else {
            $row.Status = 'OK'; $row.Detail = "$($r.Version); tools offered by server: $($r.Tools)"
            $forbidden = if ($ServerPolicy[$name]) { $ServerPolicy[$name].ForbiddenTools }
            if ($forbidden) {
                $extra = @($r.List | ForEach-Object { $_.name } | Where-Object { $_ -match $forbidden })
                if ($extra) { $row.Status = 'FAIL'; $row.Detail += "; tools outside the allowed --domains are offered: $($extra -join ', ')" }
                elseif (@($r.List).Count -eq 0) { $row.Status = 'FAIL'; $row.Detail += '; no tools offered, so the domain restriction could not be verified' }
                else { $row.Detail += '; no tools outside the allowed --domains' }
            }
            if ($ListTools) {
                foreach ($t in $r.List) {
                    $ro = if ($t.PSObject.Properties['annotations'] -and $t.annotations.PSObject.Properties['readOnlyHint']) { $t.annotations.readOnlyHint } else { '?' }
                    Write-Host ("  {0,-16} readOnly={1,-5} {2}" -f $name, $ro, $t.name)
                }
            }
        }
    }
    catch { $row.Status = 'FAIL'; $row.Detail = $_.Exception.Message }
    [pscustomobject]$row
}
if ($PassThru) { $results } else { $results | Format-Table -AutoSize -Wrap }
if ($results.Status -contains 'FAIL') { exit 1 }
