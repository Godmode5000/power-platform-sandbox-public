# Plugins: architecture, build and tests

## Architecture

```
src/plugins/HelloWorld.Plugins/
  GreetingBuilder.cs     business logic: no Dataverse types, tested directly
  GreetingPlugin.cs      IPlugin adapter: reads Target, calls the logic, writes the column
tests/plugins/HelloWorld.Plugins.Tests/
  GreetingBuilderTests   plain xUnit tests of the logic
  GreetingPluginTests    adapter tests with Moq mocks of IServiceProvider, IPluginExecutionContext, ITracingService
```

The plugin project has **two target frameworks**:

| Target | Purpose | Dataverse types from |
|---|---|---|
| `net462` | The assembly deployed to Dataverse | `Microsoft.CrmSdk.CoreAssemblies` |
| `net10.0` | **Tests only**, so they run on Linux (the workstation has no .NET Framework) | `Microsoft.PowerPlatform.Dataverse.Client` |

The same source compiles for both. Only the net462 assembly is ever packed into the solution:
the solution project's `ProjectReference` sets `AdditionalProperties="TargetFramework=net462"`.

Intended registration of the sample: table `ppw_helloworld`, message **Create**, stage **PreOperation**,
synchronous. The table doesn't exist yet. See "Linking the plugin" below.

> Note: `pac plugin init` (pac 2.16.1) now generates **net48** projects. This template targets
> **net462**, the framework Dataverse documents for plugins.

## Build and test

```bash
dotnet build HelloWorld.slnx -c Release
dotnet test  HelloWorld.slnx -c Release
dotnet build src/solutions/HelloWorld -c Release -p:SolutionPackageType=Both
pwsh scripts/Test-SolutionPackage.ps1 -SolutionProject src/solutions/HelloWorld/HelloWorld.cdsproj
```

CI ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)) runs the same commands on every pull request.
`SolutionPackageType=Both` builds `HelloWorld.zip` (unmanaged) and `HelloWorld_managed.zip`. Without it, a Release
build writes a managed package to `HelloWorld.zip`.

Everything here builds and runs on Linux. No .NET Framework or Windows machine is needed.

## Dependency policy

- **Every package version is pinned exactly**, and `packages.lock.json` files pin the transitive graph.
  CI builds with `ContinuousIntegrationBuild=true`, which turns on locked restore: a lock file that doesn't match
  the project fails the build (`NU1004`). After changing a version, run `dotnet restore` locally and commit the lock file.
- The .NET SDK is pinned in `global.json`. If you use a dev container image, keep its SDK version the same.
- `Directory.Build.props` treats **compiler and NuGet warnings as errors** and runs **NuGetAudit** on direct and transitive
  packages (`NuGetAuditMode=all`, level `low`). A new advisory fails the build. Fix the dependency;
  don't suppress the warning.
- **MSBuild engine warnings (MSBxxxx) are not escalated** (`MSBuildTreatWarningsAsErrors` is
  deliberately not set). Once the plugin is linked to the solution, the solution build
  reports `warning MSB3276` (assembly version conflicts among CrmSdk's dependencies in the net462 output).
  It doesn't affect packaging, because only the registered plugin assembly is packed, and it doesn't fail the build.

### Cryptography overrides (test target only)

`Microsoft.PowerPlatform.Dataverse.Client` 1.2.27 depends on `System.Security.Cryptography.Xml` 8.0.2
and `System.Security.Cryptography.Pkcs` 8.0.1, which have known high and moderate advisories
(NuGetAudit `NU1903` / `NU1902`). The net10.0 target pins the patched versions:

```xml
<PackageReference Include="System.Security.Cryptography.Pkcs" Version="10.0.15" />
<PackageReference Include="System.Security.Cryptography.Xml" Version="10.0.15" />
```

These packages are used only by the test build and never reach Dataverse. When a newer
Dataverse.Client depends on patched versions itself, remove the two lines and confirm NuGetAudit
stays clean (`dotnet list HelloWorld.slnx package --vulnerable --include-transitive`).

## Signing key: SAMPLE ONLY

`HelloWorld.Plugins.SAMPLE-ONLY.snk` is committed so the sample builds out of the box. It's public in
this repository, so **never use it for production assemblies**. Real projects generate
their own key (see [customer-setup.md](customer-setup.md#4-replace-the-sample-publisher-and-signing-key))
and keep it out of public repositories. `.gitignore` ignores every other `*.snk`.

## Linking the plugin to the solution (after registration in Dev)

SolutionPackager can pack a plugin assembly only when the solution already contains the plugin's
registration metadata (`src/PluginAssemblies/.../*.data.xml`), and that metadata comes from an **export from Dev**.
The order is:

1. **With explicit approval:** create the `ppw_helloworld` table (columns `ppw_name`, `ppw_greeting`)
   in Dev inside the `HelloWorld` solution, register `HelloWorld.Plugins.dll` (net462 build) and the
   step, and add both to the solution.
2. Export and unpack the solution into `src/solutions/HelloWorld/src` (`.github/prompts/sync-from-dev.prompt.md`).
3. Uncomment the `ProjectReference` in `src/solutions/HelloWorld/HelloWorld.cdsproj`. From then on,
   `dotnet build src/solutions/HelloWorld` replaces the exported DLL with the freshly built net462 assembly.
4. Rebuild with `-p:SolutionPackageType=Both` and run `scripts/Test-SolutionPackage.ps1`. Once the `ProjectReference`
   is enabled, its `plugin assemblies` check changes from `SKIP` to a real check: both zips must contain
   `HelloWorld.Plugins` under `PluginAssemblies/`, built for `.NETFramework,Version=v4.6.2` and strong-name signed, and
   no other DLL. `tests/scripts/Test-SolutionPackage.Tests.ps1` already covers that state with fixtures.

Until then, the solution project builds a solution with just the publisher, and the plugin and its
tests build independently. CI validates exactly that: the package structure and manifest, with the assembly check
reported as `SKIP` (not linked). It doesn't claim the plugin is in the package.
