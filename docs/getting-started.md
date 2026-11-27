# Getting started

Start here if you're new to this repository. This page walks you through your first build and explains which
operations stay on your machine and which connect to an environment. The details live in the documents it links to.

## What this repository is (and isn't)

It **is** a template for Dynamics 365 CE / Power Platform development: a sample `HelloWorld` solution and plugin,
package validation, a local scratch-solution workflow for experiments, offline CI, and a dev container with MCP
servers and agent rules for working against **one Dev environment**.

It **isn't**:

- a deployment or import tool. Nothing here imports or deploys a solution;
- a way to reach Test, UAT or Production;
- ready for real work as is. The dev container image, publisher and signing key are samples
  ([customer-setup.md](customer-setup.md)).

## Two kinds of operations

| | Local only | Environment-connected |
|---|---|---|
| What | Build, unit tests, solution packaging, package validation, scratch solutions, script tests | Sign-in, MCP servers, pac commands against Dev, bringing Dev changes back as source |
| Needs | .NET SDK, PowerShell 7.4+, Git, nuget.org | A dev container image with the Power Platform tools, a Dev environment, the settings in [README: Environment-connected setup](../README.md#environment-connected-setup-optional) |
| Touches Dataverse | Never | Reads freely. **Every write needs your explicit approval** |
| Runs in CI | Yes | No |

Start with the local part. You can use this repository fully without ever connecting to an environment.

## Step 1: install the prerequisites

- the .NET SDK version in [global.json](../global.json) (`10.0.404`). Check with `dotnet --version`;
- PowerShell 7.4 or later. Check with `pwsh -v`;
- Git.

CI runs on Ubuntu 24.04, so Linux is the tested platform. The scratch scripts' owner and permission checks run only
on Linux and macOS.

## Step 2: clone and build

```bash
git clone <your-copy-of-this-repository>
cd power-platform-sandbox-public
dotnet restore HelloWorld.slnx
dotnet build HelloWorld.slnx -c Release --no-restore
dotnet test  HelloWorld.slnx -c Release --no-build
```

**Expected result:** the build reports `0 Warning(s)` and `0 Error(s)`, and `dotnet test` reports every test as
passed. The restore downloads packages from nuget.org on the first run.

## Step 3: run the full check list

Run the complete list in [README: Build and test](../README.md#build-and-test). It's exactly what CI runs.
**Expected result:** every command exits with code 0, each script test ends with `All tests passed.`, and
`Test-SolutionPackage.ps1` reports `SKIP` for plugin assemblies (the sample plugin isn't linked to the solution yet).
Afterwards, `git status` shows no changes: build output is ignored.

If that list passes, your machine matches CI.

## Step 4: try a scratch solution

```bash
pwsh scripts/New-ScratchSolution.ps1 -Name Demo
(cd /tmp/pp-scratch/Demo && dotnet build . -c Release -p:SolutionPackageType=Both)
pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject /tmp/pp-scratch/Demo/ScratchDemo.cdsproj
pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo
```

Everything happens in `/tmp/pp-scratch/Demo`, outside the repository. Nothing signs in or touches Dataverse. Details,
isolation, cleanup and common refusals: [scratch-solutions.md](scratch-solutions.md).

## Optional: connect to a Dev environment

Only if you want to work against Dataverse. You need your own dev container image ([customer-setup.md](customer-setup.md#2-provide-a-dev-container-image-environment-connected-work-only))
and the settings in [README: Environment-connected setup](../README.md#environment-connected-setup-optional). Then:

1. Open the repository in a codespace or dev container, and trust the workspace when VS Code asks.
2. Sign in to Dev (device code): `./scripts/connect.ps1`
3. Check the MCP servers (lists their tools, never calls one): `./scripts/Test-McpServers.ps1`
4. Keep tool approval on **manual** ([mcp.md](mcp.md#tool-approval)).

## Everyday workflows

- **Plugin work.** Business logic in plain classes, a thin `IPlugin` adapter, xUnit + Moq tests, net462 deployed and
  net10.0 for tests only: [plugins.md](plugins.md). The agent prompt is [new-plugin](../.github/prompts/new-plugin.prompt.md).
  Registering a plugin in Dev is a Dataverse write and needs explicit approval.
- **Changes made in Dev.** They come back as source by export and unpack on a branch with a pull request:
  [sync-from-dev](../.github/prompts/sync-from-dev.prompt.md). Exports go to `/tmp`, never into the repository.
- **Other prompts:** [new-table](../.github/prompts/new-table.prompt.md) (design a table in Dev and bring it back),
  [prepare-release](../.github/prompts/prepare-release.prompt.md) (version bump, checks, release notes; no deployment),
  [scratch-solution](../.github/prompts/scratch-solution.prompt.md).
- **Contributing a change:** [CONTRIBUTING.md](../CONTRIBUTING.md).

## Safety rules to remember

The full rules for people and agents are in [AGENTS.md](../AGENTS.md):

- Touch only the Dev environment in `PP_DEV_URL`. Never Test, UAT or Production.
- No Dataverse write without explicit approval.
- Never switch the pac profile or environment (`pac auth select`, `pac env select`), and never pass `--environment`.
- Never print, store or commit secrets, tokens, tenant IDs or environment URLs.
- Write exports, downloads and screenshots to `/tmp`, not into the repository.
- All changes go through a branch and a pull request. Never push to `main`.
- The sample packages, publisher and signing key are **samples**: never import or use them for real work.

None of the checks in the scripts are a security boundary. They guard against mistakes.

## Documentation map

| Document | What it covers |
|---|---|
| [README.md](../README.md) | Purpose, prerequisites, build and test, scratch workflow, support and limitations, CI |
| [AGENTS.md](../AGENTS.md) | The rules every agent (and person) follows |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | Branches, tests, commits, pull requests |
| [plugins.md](plugins.md) | Plugin architecture, dependency policy, sample signing key, linking to the solution |
| [scratch-solutions.md](scratch-solutions.md) | The scratch workflow, isolation, cleanup, working with Dev |
| [mcp.md](mcp.md) | MCP servers, what limits agents, local file writes, tool approval, troubleshooting |
| [customer-setup.md](customer-setup.md) | Setting up your own project: image, publisher, signing key, CI |
