---
description: Add a Dataverse plugin with testable logic and unit tests
agent: agent
---

Add a new plugin to this project, following [AGENTS.md](../../AGENTS.md) and the pattern of
`src/plugins/HelloWorld.Plugins` (see [docs/plugins.md](../../docs/plugins.md)).

1. Ask for the table, message (Create/Update/…), stage (PreValidation/PreOperation/PostOperation),
   sync or async, and the business rule.
2. Put the business rule in a plain class with **no Dataverse types**, and add xUnit tests for it.
3. Add a thin `IPlugin` adapter that reads the context, calls the logic and writes the result.
   Test it with Moq mocks of `IServiceProvider`, `IPluginExecutionContext` and `ITracingService`.
4. Build and test inside the workstation: `dotnet build HelloWorld.slnx -c Release` and
   `dotnet test HelloWorld.slnx -c Release`. Compiler and NuGet warnings fail the build; don't leave MSBuild warnings either. Don't add NuGet packages
   without pinning the version and checking that NuGetAudit stays clean.
5. Write down the intended step registration (table, message, stage, filtering attributes) in the PR description.
   **Registering it in Dev requires explicit approval from the user.**
6. Open a pull request. Never push to `main`.
