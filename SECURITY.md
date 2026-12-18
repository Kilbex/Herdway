# Security

Please report vulnerabilities privately using GitHub's [Security Advisories](https://github.com/Kilbex/Herdway/security/advisories/new) form (**Security -> Report a vulnerability**) or by emailing Maya Bennett <iarmy0102@gmail.com>. Do not post live credentials, tokens, private transcripts, session databases, or unredacted diagnostic reports in public issues.

Include affected versions or builds, installation method, minimal reproduction steps using synthetic data, the expected boundary, and the observed result. Review any diagnostic report or screenshot carefully before sharing it.

## Privacy and local boundaries

- **Local storage only.** Herdway keeps its session index, work notes, opt-in project memory, and edit backups locally on your Mac. There is no Herdway account and no analytics telemetry.
- **Previewed, reversible configuration edits.** Supported edits use each agent's official configuration switches, preview exact diffs before writing, create local backups, and refuse to write if the target file changed since preview.
- **Read-only Git checks.** Git status and history checks for changed files run read-only commands (`--no-optional-locks`, `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`) without fetching remotes or modifying working trees.
- **Active MCP checks.** MCPTare benchmarking can launch configured personal or trusted-project stdio servers, or contact chosen HTTP endpoints on demand. Bulk checks skip untrusted project definitions unless explicitly approved via **Review check…**. Configured servers may make their own network requests and use their own credentials.
- **Optional external checks.** Antigravity usage checks invoke the locally installed `agy` CLI (`--print /usage`). Release-feed update checks run only when a build has an explicit HTTPS feed configured and you choose **Check for Updates…** or opt into weekly checks.
- **Verification of downloads.** Verify published SHA-256 checksums before opening a release DMG. Ad-hoc signed builds are not notarized by Apple; a checksum verifies bytes rather than notarization.
