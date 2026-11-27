# Security

## Reporting a vulnerability

Don't open a public issue for a security problem. Report it privately through GitHub: on the repository's
**Security** tab, choose **Report a vulnerability**.

Don't include real secrets, tokens, tenant IDs or environment URLs in a report. Describe where they appear instead.

## Scope

This template contains sample code, scripts and configuration. Its guards (the MCP configuration checks, the
`PP_DEV_URL` shape check, the scratch-solution checks) protect against mistakes and **aren't a security boundary**.
What limits access to an environment is the signed-in account's permissions and manual approval of every tool call
([docs/mcp.md](docs/mcp.md#what-actually-limits-the-agents)).

The plugin signing key `HelloWorld.Plugins.SAMPLE-ONLY.snk` is public on purpose. It isn't a vulnerability, and it
must never be used to sign anything for production.
