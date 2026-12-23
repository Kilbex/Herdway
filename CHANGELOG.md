# Changelog

## 2.3.0 — 2026-12-23

- Open-source release under the MIT License under the `com.github.Kilbex` bundle namespace.
- Direct-download universal macOS disk image (`Herdway-2.3.0.dmg` and `SHA256SUMS.txt` on GitHub Releases for Apple silicon and Intel, macOS 14.5+), automated tag-driven release workflow, Apple Silicon packaging fix, and 8-language README download and first-launch guides.
- Multi-agent local workspace supporting Claude Code, Codex, Antigravity, Cursor, OpenCode, and Copilot CLI on macOS 14.5+.
- Integrated the companion Kilbex Swift packages: `MemoPier` (Work Notes and opt-in Project Memory), `MCPTare` (hardened MCP discovery and schema benchmarking), and `QuotaPier` (local quota readers, pace tracking, history, notifications, and multi-vendor API-rate pricing).
- Overview (**Now**, **Usage**, **Quotas**), Doctor with previewed atomic fixes and local Undo, Projects with activity/memory/context preflight views, Sessions with transcript search, thirteen-week activity calendar, per-request context timeline, file-edit tracking and read-only Git status, Live Runtime with host-app activation, Inventory, and Agents views.
- Menu bar quota ring and live-session notices with optional Open at login.
- Hardened MCP stderr/termination secret redaction across truncation boundaries, streaming Claude transcript scanning after large tool results, live 8-language switching across Command Palette and UI chrome, canonical path matching for symlinked Project Memory roots, Antigravity diagnostics/live-status accuracy, and expanded fixture and packaging regression tests.
- Ad-hoc and Developer ID packaging scripts (`tools/install.sh`, `tools/make_dmg.sh`, `tools/package_github_release.sh`) and full fixture test coverage.
