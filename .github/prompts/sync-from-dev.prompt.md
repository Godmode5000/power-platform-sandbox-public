---
description: Export a solution from Dev and unpack it into source control
agent: agent
---

Bring changes made in the Dev environment back into source control, following [AGENTS.md](../../AGENTS.md).

1. Confirm the active pac profile points to Dev (`pac auth who`). If it doesn't, stop and ask the user
   to run `scripts/connect.ps1`. Don't switch profiles yourself.
2. Ask which solution to sync (default: the one in `src/solutions/`).
3. Create a branch named `sync/<solution>-<yyyyMMdd>`.
4. Export the **unmanaged** solution from Dev into a temporary folder outside the repository
   (for example `/tmp/sync`), with `pac solution export` in the terminal. PAC is deliberately not an MCP
   server in this workspace, so run the command in the terminal with the user's approval.
5. Unpack it over `src/solutions/<Name>/src` with `pac solution unpack --packagetype Unmanaged`.
   Keep the existing `.cdsproj`.
6. Review the diff with the user and point out unexpected components or changes outside the `ppw_` prefix.
7. Build both packages (`dotnet build src/solutions/<Name> -c Release -p:SolutionPackageType=Both`), validate them
   (`pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/<Name>/<Name>.cdsproj`) and run the tests.
   Without `SolutionPackageType=Both`, a Release build writes a managed package to `<Name>.zip` and the validation fails.
8. Commit and open a pull request. Never push to `main`. Delete the temporary export.
