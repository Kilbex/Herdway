# Herdway

**Find the session that changed a file. See how much quota is left. Pick up the work in another agent.**

Herdway is a native macOS app for **Claude Code, Codex, Antigravity, Cursor, OpenCode and Copilot CLI**. It reads the records your tools already keep on your Mac. You can search across projects, review unfinished changes and diagnose setup problems without creating a Herdway account.

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT license](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 or later](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

English · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

[Download](#download) · [Build on your Mac](#build-on-your-mac) · [Try a handoff](#try-a-handoff) · [Explore the app](#explore-the-app) · [Privacy](#privacy-and-permissions) · [Command-line tools](#command-line-tools)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Herdway Overview showing recent coding sessions, remaining quota and a setup issue" width="100%">
</picture>

*Overview with synthetic data. In this example, Claude Code has 12% left in one window while Codex has 59% of its weekly quota remaining.*

## Try a handoff

Suppose Claude Code reaches a limit halfway through a fix. The next person or agent needs to know which files changed and which tests still need to run.

1. Open **Sessions** and select **Ended on a limit**. Pick the conversation and review its final reply, recorded edits and current Git status.
2. In **Projects → Memory & notes**, check **What the next agent gets…** for that folder. Enable Work Notes and connect the receiving agent if needed.
3. From the finished session, choose **Continue in Codex**. Review the proposed prompt, add the checks that remain and choose **Copy** or **Open in Terminal**.
4. The new session starts in the same folder when you choose Terminal. Ask the agent to verify the note against the working tree before editing.

Continue is available for supported sessions with an installed Claude Code, Codex or Antigravity client. To stay with the original conversation, use **Resume in Terminal** where available.

## Download

Download the universal macOS disk image (**Apple silicon & Intel**, **macOS 14.5 or later**) directly from [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest):

1. Download **`Herdway-2.3.0.dmg`** and **`SHA256SUMS.txt`** from the [latest release](https://github.com/Kilbex/Herdway/releases/latest), then verify the checksum if you like:

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Open the DMG and drag **Herdway** into **Applications**.
3. Eject the disk image and open **Herdway** from **Applications**.

**First launch (ad-hoc signed, not notarized by Apple):** A SHA-256 checksum verifies the downloaded bytes rather than Apple notarization. When macOS stops the app on first launch, click **Done**, open **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway** (on macOS 15 Sequoia and later, `Control-click → Open` no longer overrides Gatekeeper). Alternatively, clear the download quarantine flag in Terminal after installing:

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

Because an ad-hoc signature changes with each build, macOS may ask for Desktop, Documents and Downloads folder access again after an update; to keep folder grants across rebuilds, build and sign locally below. GitHub Release builds have no built-in update feed—use **Watch → Custom → Releases** for new versions.

## Build on your Mac

Herdway runs on **macOS 14.5 or later**. To build from source, use **Xcode 27.1**, Git and Python 3.11 or later available as `python3`. The Xcode project is checked in.

If the Swift compiler crashes while building the arm64 Release target in Xcode 26.6, switch to Xcode 27.1. Run `xcodebuild -version` to check which version your terminal uses.

From a directory where you want to keep the source, clone all four repositories **side by side**. Xcode resolves the three libraries by relative path.

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

This creates an ad-hoc signed app in the checkout. You can try it without installing anything in `/Applications`. The welcome screen explains local access before the first scan.

<details>
<summary>Install, sign or package your own build</summary>

- Run `tools/install.sh --restart` to build, install in `/Applications` and reopen Herdway. The installer can replace an existing copy.
- Run `tools/signing.sh` to inspect available identities. If you have a local development certificate, `tools/signing.sh pin` records your choice in the ignored `Config/Signing.local.xcconfig`. A stable identity helps macOS remember folder permissions across rebuilds.
- Run `python3 -B tools/memory_release.py check` to compare MemoPier with the [pinned inputs](Config/MemoPier.lock.json). If they differ, check out the recorded MemoPier revision before packaging.
- `tools/make_dmg.sh` creates a disk image under `dist/`. Local ad-hoc builds have no Apple notarization.

</details>

## Explore the app

Press **⌘K** to jump to a session, project, skill or command. Press **⌘?** to open the in-app guide.

| View | Shortcut | A useful first check |
| --- | --- | --- |
| Overview | `⌘1` | Open **Quotas** for reset times and freshness, or **Usage** for daily totals and API-rate estimates. |
| Doctor | `⌘2` | Find a missing executable, a slow hook or a skill an agent cannot see. Inspect the proposed change before applying it. |
| Projects | `⌘3` | Compare the startup context recorded by each agent with estimates for instructions, skills and MCP tools. |
| Sessions | `⌘4` | Type to filter by title or project. Press Return to search conversation text. Filter for **Edits uncommitted** to revisit unfinished work. |
| Live Runtime | `⌘5` | Find a running agent waiting for input or an MCP process left behind after its agent quit. |
| Inventory | `⌘6` | Trace a skill, rule, hook, plugin or MCP server to the file that configured it. |
| Agents | `⌘7` | Compare installed versions and configured settings with values recorded in sessions. |

<details>
<summary>See Sessions and Doctor with sample projects</summary>

**Sessions** brings together conversations across agents. The filters below separate limits, errors and outstanding file changes.

![Session history across six agents, with filters for errors, limits and uncommitted edits](docs/assets/sessions-dark.png)

**Doctor** points to specific setup problems. Here a missing server command and slow hooks both affect the same project.

![Doctor showing a skill budget warning, a missing MCP command and hook timings](docs/assets/doctor-light.png)

</details>

Coverage varies by agent and version. For example, Cursor desktop history supports conversation search but lacks quota readings and Terminal resume commands. Git reports the current state of a file, which may include changes made after the session. A partial read is labeled, and `≈` marks estimates.

## Privacy and permissions

- **On your Mac.** Herdway keeps its index, Work Notes, optional Project Memory and edit backups locally. It has no analytics telemetry. Review notes before sharing them with a coding agent that may send context to its provider.
- **File changes.** Supported configuration edits show a diff, save a local backup and check for intervening changes. Use **⌘Z** for supported edits or **Settings → Backups** to review saved versions. Git checks run without fetching remotes.
- **Active checks.** MCP tests can start configured processes or contact endpoints. Review untrusted project definitions before approving them. Antigravity usage refreshes can contact its provider through `agy`. Review automatic checks in **Settings → General → Scans**.

See [security and local access](SECURITY.md) for more detail. Use **⇧⌘P** for Privacy Mode and inspect every screenshot or diagnostic report before sharing it.

## Command-line tools

Each package also works independently of the app and includes an offline demo.

| Project | Try it after installation | Swift library |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` shows a decision and a handoff moving between three agents. | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` compares tool counts, startup times and estimated schema tokens. | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` previews a one-line quota display for your terminal. | `QuotaPierKit` |

## Planned integration with Vigla

Herdway will integrate an enhanced version of [Vigla](https://github.com/Kilbex/Vigla) in a future update. Vigla runs coding agents in parallel, each in its own Git worktree, and reviews their changes before merging.

## Localization

Herdway supports **English (`en`), Simplified Chinese (`zh-Hans`), Traditional Chinese (`zh-Hant`), Japanese (`ja`), Korean (`ko`), Spanish (`es`), French (`fr`), and German (`de`)**. By default Herdway follows macOS language preferences (or `HERDWAY_LANG`). You can switch languages anytime in **Settings → General → Workspace → Language**, which also synchronizes display labels from `MCPTareKit`, `QuotaPierKit`, and `MemoPierKit`. Translations live in standard Apple String Catalogs at [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) and [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings); validate them with `python3 tools/sync-l10n.py --check`.

## Contributing

Start with the [build and test guide](CONTRIBUTING.md). For a focused contribution, reproduce a missing agent record or a configuration edge case with synthetic files. Run the fixture suite without live agent or MCP checks.

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[Changelog](CHANGELOG.md) · [Report an issue](https://github.com/Kilbex/Herdway/issues) · [Security](SECURITY.md) · [MIT license](LICENSE) · [Third-party notices](NOTICE)
