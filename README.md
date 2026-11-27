# power-platform-sandbox-public

A small, opinionated template for **Dynamics 365 CE / Power Platform** development. It gives you a sample
Dataverse solution and plugin that build and test offline, a throwaway "scratch solution" workflow for
experiments, offline CI, and a dev container configuration with MCP servers and agent rules for working
against **one Dev environment**.

**New here?** Read [docs/getting-started.md](docs/getting-started.md). To make a change, follow
[CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see [SECURITY.md](SECURITY.md).

## What you get

- **`HelloWorld` sample solution** ([src/solutions/HelloWorld](src/solutions/HelloWorld)): an unpacked Dataverse
  solution with a `.cdsproj`, packaged as unmanaged and managed zips.
- **Sample plugin** ([src/plugins/HelloWorld.Plugins](src/plugins/HelloWorld.Plugins)): business logic in a plain
  class, a thin `IPlugin` adapter, and xUnit + Moq tests. Builds for `net462` (Dataverse) and `net10.0` (tests only).
- **Package validation** ([scripts/Test-SolutionPackage.ps1](scripts/Test-SolutionPackage.ps1)): offline checks on
  the built solution zips.
- **Scratch solutions** ([docs/scratch-solutions.md](docs/scratch-solutions.md)): create, build, validate and remove a
  local, throwaway solution project outside the repository.
- **Offline CI** ([.github/workflows/ci.yml](.github/workflows/ci.yml)): locked restore, build with warnings as
  errors, tests, packaging, package validation and script tests. No secrets, no environment access.
- **Dev container and MCP configuration** for environment-connected work: [.devcontainer/devcontainer.json](.devcontainer/devcontainer.json),
  [.mcp.json](.mcp.json) and agent rules in [AGENTS.md](AGENTS.md) (see [Limitations](#limitations)).

## Prerequisites

**For local build and test** (no Power Platform account needed):

| What | Version |
|---|---|
| .NET SDK | The version in [global.json](global.json) (`10.0.404`) |
| PowerShell | 7.4 or later (`pwsh`) |
| Git | Any recent version |
| OS | Linux. CI runs on Ubuntu 24.04. Windows and macOS aren't tested in CI |
| Network | Access to nuget.org for the NuGet restore |

**For environment-connected work** (optional): a dev container image with the Power Platform tools, a Dev
environment, and the settings in [Environment-connected setup](#environment-connected-setup-optional).

## Quick start (local only)

```bash
git clone <your-copy-of-this-repository>
cd power-platform-sandbox-public
dotnet restore HelloWorld.slnx
dotnet build HelloWorld.slnx -c Release --no-restore
dotnet test  HelloWorld.slnx -c Release --no-build
```

Expected result: the build finishes with no warnings and every test passes. Nothing here signs in or contacts
Dataverse.

## Build and test

These are the commands CI runs: the first seven in order in the `build` job, the last one in the `mcp-guards` job.
Run them from the repository root:

```bash
dotnet restore HelloWorld.slnx                         # NuGet restore from the committed lock files
dotnet build HelloWorld.slnx -c Release --no-restore   # plugin (net462 + net10.0) and tests
dotnet test  HelloWorld.slnx -c Release --no-build     # xUnit + Moq, no Dataverse needed
dotnet build src/solutions/HelloWorld -c Release -p:SolutionPackageType=Both
                                                       # bin/Release/HelloWorld.zip (unmanaged) + HelloWorld_managed.zip
pwsh tests/scripts/Test-SolutionPackage.Tests.ps1      # fixture tests for the package check (needs the plugin build)
pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/HelloWorld/HelloWorld.cdsproj
                                                       # offline checks on both zips
pwsh tests/scripts/Test-ScratchSolution.Tests.ps1      # scratch workflow: scaffold, build, validate, removal guards
pwsh tests/scripts/Test-McpServers.Tests.ps1 -IncludeRuntime   # MCP configuration and PP_DEV_URL guards, offline
```

- CI sets `ContinuousIntegrationBuild=true`, which makes the restore **locked**: a lock file that doesn't match the
  project fails with `NU1004`. To get the same locally, run `export ContinuousIntegrationBuild=true` first.
- Always pass `-p:SolutionPackageType=Both` to the solution build. Without it, a Release build writes a **managed**
  package to `HelloWorld.zip`, and `Test-SolutionPackage.ps1` fails on it.
- Compiler and NuGet warnings, including NuGet vulnerability findings, fail the build. Package versions are pinned
  with lock files. Details: [docs/plugins.md](docs/plugins.md).

## Scratch solutions

For experiments that shouldn't touch `src/solutions/`, create a local, throwaway solution project outside the
repository, then package and validate it. Nothing in this workflow signs in, touches Dataverse, imports or deploys.
The build's NuGet restore needs nuget.org unless the packages are already cached.

```bash
pwsh scripts/New-ScratchSolution.ps1 -Name Demo          # /tmp/pp-scratch/Demo, UniqueName ScratchDemo, version 0.0.0.1
(cd /tmp/pp-scratch/Demo && dotnet build . -c Release -p:SolutionPackageType=Both)   # from inside: its global.json applies
pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject /tmp/pp-scratch/Demo/ScratchDemo.cdsproj
pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo
```

Isolation, cleanup of interrupted runs, the manual steps that involve Dev, and what each refusal means:
[docs/scratch-solutions.md](docs/scratch-solutions.md).

## Supported and not supported

| Supported | Not supported |
|---|---|
| Local build, unit tests, solution packaging and offline package validation | Importing or deploying a solution to any environment |
| Scratch solutions: create, build, validate, remove (local files only) | Deployment pipelines, Azure DevOps pipelines, OIDC |
| Offline CI on GitHub Actions | The Solution Checker (`pac solution check`) |
| Manual, approved work against **one Dev environment** through pac in the terminal and the MCP servers in `.mcp.json` | Access to Test, UAT or Production from the workstation |
| Bringing Dev changes back as source (export and unpack, [sync-from-dev](.github/prompts/sync-from-dev.prompt.md)) | PAC as an MCP server ([docs/mcp.md](docs/mcp.md#pac-is-not-an-mcp-server)) |

## Limitations

- **The dev container image isn't public.** The image in `.devcontainer/devcontainer.json` is the template
  author's and isn't available to other users. To use a codespace or dev container, point it at an image you build
  yourself ([docs/customer-setup.md](docs/customer-setup.md)). Local build and test don't need the image.
- **The plugin isn't linked to the solution yet**, so the packages contain no plugin assembly and the package
  check reports `SKIP` for it. Linking needs a registration in Dev first
  ([docs/plugins.md](docs/plugins.md#linking-the-plugin-to-the-solution-after-registration-in-dev)).
- **`PP_DEV_URL` can't be verified.** Nothing in the configuration can tell a Dev environment from Production.
  `connect.ps1` only checks the URL's shape, and only public-cloud URLs are accepted
  ([docs/mcp.md](docs/mcp.md#what-actually-limits-the-agents)).
- **The checks in the scripts guard against mistakes. They aren't a security boundary.** What limits agents is
  the signed-in account's permissions and manual approval of every tool call.
- The publisher `PPWorkstation` / `ppw` / `10000` and the plugin signing key are **samples**. Replace them before
  real work ([docs/customer-setup.md](docs/customer-setup.md#4-replace-the-sample-publisher-and-signing-key)).

## Environment-connected setup (optional)

This part needs a dev container image with the tools (see [Limitations](#limitations)), a Dev environment, and
these settings:

| What | Where | Notes |
|---|---|---|
| Codespaces secret `PP_DEV_URL` | GitHub → Settings → Codespaces → Secrets, scoped to your repository | URL of the **Dev** environment, `https://<org>.crm<n>.dynamics.com`. **Must be Dev**: nothing can verify that it isn't Production |
| Codespaces secret `PP_TENANT_ID` | same | Microsoft Entra tenant ID (GUID) |
| Codespaces secret `AZDO_ORG` | same | Azure DevOps organization name (only for the `azure-devops` MCP server) |
| Dataverse MCP | Power Platform admin center (tenant admin) | Turn on Dataverse MCP for Dev and allow the "Dataverse CLI" client (app ID `0c412cc3-0dd6-449b-987f-05b053db9457`) with admin consent |
| Dev security role | Power Platform admin center (environment admin) | A role in **Dev** that allows the work you do there |
| Copilot MCP policy | GitHub organization or enterprise → Copilot policies | Copilot Business/Enterprise only: enable **"MCP servers in Copilot"** |
| Workspace Trust | VS Code prompt on first open | Trust the workspace; Restricted mode blocks workspace MCP servers |

None of these values is a credential, and none is stored in the repository. Sign-in is interactive (device code).
Don't add Test, UAT or Production URLs as secrets. In a local dev container, Codespaces secrets aren't available:
set the three variables inside the container before running `connect.ps1`.

Then, inside the codespace or dev container:

```powershell
./scripts/connect.ps1          # device-code sign-in: az, az devops defaults, and a "dev" pac profile for PP_DEV_URL
./scripts/Test-McpServers.ps1  # starts each MCP server, lists its tools, never calls one
```

The MCP servers in `.mcp.json` are `dataverse`, `azure-devops` (limited to the `core` and `search` domains),
`microsoft-learn` and `playwright`. Keep tool approval on **manual**. Details, the guards and troubleshooting:
[docs/mcp.md](docs/mcp.md).

Any Dataverse write (tables, columns, plugin registration, security roles, imports, data) needs your explicit
approval. The rules for agents and people are in [AGENTS.md](AGENTS.md).

## Continuous integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every pull request to `main`, on every push to `main`,
weekly (to catch new NuGet advisories) and on demand. It uses **no secrets** and contacts no Dataverse, Azure
DevOps or Power Platform endpoint. Its token can only read the repository.

| Job | What it does |
|---|---|
| `mcp-guards` | `Test-McpServers.Tests.ps1 -IncludeRuntime`: the offline MCP configuration and `PP_DEV_URL` guard tests |
| `build` | Locked restore, build, unit tests, both solution packages, `Test-SolutionPackage.ps1` and its fixture tests, the scratch solution tests, and a check that the build changed no tracked files |
| `ci-ok` | Succeeds only when every job above succeeded. This is the one check to require on `main` |

Artifacts (kept 7 days): `test-results` (TRX) and `HelloWorld-SAMPLE-packages-NOT-FOR-DEPLOYMENT`, sample
packages for inspection only. Never import them anywhere.

**Repository settings** (set by hand; a copy of the repository doesn't inherit them):

- **Settings → Actions → General:** workflow permissions **Read repository contents**; turn off "Allow GitHub
  Actions to create and approve pull requests"; allow only actions created by GitHub and require actions to be
  pinned to a full-length commit SHA; require approval before workflows from outside contributors' forks run.
- **Ruleset on `main`:** require a pull request and the status check **`ci-ok`**, and block force pushes and deletion.
- **Dependabot:** version updates come from [.github/dependabot.yml](.github/dependabot.yml). Turn on Dependabot
  alerts under Settings → Code security if you want them too.

## Repository layout

```
.devcontainer/devcontainer.json   dev container: image (pinned by tag + digest), secrets, extensions
.mcp.json                         the only MCP configuration (Copilot and Claude Code)
.vscode/settings.json             shared editor settings (no tool auto-approval)
AGENTS.md                         rules for all agents; CLAUDE.md and .github/copilot-instructions.md point here
CONTRIBUTING.md, SECURITY.md      how to contribute; how to report a vulnerability
.github/prompts/                  agent prompts: new-table, new-plugin, sync-from-dev, prepare-release, scratch-solution
.github/workflows/ci.yml          offline CI
.github/pull_request_template.md  what a pull request description contains
.github/dependabot.yml            weekly version updates for GitHub Actions and NuGet
global.json                       pins the .NET SDK
Directory.Build.props             warnings as errors, NuGetAudit, lock files, locked restore in CI
scripts/connect.ps1               device-code sign-in to Dev (az, az devops, pac)
scripts/Test-McpServers.ps1       MCP configuration checks and smoke test (initialize + tools/list)
scripts/Test-SolutionPackage.ps1  offline checks on built solution zips
scripts/New-ScratchSolution.ps1   create a local scratch solution in /tmp/pp-scratch
scripts/Remove-ScratchSolution.ps1  guarded removal of one scratch folder (local files only)
src/solutions/HelloWorld/         sample Dataverse solution (.cdsproj), publisher PPWorkstation / ppw
src/plugins/HelloWorld.Plugins/   sample plugin: net462 (deployed) + net10.0 (tests only)
tests/plugins/                    xUnit + Moq unit tests
tests/scripts/                    offline tests for the scripts
docs/                             getting-started, plugins, scratch-solutions, mcp, customer-setup
```

## Agents

- **GitHub Copilot** reads [AGENTS.md](AGENTS.md) through `.github/copilot-instructions.md`, the MCP servers in
  `.mcp.json` and the prompts in `.github/prompts/`.
- **Claude Code** reads `AGENTS.md` through `CLAUDE.md` and the same `.mcp.json`, and asks you to approve the
  project's MCP servers on first use.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Restore fails with `NU1004` | The lock file doesn't match the project. After changing a package version, run `dotnet restore` and commit the updated `packages.lock.json` ([docs/plugins.md](docs/plugins.md#dependency-policy)) |
| `Test-SolutionPackage.ps1` fails with `Access to the path '…/src/solutions/HelloWorld' is denied` | Pass the `.cdsproj` file, not its folder: `-SolutionProject src/solutions/HelloWorld/HelloWorld.cdsproj` |
| The package check reports `Managed is '1', expected '0'` for `HelloWorld.zip` | Rebuild with `-p:SolutionPackageType=Both` |
| `Test-SolutionPackage.Tests.ps1` stops with `Missing …HelloWorld.Plugins.dll. Build first` | Build the plugin first: `dotnet build HelloWorld.slnx -c Release` |
| A scratch script or the scratch tests don't start | They need PowerShell 7.4 or later (`#requires -Version 7.4`). Check `$PSVersionTable.PSVersion` |
| A scratch script refuses, for example "writable by group or others" or "changed after it was checked" | See [Common refusals](docs/scratch-solutions.md#common-refusals) |
| Codespace creation fails pulling the image | The image isn't available to you. Use your own image ([docs/customer-setup.md](docs/customer-setup.md)) |
| `connect.ps1`: "PP_DEV_URL is not set" | Add the Codespaces secret, then **rebuild** the codespace (secrets are read when the container starts) |
| MCP problems | See [docs/mcp.md](docs/mcp.md#troubleshooting) |

## License

[MIT](LICENSE). The sample signing key and publisher are samples; see [Limitations](#limitations).
