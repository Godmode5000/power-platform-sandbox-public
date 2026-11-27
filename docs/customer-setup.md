# Setting up your own project

The template comes with three things that are **samples only**: the dev container image, the publisher and the
plugin signing key. Replace all three before real work starts. Local build and test work without any of this; see
[getting-started.md](getting-started.md).

## 1. Create your repository

Create your repository from this template, or copy it. Keep it private if it will hold your organization's
solution source.

## 2. Provide a dev container image (environment-connected work only)

The image in `.devcontainer/devcontainer.json` is the template author's and isn't available to other users. To use
a codespace or a local dev container, build an image of your own. It must provide what this repository calls:

| Command | Used by |
|---|---|
| `dotnet` with the SDK version in [global.json](../global.json) | builds and tests |
| `pwsh` 7.4 or later | all scripts and script tests |
| `git` | the scratch scripts and tests |
| `pac` (Power Platform CLI) | `scripts/connect.ps1`, solution export and unpack |
| `az` with the `azure-devops` extension | `scripts/connect.ps1` |
| `dataverse` (Dataverse CLI) | the `dataverse` MCP server in `.mcp.json` |
| `mcp-server-azuredevops` | the `azure-devops` MCP server |
| `playwright-mcp` with Chromium | the `playwright` MCP server |

The devcontainer also expects a `vscode` user (`remoteUser`) and runs `ppstatus -VersionsOnly -Strict` on creation,
a version check that the template author's image provides. Replace that `postCreateCommand` with your own check, or
remove it. A failing `postCreateCommand` doesn't stop the codespace from opening; it shows in the creation log.

**Registry access.**

- **GitHub Container Registry:** in the package's settings, grant **Manage Codespaces access** to your repository.
- **Azure Container Registry or another private registry:** for Codespaces, add the Codespaces secrets
  `<NAME>_CONTAINER_REGISTRY_SERVER`, `<NAME>_CONTAINER_REGISTRY_USER` and `<NAME>_CONTAINER_REGISTRY_PASSWORD`
  (a pull-only token, scoped to your repository). For local dev containers, run `docker login <registry>` once.

## 3. Point the devcontainer at your image

In `.devcontainer/devcontainer.json`, replace the `image` line with your image, **pinned by tag and digest**:

```jsonc
"image": "<registry>/<image>:X.Y.Z@sha256:<digest>",
```

Get the digest from your build log, or with `docker buildx imagetools inspect <registry>/<image>:X.Y.Z`. Never use
`latest`. Then update the comments above the `image` line.

## 4. Replace the sample publisher and signing key

**Publisher.** `PPWorkstation` / `ppw` / `10000` is the template's sample. Choose your publisher (name, customization
prefix, option value prefix). Then either:

- recreate the solution: `pac solution init --publisher-name <Name> --publisher-prefix <prefix>` and set
  `CustomizationOptionValuePrefix` in `src/Other/Solution.xml`, or
- export your real solution from your Dev environment and unpack it.

Update the prefix in `AGENTS.md`, in the prompts and in the sample code (`ppw_` names), or delete the HelloWorld sample.

**Signing key.** Delete `HelloWorld.Plugins.SAMPLE-ONLY.snk` and generate your own key:

- with pac, run `pac plugin init` in an empty temporary folder and take its generated `.snk`, or
- on Windows, run `sn -k <Project>.Plugins.snk`.

Decide whether the key is committed to your private repository or provided by a pipeline from a secure store, and
update `AssemblyOriginatorKeyFile` and `.gitignore` to match. Never reuse the sample key: it's public.

## 5. Environment prerequisites

- Codespaces secrets for your repository: `PP_DEV_URL`, `PP_TENANT_ID`, `AZDO_ORG`. Their values never go into the
  repository. `PP_DEV_URL` **must be your Dev environment**. Nothing in the configuration can verify that it isn't
  Production, so have it checked by someone who knows your environments.
- Don't add Test, UAT or Production URLs as Codespaces secrets. Everything in the codespace environment is visible to
  agents and MCP servers.
- Your tenant admin turns on **Dataverse MCP** for the Dev environment and allows the Dataverse CLI client
  (app ID `0c412cc3-0dd6-449b-987f-05b053db9457`) with admin consent, following your organization's policies.
- Developer accounts need a suitable security role in Dev only.
- With **Copilot Business or Enterprise**, an organization or enterprise admin must enable the
  **"MCP servers in Copilot"** policy, and check any MCP allowlist or denylist. Otherwise the MCP servers in
  `.mcp.json` don't run.
- Developers trust the workspace when VS Code asks (Workspace Trust). MCP servers don't start in Restricted mode.

## 6. Remove sample references

Search for the sample names and replace them:

```bash
grep -rn -i "godmode5000\|PPWorkstation\|ppw_\|SAMPLE-ONLY" --exclude-dir=.git .
```

## 7. Set up CI

The CI workflow ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)) comes with the repository. It needs no
secrets and no environment, and it doesn't use the container image.

- **Adjust it to your solution.** The workflow names the sample: `HelloWorld.slnx`, `src/solutions/HelloWorld`,
  `HelloWorld.zip`, the artifact `HelloWorld-SAMPLE-packages-NOT-FOR-DEPLOYMENT` and the notes in
  `NOT-FOR-DEPLOYMENT.txt`. Rename them together with the solution.
- **Apply the repository settings by hand** ([README: Continuous integration](../README.md#continuous-integration)).
  A repository created from the template doesn't inherit them.
- **Don't add Dataverse URLs or credentials** as Actions secrets for this workflow. It doesn't need them.
- **Azure DevOps-only projects** get no CI from this workflow.
