# Scratch solutions

A **scratch solution** is a throwaway, local Dataverse solution project for trying out structure, packaging
and validation without touching the project's real solution in `src/solutions/`. It's never a release and never
goes beyond Dev.

- It lives in `/tmp/pp-scratch/<Name>/`, **outside the repository**, so nothing in it can be committed by accident.
  A codespace rebuild clears `/tmp`. The root is owner-only (0700); see [Isolation and its limits](#isolation-and-its-limits).
- No sign-in, no pac, no Dataverse. Creating, validating and removing are fully offline. **Building** runs a NuGet
  restore, which needs network access to nuget.org unless the pinned packages are already in the local NuGet cache.
- Anything that touches Dev is **manual**, and each step needs your explicit approval in the conversation
  (`AGENTS.md`, rule 2). No script imports or deploys anything.

## Workflow

| # | Step | Command | Dataverse |
|---|---|---|---|
| 1 | Create | `pwsh scripts/New-ScratchSolution.ps1 -Name Demo` | No |
| 2 | Edit | Change files under `/tmp/pp-scratch/Demo/src/` | No |
| 3 | *Optional:* bring in components from Dev | See [Working with Dev](#working-with-dev-manual-approval-required) | **Yes**: manual, approved |
| 4 | Package | `(cd /tmp/pp-scratch/Demo && dotnet build . -c Release -p:SolutionPackageType=Both)` | No |
| 5 | Validate | `pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject /tmp/pp-scratch/Demo/ScratchDemo.cdsproj` | No |
| 6 | Keep what's useful | Make the real change through [new-table](../.github/prompts/new-table.prompt.md) or [sync-from-dev](../.github/prompts/sync-from-dev.prompt.md), on a branch with a pull request | As those prompts say |
| 7 | Clean up | `pwsh scripts/Remove-ScratchSolution.ps1 -Name Demo` (add `-WhatIf` to preview) | No |

Run the commands from the repository root. `New-ScratchSolution.ps1` also prints the exact commands for steps 4, 5 and 7.

Always build with `-p:SolutionPackageType=Both`. Without it, a Release build writes a **managed** package to
`<Name>.zip`, and `Test-SolutionPackage.ps1` fails on it. Build from inside the scratch folder, so that its copy of
`global.json` selects the repository's .NET SDK.

The restore is locked to the lock file and reads only the scratch folder's `nuget.config` (nuget.org, or the
repository's `nuget.config` if it has one). User-level NuGet settings, such as private feeds or their credentials,
don't apply to scratch builds.

**Never copy files from a scratch folder into `src/solutions/`.** Scratch content isn't reviewed source. Changes
reach the repository only as an export from Dev, unpacked by `sync-from-dev`.

## What `New-ScratchSolution.ps1` creates

```
/tmp/pp-scratch/Demo/
  ScratchDemo.cdsproj      the base solution's .cdsproj, new ProjectGuid, no enabled ProjectReference
  packages.lock.json       the base solution's lock file (same pinned packages)
  Directory.Build.props    imports the repository's: warnings are errors, NuGetAudit, lock files, locked restore;
                           RestoreConfigFile points NuGet at this folder's nuget.config only
  Directory.Build.targets  empty stopper  \
  Directory.Packages.props empty stopper   } MSBuild stops searching parent folders for these
  Directory.Build.rsp      empty stopper  /
  nuget.config             nuget.org only (<clear /> first), or a copy of the repository's nuget.config
  global.json              the repository's (same .NET SDK); also stops the SDK's upward search
  src/Other/Solution.xml   UniqueName ScratchDemo, version 0.0.0.1, publisher from the base solution, no components
  src/Other/Customizations.xml, Relationships.xml   empty
  .pp-scratch              marker for the removal script: name, base solution, creation time, commit
```

| Property | Value | Why |
|---|---|---|
| UniqueName | `Scratch<Name>` | Easy to recognise as scratch, in a package and in Dev |
| Display name | `SCRATCH <Name> - not for deployment` | Visible warning in the maker portal if it's ever imported |
| Version | `0.0.0.1` at creation. After a [Dev round-trip](#working-with-dev-manual-approval-required), whatever Dev has | Starts far below any release. Not checked by the package check, because Dev may change it |
| Publisher | The base solution's (default `HelloWorld`) | A project with its own publisher gets its own prefix automatically |
| Packages | The base solution's references and lock file | One set of pins, maintained by Dependabot. A drift fails the locked restore |

`-Name` takes letters and digits only, starting with a letter (at most 40). `-BaseSolution` picks another
solution under `src/solutions/`. The script refuses:

- a target folder that already exists (it never overwrites);
- a `-Root` that is relative, is itself a symbolic link, or is inside the repository (or contains it). Only the last
  path component is checked for being a link. Links earlier in the path are allowed: they are resolved, and the
  resolved path must be outside the repository too;
- on Linux and macOS, a `-Root` owned by another user, or whose parent is writable by others without the sticky bit;
- a missing base solution.

It builds the folder in a staging directory (`.staging-<Name>-<32 hex digits>` under the root) and renames it into
place. A run that **fails** or is stopped with **Ctrl+C** removes its staging folder. A run that is **killed**
(SIGKILL, SIGTERM, a closed terminal, a stopped codespace) can't, and leaves the staging folder behind. The marker is
written into the staging folder first (complete or not at all), so such a leftover can be recognised later; see
[Abandoned staging folders](#abandoned-staging-folders).

If the base solution links plugin projects (enabled `ProjectReference`), the scratch project drops them with
a warning: the scratch workflow builds no plugin assemblies.

What the package check reports for plugin assemblies:

- **`SKIP`**, as long as the package contains no `.dll`. That's the case for a fresh scratch solution, which starts
  with no components.
- **`FAIL`** if a [Dev round-trip](#working-with-dev-manual-approval-required) brings a plugin assembly in.
  `pac solution unpack` writes the assembly under `src/PluginAssemblies/`, SolutionPackager packs it, and
  `Test-SolutionPackage.ps1` then reports that the `.dll` "isn't built by an enabled ProjectReference". That is
  intended: the scratch project builds no plugin, so it can't vouch for a binary that came from Dev. Leave plugin
  assemblies out of the scratch solution in Dev. Plugin work goes through `src/plugins/` and
  [docs/plugins.md](plugins.md).

The package check also reports **`scratch identity`**, once per project, because the scratch folder holds a
`.pp-scratch` marker. It FAILs unless the marker's `uniqueName` equals both the UniqueName in `src/Other/Solution.xml`
and the `.cdsproj` name (`Scratch<Name>`, case-sensitive). That catches the wrong export unpacked into a scratch
folder: the package then matches its source, so the `manifest` check alone passes. It also FAILs if the marker is
a symbolic link, a directory, empty, over 64 KB, not valid JSON, not a JSON object (a top-level array is refused,
even one holding a valid marker) or not schema 1. The empty check only keeps the
script from blocking on a FIFO; it doesn't prove the marker is a regular file.

This is a guard against mistakes, **not a security boundary**: deleting or editing the marker turns the check off
or makes it pass. Projects without a marker, such as HelloWorld, don't get the row.

## Isolation and its limits

What protects a scratch build, and from what:

| Protection | Against | Not against |
|---|---|---|
| Root created **owner-only (0700)**. An existing root must be owned by you and is tightened to 0700 (with a warning). Its parent must not be writable by others unless it is sticky, as `/tmp` is | **Other users** on the machine reading, changing, planting files in or replacing the scratch root | Processes running **as you** (or as root): they can change or replace anything you can, including the scratch folder and the scripts |
| **Stopper files** and `RestoreConfigFile` | `Directory.Build.targets`, `Directory.Packages.props`, `Directory.Build.rsp` and `nuget.config` in **parent folders**, such as `/tmp` (writable by everyone), being pulled into the build | Changes **inside** the scratch folder itself. Only the root permissions keep other users out of it |
| **Locked restore** (lock file with content hashes) | A changed package version or package content | A package that was already malicious when the lock file was committed |

The stopper files alone don't protect the scratch folder against being modified or replaced. They only stop MSBuild
and NuGet from reading configuration from *above* it. The checks also run when the folder is created, not
continuously.

On Windows no permissions are changed. Some containers create new directories writable by others by default,
which is why the root's mode is set explicitly instead of relying on the umask.

## Cleanup

`Remove-ScratchSolution.ps1 -Name <Name>` deletes **one** folder, and only if all of the following are true:

- `-Root` (default `/tmp/pp-scratch`) is absolute, isn't itself a symbolic link (links earlier in the path are
  resolved, not refused) and is outside the repository, also after resolving links;
- on Linux and macOS, `-Root` is owned by you and isn't writable by group or others (it doesn't have to be exactly
  0700), and every directory that holds a component of the root path, from `/` down to the root's parent, for the
  path as given and as resolved, is owned by you or root and isn't writable by group or others unless it has the
  sticky bit (as `/tmp` has). A group-writable directory is refused even if you own it;
- `<Root>/<Name>` is a real directory directly under it, not a symbolic link;
- it holds a `.pp-scratch` marker that isn't a symbolic link, isn't empty and is at most 64 KB;
- the marker is a JSON object whose `schema` is the JSON integer `1` and whose `name` is a JSON string equal to
  `-Name` (case-sensitive). Values that only look right as text, such as `"schema": "1"`, `[1]` or `"name": ["Demo"]`,
  are refused.

The empty check runs before the marker is read, so a FIFO named `.pp-scratch` can't make the script hang. It doesn't
prove the marker is a regular file. Like the marker check in the package check, these checks guard against mistakes;
they are **not a security boundary**.

Symbolic links inside the folder are deleted as links. Their targets are never followed. `-WhatIf` and `-Confirm`
are supported; `-WhatIf` runs every check, so a refused root is refused, not just previewed.

**Checked again before the delete.** Confirming at the `-Confirm` prompt can take as long as you like, so every check
runs again right before anything is deleted. If the resolved root or folder changed (a different path, or a
different inode at the same path), or the marker no longer passes, the script stops with "changed after it was
checked" and deletes nothing.

What that does and doesn't cover:

| | Covered | Not covered |
|---|---|---|
| **Other users** | The permission checks stop them from swapping the root or any directory above it, which is what would point the delete at another folder | An ancestor owned by another (non-root) user is refused, but the tests can't create one without a second account |
| **Processes running as you, or as root** | The re-check catches a change made while you are being asked to confirm | A swap in the moment between the last check and the delete. That race is narrowed, **not eliminated**: .NET has no way to delete relative to an already-opened directory |
| **Windows** | Path, link and marker checks, and the re-check | No owner or permission checks, as in `New-ScratchSolution.ps1`. Not tested in CI (Linux only) |

The owner, mode and sticky bit come from PowerShell's `UnixStat` property (lstat data; links aren't followed), which
is why `Remove-ScratchSolution.ps1` needs PowerShell 7.4, like `New-ScratchSolution.ps1`. If it can't be read, the
script refuses. `New-ScratchSolution.ps1` checks only the root's parent, not every ancestor; that is a known gap.

It removes **local files only**. If you created `Scratch<Name>` in Dev, it's still there. Deleting it is a
Dataverse write that you do yourself in the maker portal.

### Abandoned staging folders

A killed `New-ScratchSolution.ps1` run leaves `<Root>/.staging-<Name>-<32 hex digits>` behind. Nothing removes it
automatically. A normal `Remove-ScratchSolution.ps1 -Name <Name>` leaves it alone and prints a one-line note. To
remove it, ask for it explicitly:

```bash
pwsh scripts/Remove-ScratchSolution.ps1 -Name <Name> -AbandonedStaging -WhatIf   # see what it would do
pwsh scripts/Remove-ScratchSolution.ps1 -Name <Name> -AbandonedStaging
```

It never touches `<Root>/<Name>` itself. After the same `-Root` checks as above, a candidate is removed only if
**all** of this holds; otherwise it is kept, reported, and the script ends with an error:

- its name is exactly `.staging-<Name>-` plus 32 lowercase hex digits, directly under `-Root` (not just a prefix match);
- it is a real directory, not a link or reparse point, that resolves to a folder directly under `-Root`, and on Linux
  and macOS is owned by you and not writable by group or others;
- every entry inside it, at any depth, is a regular file or folder (no links, reparse points, FIFOs or other special
  files), owned by you, and one of the files `New-ScratchSolution.ps1` writes. Nothing is read until that is known;
- its `.pp-scratch` marker passes the rules above, its `uniqueName` is `Scratch<Name>`, and **both** its `createdUtc`
  and the folder's last-write time are **at least 1 hour** old (fixed; `createdUtc` must not be in the future).

A missing, half-written (`.pp-scratch.tmp` only) or invalid marker never authorizes a delete: such a folder is
report-only. That includes leftovers from scaffold versions that wrote the marker last. Check one yourself and, if
it is yours, delete it by hand (for example `rm -r /tmp/pp-scratch/.staging-Demo-<hex>` after looking inside).

Everything is checked again after confirmation, right before the delete: the root as above, and the candidate's
whole tree (paths, types, inodes, sizes, times) must be unchanged. The same limits apply as for the scratch folder:
this narrows the same-user and root race, it doesn't eliminate it, and none of it is a security boundary.

## Common refusals

A refused (or, with `-AbandonedStaging`, kept) folder is never deleted or changed. The messages below are shortened; `…` stands for the path or value the
script prints.

| Message (excerpt) | Script | Meaning and what to do |
|---|---|---|
| `'…' already exists. Nothing was changed.` | New | Pick another `-Name`, or remove the old one first with `Remove-ScratchSolution.ps1 -Name <Name>` |
| `-Root '…' is inside (or contains) the repository.` | Both | Scratch solutions live outside the repository; use the default `/tmp/pp-scratch` |
| `-Root '…' is owned by '…', not by '…'.` | Both | Another user owns the root. Use another `-Root` |
| `Tightened -Root '…' from … to owner-only (0700).` | New | A warning, not a refusal: an existing root was open to others and is now 0700. Recreate older scratch folders in it if in doubt |
| `The parent of -Root ('…', …) is writable by others and not sticky` | New | Another user could replace the root. Use another `-Root`, such as the default |
| `-Root '…' (…) is writable by group or others` | Remove | Restrict the root (`chmod 700`) or use another `-Root` |
| `'…' (an ancestor of -Root, …) is writable by group or others and not sticky` | Remove | A directory above the root lets others swap the path. Use a root whose ancestors aren't writable by others, such as the default |
| `No scratch solution '…' in '…'.` | Remove | There's no such folder. If it adds `Note: … leftover staging folder(s)`, see [Abandoned staging folders](#abandoned-staging-folders) |
| `'…' has no .pp-scratch marker, so it wasn't created by New-ScratchSolution.ps1.` | Remove | Not a scratch folder this script created. Check it yourself; the script won't delete it |
| `'…' changed after it was checked: … Nothing was deleted.` | Remove | Something changed while you were asked to confirm. Check the folder, then run the command again |
| `Kept … staging folder(s) for '…' whose evidence didn't hold` | Remove `-AbandonedStaging` | Each kept folder is listed with its reason, for example `is younger than 1 hour`, `has no .pp-scratch marker` or `contains an unexpected file`. Wait for the hour to pass, or check the folder and delete it yourself if it's yours |

## Working with Dev (manual, approval required)

These steps are optional and never scripted. An agent may only propose them, one command at a time, and
waits for your explicit approval of each one. Every rule in [AGENTS.md](../AGENTS.md#environments-hard-rules) applies:
Dev only, never switch the pac profile, never pass `--environment`.

1. **Check the profile.** `pac auth who` must show Dev. If it doesn't, run `scripts/connect.ps1` yourself.
   Its output includes the user, URL and tenant; don't paste it into chats or commits.
2. **Create the scratch solution in Dev (you, in the maker portal).** Use the UniqueName `Scratch<Name>` and
   the **same publisher** as the scratch project. Add the components you want to try. This is a Dataverse
   write. Do it yourself, or approve it explicitly if an agent is to do it.
3. **Export (unmanaged) into the scratch folder:**
   ```bash
   pac solution export --name ScratchDemo --path /tmp/pp-scratch/Demo/export/ScratchDemo.zip
   ```
   This reads from Dev and writes a local zip. Never export into the repository, and never use `--overwrite`
   on a path inside it.
4. **Unpack over the scratch source:**
   ```bash
   pac solution unpack --zipfile /tmp/pp-scratch/Demo/export/ScratchDemo.zip --folder /tmp/pp-scratch/Demo/src --packagetype Unmanaged
   ```
   The version in `Solution.xml` then comes from Dev. The UniqueName must still be `Scratch<Name>`: if you
   exported the wrong solution, the package check's `scratch identity` row FAILs. Then package and validate
   as in steps 4 and 5.

**Not in this workflow:**

- **Import** into Dev, managed or unmanaged. Never import a managed scratch package: it would make its
  components managed in Dev.
- Any import into Test, UAT or Production. Those are reached only through pipelines.

If you need to import something into Dev anyway, it's a separate, explicitly approved step outside this workflow.

## Automation and approval

| Automated (no Dataverse; the build's restore may use nuget.org) | Needs your explicit approval |
|---|---|
| `New-ScratchSolution.ps1`, `dotnet build`, `Test-SolutionPackage.ps1`, `Remove-ScratchSolution.ps1` | Creating, changing or deleting anything in Dev |
| `tests/scripts/Test-ScratchSolution.Tests.ps1` (CI) | Each `pac solution export` and `unpack` command |
| | Never: import or deployment through this workflow |

The two scripts start no pac, az or dotnet process and contact no network. The tests check this with
stubs that fail the run if they're launched, and with a static check of the commands each script calls.

## Tests

```bash
pwsh tests/scripts/Test-ScratchSolution.Tests.ps1             # scaffold, real build, validator, removal
pwsh tests/scripts/Test-ScratchSolution.Tests.ps1 -SkipBuild  # without dotnet build
```

They work in a temporary folder (never `/tmp/pp-scratch` itself) and cover:

- the generated files and the scratch identity;
- every refusal case for both scripts;
- scratch root permissions: 0700, tightening an open root, refusing a foreign owner or an open, non-sticky parent;
- build configuration planted in the scratch root and its parent (`Directory.Build.targets`,
  `Directory.Packages.props`, `Directory.Build.rsp`, `nuget.config`) has no effect. A control case without the stoppers
  shows the planted files would otherwise apply;
- a real build, with both packages passing `Test-SolutionPackage.ps1`;
- the wrong export in a scratch folder: a real build whose `manifest` check passes but whose `scratch identity` FAILs
  (the marker edge cases are in `tests/scripts/Test-SolutionPackage.Tests.ps1`);
- a lock-file drift that fails the restore;
- interrupted scaffolds (SIGKILL leaves a staging folder with a complete marker; Ctrl+C leaves none), and every rule
  for `-AbandonedStaging`: removal of an eligible folder, the note on normal removal, `-WhatIf`, exact names, missing
  and malformed markers, age, unexpected entries, links, FIFOs, permissions, and swaps at the confirmation prompt;
- no dummy `PP_DEV_URL`, `PP_TENANT_ID` or `AZDO_ORG` value in any generated file or package entry;
- the repository's `git status` unchanged.

CI runs them in the `build` job.

## Out of scope

- Scripted Dataverse operations: create, import, publish or delete in Dev. Promotion stays in `sync-from-dev`.
- Managed import anywhere, deployment, pipelines and the Solution Checker (`pac solution check`).
- Plugin assemblies in scratch solutions, and multi-solution or Package Deployer packages.
- Bulk or automatic cleanup: no pruning of scratch folders by age and no removing several at once. Abandoned
  staging folders are removed only with the explicit `-AbandonedStaging` ([see above](#abandoned-staging-folders)).
