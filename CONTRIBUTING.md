# Contributing

How to make a change in this repository. New here? Get a local build working first with
[docs/getting-started.md](docs/getting-started.md). The rules for agents, and the environment rules for everyone,
are in [AGENTS.md](AGENTS.md).

## 1. Start a branch from an updated `main`

```bash
git switch main
git pull --ff-only
git switch -c <branch>
```

Never push to `main`. Every change goes through a branch and a pull request.

Branch names are a convention, not a rule: `feature/<topic>`, `fix/<topic>`, `docs/<topic>`, and
`sync/<solution>-<yyyyMMdd>` for bringing Dev changes back as source ([sync-from-dev](.github/prompts/sync-from-dev.prompt.md)).

## 2. Keep the change small

- One purpose per branch and pull request. Don't mix unrelated refactoring into a fix.
- Small, focused commits. The message says **why**, not only what.
- Stage files by name (`git add <file>`) and check `git status` before every commit. Don't stage, restore or
  overwrite changes you didn't make.
- Changes to `.mcp.json`, `.devcontainer/devcontainer.json`, `Directory.Build.props` or `global.json` affect every
  user. Explain them in the pull request and get explicit approval from a maintainer.

## 3. Tests are required for behaviour changes

Every change to code behaviour (plugins, scripts, CI) comes with a test:

1. Write the test that shows the problem or the new behaviour.
2. Run it before your fix and check that it **fails for the right reason**.
3. Make the change, and show the same test passes.
4. Run the full check list below.

Plugin tests use xUnit, with Moq for the Dataverse services ([docs/plugins.md](docs/plugins.md)). Script tests live
in `tests/scripts/` and run offline.

**Documentation-only changes:** check that every relative link resolves, run the commands you document, and check
each statement against the scripts, tests or CI. Don't describe features that don't exist.

## 4. Run the CI checks locally

Run the same commands CI runs, from the repository root ([README: Build and test](README.md#build-and-test)):

```bash
export ContinuousIntegrationBuild=true   # locked restore, as in CI
dotnet restore HelloWorld.slnx
dotnet build HelloWorld.slnx -c Release --no-restore
dotnet test  HelloWorld.slnx -c Release --no-build
dotnet build src/solutions/HelloWorld -c Release -p:SolutionPackageType=Both
pwsh tests/scripts/Test-SolutionPackage.Tests.ps1
pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/HelloWorld/HelloWorld.cdsproj
pwsh tests/scripts/Test-ScratchSolution.Tests.ps1
pwsh tests/scripts/Test-McpServers.Tests.ps1 -IncludeRuntime
git status --porcelain                   # must list only the files you meant to change
```

Every command must exit with code 0. None of them signs in or contacts an environment.

## 5. Never commit secrets or local configuration

- No secrets, tokens, connection strings, tenant IDs or environment URLs, in code, docs, tests, commit messages or
  pull request descriptions. Use placeholders such as `https://contoso.crm4.dynamics.com`.
- No local configuration: `.env` files, `.claude/settings.local.json`, keys and certificates. `.gitignore` blocks
  the common ones, but check `git status` anyway.
- No exports, downloads, screenshots or build output. Write them to `/tmp`.

If you committed a secret by mistake, don't just delete it in a new commit: revoke or rotate it first, then tell a
maintainer (see [SECURITY.md](SECURITY.md)).

## 6. Open the pull request

The pull request template asks for:

- **Scope:** what changed, why, and which files.
- **Tests:** the commands you ran and their results, including any `SKIP` and why. For a fix, the new test's result
  before the fix.
- **Limitations:** what the change doesn't do or doesn't cover.
- **Safety:** whether any environment operation was performed (normally none), and confirmation that no secrets or
  environment values are included.

## 7. CI and review

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every pull request to `main`. The required check is
**`ci-ok`**: it passes only when every CI job passed. A pull request is merged only after review and approval.
After a merge, update `main` locally (`git switch main`, `git pull --ff-only`) before starting the next change.
