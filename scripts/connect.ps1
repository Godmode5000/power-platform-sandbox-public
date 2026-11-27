#requires -Version 7.2
<#
.SYNOPSIS
    Signs in the workstation tools to the DEVELOPMENT environment.
.DESCRIPTION
    Interactive device-code sign-in (works in Codespaces and dev containers, which
    have no local browser). Nothing is written to the repository. Tokens live in the
    tools' own caches in the container user's home directory.

      az   -> az login --use-device-code --tenant $env:PP_TENANT_ID
              (also used by the Azure DevOps MCP server via --authentication azcli)
      pac  -> auth profile "dev" for $env:PP_DEV_URL, selected as the active profile
              (pac commands in the terminal act on the active profile)
      az devops -> default organization https://dev.azure.com/$env:AZDO_ORG

    The Dataverse MCP server signs in by itself on first use (see docs/mcp.md).

    Only Dev is supported on purpose. pac always uses the ACTIVE profile, so signing
    in to other environments here could point agent-proposed pac commands at them.
    (PAC is intentionally not configured as an MCP server; see docs/mcp.md.)
    Test, UAT and Production are out of scope for this workstation.
.EXAMPLE
    ./scripts/connect.ps1
.EXAMPLE
    ./scripts/connect.ps1 -Skip az    # only (re)create the pac profile
#>
[CmdletBinding()]
param(
    [ValidateSet('az', 'pac', 'devops')]
    [string[]] $Skip = @()
)
$ErrorActionPreference = 'Stop'

function Get-RequiredVariable([string] $Name, [string] $Hint) {
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "$Name is not set. $Hint Add it as a Codespaces secret for this repository (see README.md), then rebuild or restart the codespace."
    }
    $value.Trim()
}

$devUrl = (Get-RequiredVariable 'PP_DEV_URL' 'It must be the URL of the DEVELOPMENT environment.').TrimEnd('/')
# SHAPE CHECK ONLY. It shows that the value is a public-cloud Dataverse environment URL,
# NOT that the environment is Dev (or isn't Production). That depends on the Codespaces
# secret and on the account's roles (docs/mcp.md, "What actually limits the agents").
# Public cloud: https://<org>.crm[<n>].dynamics.com (Microsoft Learn, "Datacenter regions").
# Sovereign clouds need sign-in options this script doesn't pass (az cloud, pac --cloud).
if ($devUrl -match '^https://[a-z0-9-]+\.crm\.(microsoftdynamics\.us|appsplatform\.us|dynamics\.cn|microsoftdynamics\.de)$') {
    throw 'PP_DEV_URL is a sovereign-cloud URL (US Government GCC High or DoD, China, or Germany). This template supports the public cloud only (see docs/mcp.md).'
}
if ($devUrl -notmatch '^https://[a-z0-9-]+\.crm[0-9]*\.dynamics\.com$') {
    throw "PP_DEV_URL isn't a public-cloud Dataverse environment URL (https://<org>.crm<n>.dynamics.com, no path). Fix the Codespaces secret."
}
if ($devUrl -match '\.crm9\.dynamics\.com$') {
    Write-Warning 'PP_DEV_URL is a US Government (GCC) URL. pac needs --cloud UsGov there, which this script does not pass; GCC is not tested (see docs/mcp.md).'
}
# Print only a hint (first 3 characters of the host's first label), never full identifiers (AGENTS.md rule 4).
$devHost = ([uri]$devUrl).Host
$devHint = 'https://' + $devHost.Substring(0, [Math]::Min(3, $devHost.IndexOf('.'))) + '***.' + $devHost.Split('.', 2)[1]
# Optional safety net. PP_TEST_URL is NOT a Codespaces secret (Test URLs stay out of the codespace),
# but if someone sets it locally anyway, refuse to continue when it equals the Dev URL.
$testUrl = [Environment]::GetEnvironmentVariable('PP_TEST_URL')
if ($testUrl -and $testUrl.Trim().TrimEnd('/') -eq $devUrl) {
    throw 'PP_DEV_URL and PP_TEST_URL are the same. MCP servers must only ever target Dev; fix the secrets first.'
}

if ('az' -notin $Skip) {
    $tenant = Get-RequiredVariable 'PP_TENANT_ID' 'It must be the Microsoft Entra tenant ID (GUID).'
    Write-Host "`n== Azure CLI: device-code sign-in (tenant from PP_TENANT_ID)" -ForegroundColor Cyan
    az login --use-device-code --tenant $tenant --allow-no-subscriptions --output none
    if ($LASTEXITCODE) { throw 'az login failed.' }
    az account show --output none
    if ($LASTEXITCODE) { throw 'az account show failed after sign-in.' }
}

if ('devops' -notin $Skip) {
    $org = [Environment]::GetEnvironmentVariable('AZDO_ORG')
    if ($org) {
        Write-Host "`n== Azure DevOps: default organization from AZDO_ORG" -ForegroundColor Cyan
        az devops configure --defaults "organization=https://dev.azure.com/$($org.Trim())"
        if ($LASTEXITCODE) { throw 'az devops configure failed.' }
    }
    else { Write-Warning 'AZDO_ORG is not set: skipping the Azure DevOps default; the Azure DevOps MCP server will not start.' }
}

if ('pac' -notin $Skip) {
    Write-Host "`n== Power Platform CLI: device-code sign-in to Dev ($devHint)" -ForegroundColor Cyan
    # Replace an existing "dev" profile so the URL always matches PP_DEV_URL.
    pac auth delete --name dev *> $null   # fails harmlessly when no "dev" profile exists yet
    pac auth create --name dev --environment $devUrl --deviceCode
    if ($LASTEXITCODE) { throw 'pac auth create failed.' }
    pac auth select --name dev | Out-Null
    pac auth who *> $null   # output hidden: it shows the user, URL and tenant
    if ($LASTEXITCODE) { throw 'pac auth who failed after sign-in.' }
}

Write-Host "`nSigned in to Dev. Next: ./scripts/Test-McpServers.ps1" -ForegroundColor Green
