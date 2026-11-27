# MCP servers

## One configuration file: `.mcp.json`

All MCP servers are defined **once**, in the workspace-root `.mcp.json`, using the portable format
(top-level `mcpServers`).

| Reader | Reads `.mcp.json`? |
|---|---|
| VS Code **Copilot harness** (agent mode) | Yes, directly |
| GitHub Copilot CLI | Yes (project file) |
| Claude Code | Yes (project scope, asks for approval on first use) |

There is deliberately **no** `.vscode/mcp.json` and no `customizations.vscode.mcp` in
`devcontainer.json`. Both use the older VS Code-specific format for the deprecated Local harness, and
VS Code's documentation recommends the native destinations for new Copilot configurations. One file
means no drift between agents.

Inside Codespaces the agent harness runs in the container, so the stdio servers start **in the
codespace**, using the binaries installed in the image. `${PP_DEV_URL}` and `${AZDO_ORG}` are expanded from the
container environment, which is where Codespaces puts the secrets.

## Servers

| Server | Transport | Launch | Auth | Scope |
|---|---|---|---|---|
| `dataverse` | stdio | `dataverse mcp ${PP_DEV_URL}` | Signs in on first start (see limitations) | **Dev only**: whatever `PP_DEV_URL` points to, which can't be verified automatically |
| `azure-devops` | stdio | `mcp-server-azuredevops ${AZDO_ORG} --authentication azcli --domains core search` | `az login` from `connect.ps1` | Organization in `AZDO_ORG`; **domains `core` and `search` only** (see [Azure DevOps domains](#azure-devops-domains)) |
| `microsoft-learn` | http | `https://learn.microsoft.com/api/mcp` | None | Public docs |
| `playwright` | stdio | `playwright-mcp --headless --isolated --browser chromium` | None | In-memory browser profile |

### PAC is not an MCP server

The PAC CLI's built-in MCP server (`pac copilot mcp --run`) is **intentionally not configured** in
`.mcp.json`.

- In pac 2.16.1 it offers **288 tools**, none with read-only hints. They include tenant
  administration (`admin_*`, `licensing_*`, `governance_*`, `user-management_*`), elevation
  (`admin_self-elevate`), `solution_import`, `env_select` (switches the active environment) and many
  tools that accept `--environment` or `--environment-id` and can reach any environment your account can.
- pac has **no option to limit which tools it offers** (`--run` is its only option).
- Listing a few PAC tools in the `tools` property doesn't help. That property is a **client-side
  selection**: the server still offers all 288 tools, and a client that doesn't honour `tools`, or a
  second PAC server definition, exposes all of them.

**PAC stays available in the terminal.** `pac` is installed in the image and `connect.ps1` creates
the Dev profile. Run commands such as `pac auth who`, `pac env list`, `pac solution export` and
`pac solution unpack` yourself, or approve each one when an agent proposes it in the terminal. This is
the same pac with the same signed-in profile, so the rules in `AGENTS.md` apply: never switch the
profile or environment, and never pass `--environment`, `--environment-id` or another environment's URL.
See [Local file writes](#local-file-writes).

`scripts/Test-McpServers.ps1` **fails** if `.mcp.json` defines a server that launches pac
(`pac`, `copilot mcp`, or `dnx Microsoft.PowerApps.CLI.Tool`), without starting it. Don't add the
PAC MCP server back to `.mcp.json`, a user-level MCP configuration, or through **MCP: Add Server**.

### Azure DevOps domains

`mcp-server-azuredevops` registers tools only for the domains passed with `--domains`. Unlike the
`tools` property, this is enforced **by the server**. The template enables only `core` (projects,
teams, identities) and `search` (code, wiki and work-item search). In `@azure-devops/mcp` 2.11.0 none
of their tools is a write tool by name.

Excluded, with the write tools they would add:

| Domain | Write tools it would add |
|---|---|
| `pipelines` | `pipelines_run` (can start deployments), `pipelines_write` |
| `repositories` | `repo_file_write`, `repo_create_branch`, `repo_pull_request_write`, `repo_pull_request_thread_write` |
| `work-items` | `wit_work_item_write`, `wit_work_item_comment_write`, `wit_work_item_link_write`, `wit_work_item_attachment_upload` |
| `wiki`, `test-plans`, `work` | `wiki_upsert_page`, `testplan_*_write`, `work_capacity_write`, `work_iteration_write` |
| `advanced-security` | none (read-only alerts), excluded because it isn't needed |

This also removes reading work items by ID and running work-item queries; `search_workitem` remains.
Do pipeline, repository and work-item changes in the Azure DevOps web UI, or with `az` commands that
you run or approve in the terminal. Your Azure DevOps permissions still apply to those.

**The server fails open.** An unknown domain name is only logged; if no valid domain remains, the
server enables **all** domains. A comma-separated value (`"core,search"`) is one unknown name. So:

- pass `--domains` last, with each domain as its own argument;
- `scripts/Test-McpServers.ps1` **fails before starting anything** unless `azure-devops` has exactly
  `--domains core search` (in any order, `-d` also accepted), and **fails after `tools/list`** if the
  server offers any tool of an excluded domain (for example `pipelines_run`).

Don't widen the domains without reviewing the write tools they add.

### What actually limits the agents

The `tools` property in `.mcp.json` (`["*"]` on every server here) is **not** a security boundary.
It's a client-side selection that some clients honour and others don't, and it doesn't change what
the server itself offers or bypass tool approval. What limits the agents is:

- the **permissions of the signed-in account** in each environment and in Azure DevOps (the real boundary);
- **manual approval** of every tool call and terminal command (see [Tool approval](#tool-approval));
- the rules in `AGENTS.md`;
- server-side options such as the Azure DevOps `--domains` restriction, and which servers are
  configured at all (this is why PAC isn't among them). These reduce the tool surface,
  **not** the account's permissions.

The configuration checks in `scripts/Test-McpServers.ps1` aren't on this list. They check what
`.mcp.json` says and what a server offers at startup. They don't limit what a server executes.

**`PP_DEV_URL` can't be verified locally.** `connect.ps1` only checks the shape: it refuses anything
that isn't a public-cloud environment URL, `https://<org>.crm<n>.dynamics.com` with no path. That check
**doesn't prove the environment is Dev**, or that it isn't Production. Whether it is depends on the
Codespaces secret and on your account's roles, which only you and your tenant admin control.

- **Public cloud only.** Sovereign-cloud URLs (US Government GCC High `*.crm.microsoftdynamics.us`,
  DoD `*.crm.appsplatform.us`, China `*.crm.dynamics.cn`, legacy Germany `*.crm.microsoftdynamics.de`)
  are refused, because `connect.ps1` doesn't configure their sign-in endpoints (`az cloud set`,
  `pac auth create --cloud`) or their Azure DevOps endpoints.
- **US Government GCC** (`*.crm9.dynamics.com`) uses the public domain and passes the check with a
  warning. pac needs `--cloud UsGov` there, which `connect.ps1` doesn't pass, so GCC is **not tested**.

## Local file writes

Some MCP tools and terminal commands write **local files**. "No Dataverse writes" doesn't mean "read-only":

| Source | Local writes | Where |
|---|---|---|
| Playwright MCP | Screenshots, PDFs, snapshots | Default: `.playwright-mcp/` in the workspace root (git-ignored). **If the agent passes a file name, the file is written relative to the workspace root and is not ignored.** `--output-dir` does not change that, which was tested with playwright-mcp 0.0.86 |
| pac CLI in the terminal | `solution export`, `solution unpack`, `modelbuilder build` and others | The path you pass. `--overwrite` replaces existing files |
| Scratch solution scripts and builds (docs/scratch-solutions.md) | `New-ScratchSolution.ps1` creates the folder; `dotnet build` writes `bin/` and `obj/` inside it and stores restored packages in the NuGet cache (default `~/.nuget/packages`); `Remove-ScratchSolution.ps1` deletes one marked folder | `/tmp/pp-scratch/<Name>/`, outside the repository (root mode 0700 on Linux and macOS). The restore may download from nuget.org unless the packages are already cached |
| Dataverse and Azure DevOps MCP | Not verified | Review any tool argument that names a path before approving |

Safe approach for exports and other generated files:

```bash
mkdir -p /tmp/sync                                   # outside the repository
pac solution export --name HelloWorld --path /tmp/sync/HelloWorld.zip
pac solution unpack --zipfile /tmp/sync/HelloWorld.zip --folder src/solutions/HelloWorld/src --packagetype Unmanaged
rm -rf /tmp/sync                                     # remove the temporary export
```

- Export, download and generate into `/tmp/...`, never directly into the repository. Copy in only what
  belongs in source control, as `sync-from-dev` does.
- Ask agents to save screenshots under `/tmp`, and check `git status` before committing.
- Never run `pac solution export` with `--overwrite` against a path inside the repository.

## Tool approval

- Copilot's default permission level is **Manual permissions**: you approve each tool call. Keep it.
- The repository commits **no** auto-approve settings. Don't enable **Allow all** or the global auto-approve
  user setting for this workspace, and never choose **Always Allow** for Dataverse or Azure DevOps write tools,
  or for `pac` commands in the terminal.
- The `tools` property is a client-side selection, not a security boundary, and it doesn't bypass approval
  (see [What actually limits the agents](#what-actually-limits-the-agents)).
- Workspace MCP servers only start in a **trusted** workspace (Workspace Trust).

## Authentication limitations

- **Device code everywhere we can.** `connect.ps1` uses device code for az and pac, because a codespace
  has no local browser for redirect-based sign-in.
- **Dataverse MCP** authenticates on its own when it starts. Microsoft's documentation says only
  "sign in when prompted"; this template doesn't verify that the prompt works in a codespace. The server
  also needs the tenant prerequisites in the README.
  It connects to `PP_DEV_URL` on startup, so a wrong or unreachable URL makes it fail immediately.
- **Azure DevOps MCP** reuses the `az` session (`--authentication azcli`). If `az login` has expired,
  rerun `./scripts/connect.ps1 -Skip pac`.
- **pac in the terminal** (there's no PAC MCP server) acts on the **active** pac profile. `connect.ps1`
  creates and selects the `dev` profile; don't create other profiles in the same codespace.
- Tokens stay in the tools' caches in the container's home directory. They're lost when the codespace is
  deleted, and never written to the repository.

## Claude Code

Claude Code reads the same `.mcp.json` and asks you to approve the project's servers on first use.

`.mcp.json` defines no PAC server, so Claude Code doesn't get PAC MCP tools from this repository.
Assume Claude Code ignores the `tools` property and exposes **every tool each approved server
offers**. That's acceptable for the four servers here only together with manual approval and the
account permissions described in [What actually limits the agents](#what-actually-limits-the-agents).

- Don't add a PAC MCP server to Claude Code yourself (`claude mcp add`, user or local scope).
- pac commands that Claude Code proposes in the terminal need your approval, like any other command.

## Troubleshooting

Run `./scripts/Test-McpServers.ps1` first. It performs `initialize` + `tools/list` for every server.
`./scripts/Test-McpServers.ps1 -ValidateOnly` runs only the configuration checks and starts nothing.
`pwsh tests/scripts/Test-McpServers.Tests.ps1` runs the offline regression tests for those checks
and for the `PP_DEV_URL` shape check.

| Result | Cause and fix |
|---|---|
| `SKIP unset: PP_DEV_URL` / `AZDO_ORG` | Codespaces secret missing. Add it and rebuild the codespace |
| `dataverse FAIL ... Name or service not known` | `PP_DEV_URL` is wrong or the host is unreachable |
| `dataverse` fails after sign-in | Dataverse MCP isn't enabled for Dev, or the Dataverse CLI client isn't allowed or consented (tenant admin) |
| `<name> FAIL ... launches the PAC MCP server` | A server in `.mcp.json` starts pac. Remove it; use pac in the terminal (see [PAC is not an MCP server](#pac-is-not-an-mcp-server)) |
| `azure-devops FAIL ... --domains ...` (before start) | The `azure-devops` arguments don't end with exactly `--domains core search`. Restore them; see [Azure DevOps domains](#azure-devops-domains) |
| `azure-devops FAIL ... tools outside the allowed --domains are offered` | The server ignored the restriction (for example a renamed domain after an upgrade). Don't use the server until `.mcp.json` is fixed |
| `connect.ps1`: "isn't a public-cloud Dataverse environment URL" / "sovereign-cloud URL" | Fix the `PP_DEV_URL` secret: `https://<org>.crm<n>.dynamics.com`, no path. Sovereign clouds aren't supported |
| PAC tools appear in Copilot | Another configuration adds a PAC server (user `mcp.json`, `~/.copilot/mcp-config.json`, **MCP: Add Server**, an extension). Check **MCP: List Servers** for its source, then remove or disable it |
| `azure-devops` tools fail with 401 | `az login` expired or the account has no access to the organization |
| Servers don't appear in Copilot | Workspace not trusted; the "MCP servers in Copilot" policy is disabled (Copilot Business/Enterprise); or Copilot is using the deprecated Local harness. Check the MCP server list in the Chat view |
| `playwright` can't launch the browser | The image must provide Chromium for Playwright (for example through `PLAYWRIGHT_BROWSERS_PATH`) |
