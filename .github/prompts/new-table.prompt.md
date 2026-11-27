---
description: Design a new Dataverse table in Dev and bring it back into source control
agent: agent
---

Design a new Dataverse table for this project, following [AGENTS.md](../../AGENTS.md).

1. Ask for the business purpose, the display name, the primary name column and the main columns
   (type, required, max length or choices). Ask about ownership (user/team or organization).
2. Propose a schema with the `ppw_` prefix (your own prefix in a real project): logical names,
   types and option values starting at the publisher's option value prefix. Check the existing tables
   in Dev first with the Dataverse MCP server (read only) to avoid clashes.
3. **Stop and wait for explicit approval** before creating anything in Dev.
4. After approval, create the table in Dev inside the project's solution, then follow
   [sync-from-dev](sync-from-dev.prompt.md) to export and unpack it into `src/solutions/`.
5. Summarise what changed and open a pull request. Never push to `main`.
