---
description: Prepare a solution release (version bump, checks, release notes); no deployment
agent: agent
---

Prepare a release of the project's solution, following [AGENTS.md](../../AGENTS.md).
This prompt **doesn't deploy** anything. This repository has no deployment.

1. Make sure the working tree is clean and up to date with `main`, and create a branch `release/<version>`.
2. Propose the next version (`major.minor.build.revision`) based on the changes since the last release tag,
   and update `<Version>` in `src/solutions/<Name>/src/Other/Solution.xml` and the plugin `AssemblyVersion`
   or `FileVersion` if plugin code changed.
3. Build and test: `dotnet build HelloWorld.slnx -c Release`, `dotnet test HelloWorld.slnx -c Release`,
   `dotnet build src/solutions/<Name> -c Release -p:SolutionPackageType=Both`, then
   `pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/<Name>/<Name>.cdsproj`.
   Without `SolutionPackageType=Both`, a Release build writes a managed package to `<Name>.zip`.
4. Write release notes from the merged pull requests since the last release.
5. Open a pull request with the version bump and release notes. Never push to `main` and never create tags yourself.
