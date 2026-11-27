---
description: Create, package, validate and clean up a local scratch solution (local only; Dev steps only with approval)
agent: agent
---

Work with a local scratch solution, following [AGENTS.md](../../AGENTS.md) and
[docs/scratch-solutions.md](../../docs/scratch-solutions.md).

1. Ask for a short name (letters and digits, starting with a letter) and what the user wants to try.
2. Create it: `pwsh scripts/New-ScratchSolution.ps1 -Name <Name>`. It lands in `/tmp/pp-scratch/<Name>/`,
   outside the repository. Never create scratch folders inside the repository.
3. Make the requested changes under `/tmp/pp-scratch/<Name>/src/` only.
4. Package from inside the scratch folder: `dotnet build . -c Release -p:SolutionPackageType=Both`.
5. Validate: `pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject /tmp/pp-scratch/<Name>/Scratch<Name>.cdsproj`,
   and summarise the result.
6. **Stop before anything that touches Dev.** Exporting from Dev, unpacking an export, or creating, changing or
   deleting the scratch solution in Dev each need the user's explicit approval in this conversation. Propose one
   command at a time, as in the doc's "Working with Dev" section. Never import, never deploy.
7. Don't copy scratch files into `src/solutions/`. If the user wants to keep a change, make it through
   [new-table](new-table.prompt.md) or [sync-from-dev](sync-from-dev.prompt.md) on a branch with a pull request.
8. When the user is done, remove it: `pwsh scripts/Remove-ScratchSolution.ps1 -Name <Name>`. Remind them that
   a scratch solution created in Dev isn't removed by this; they delete it there themselves. If it reports
   leftover staging folders from an interrupted run, offer `-AbandonedStaging -WhatIf` first, then
   `-AbandonedStaging`; folders it keeps are for the user to check and delete by hand.
