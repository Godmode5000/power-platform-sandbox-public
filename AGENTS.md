# AGENTS.md

Rules for every coding agent in this repository: GitHub Copilot (primary) and
Claude Code (secondary). `.github/copilot-instructions.md` and `CLAUDE.md` only point here.

## Project
- Dynamics 365 CE / Power Platform template for local development and experiments against one Dev environment.
  Source of truth is this repository.
- Publisher **PPWorkstation**, customization prefix **`ppw`**, option value prefix **10000**.
  These are for the template's sample only. Real projects replace them (docs/customer-setup.md).
- Layout:
  - `src/solutions/<Name>/`: unpacked solution with `.cdsproj`
  - `src/plugins/<Name>.Plugins/`: plugin code
  - `tests/plugins/`: unit tests
  - `scripts/`: workstation scripts

## Environments (hard rules)
1. **Only the Dev environment** (`PP_DEV_URL`) may be touched from this workstation, and only through
   the configured MCP servers or CLIs. Never Test, UAT or Production. Those are reached only through pipelines.
2. **Never write to Dataverse without explicit approval from the user in the current conversation.**
   This covers creating or changing tables, columns, plugin registrations, security roles, imports and data changes.
   Reading metadata and data is fine.
3. Never switch the active pac profile or environment (`pac auth select`, `pac env select`). `scripts/connect.ps1` owns that.
   Never pass `--environment`, `--environment-id` or another environment's URL to pac or other CLIs.
   Environment lists (for example `pac env list`) may show Production; never use those URLs.
   PAC is used only in the terminal. Don't configure or add the PAC MCP server (`pac copilot mcp`).
4. Never print, store or commit secrets, tokens, connection strings, tenant IDs or environment URLs.
   Refer to `$env:PP_DEV_URL` and so on, never to their values.

## Changes
- All changes go through a branch and a pull request. Never push to `main`.
- Keep commits small and focused. Explain *why* in the message.
- Solution changes made in Dev must come back as source: export, unpack and commit (see `.github/prompts/sync-from-dev.prompt.md`).

## Code
- Plugins: business logic in plain classes with no Dataverse types. The `IPlugin` class is a thin adapter.
  Deployed target is **net462**. The extra **net10.0** target exists only for tests.
- Every plugin change has unit tests: xUnit, with Moq for the Dataverse services. Run `dotnet test HelloWorld.slnx`.
- All NuGet versions are pinned, with lock files committed. Compiler and NuGet warnings, including NuGet vulnerability findings, are errors.
  Don't suppress them; fix the dependency.
- The `.snk` in the sample plugin is **SAMPLE ONLY**. Never use it to sign anything for production.

## Tools
- MCP servers are defined once in `.mcp.json`. Don't add other MCP config files.
  Don't widen the Azure DevOps `--domains core search` restriction.
- Before writing pipeline tasks, CLI commands or API calls, check current syntax with the Microsoft Learn MCP server.
- Keep tool approval manual. Don't ask the user to enable auto-approve.
- Write exports, downloads, screenshots and generated files to `/tmp/...`, never directly into the repository.
  Copy into the repository only what belongs in source control.

## Scratch solutions
Local, throwaway solution projects for experiments (docs/scratch-solutions.md, prompt `scratch-solution`).
- Create and remove them only with `scripts/New-ScratchSolution.ps1` and `scripts/Remove-ScratchSolution.ps1`.
  They live in `/tmp/pp-scratch/<Name>/`, never inside the repository.
- Build with `-p:SolutionPackageType=Both` and validate with `scripts/Test-SolutionPackage.ps1`. Neither touches Dataverse.
  Validation is offline. The build's NuGet restore may need nuget.org unless the packages are already cached.
- Anything that touches Dev (export, unpack of an export, creating or deleting the scratch solution there) follows
  the hard rules above: explicit approval, one command at a time. Never import or deploy a scratch package.
- Never copy scratch files into `src/solutions/`. Changes reach source control only through `sync-from-dev`.
