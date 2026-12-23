import SwiftUI

// MARK: - The guide
//
// The Help menu's only item was "Herdway Build Brief", which opened `BUILD_BRIEF.md` bundled into the app: the
// team's product brief of 2026-09-14 — the promise, "priorities after this update", which usability and
// willingness-to-pay questions were still unmeasured, and pointers to `docs/PRIORITIES-6.md` and two other files
// that exist only in the repository. It was the one document a person who downloaded the DMG could reach from the
// app, and it was written for the people building Herdway. This is the guide that replaces it: what each screen
// is for, where the numbers come from, how a change is made and taken back, what Herdway reads, writes and runs,
// and — the one part of the brief that was for users — what it cannot do. It is in the app rather than in a
// Markdown file because a Mac with no Markdown viewer opened that file in whatever claimed `.md`, often Xcode.

/// One topic of the guide.
struct HelpTopic: Identifiable, Hashable, Sendable {
    enum ID: String, CaseIterable, Sendable {
        case start, places, numbers, changes, limits, privacy, folders, shortcuts, menuBar, problems, updating
    }

    struct KeyRow: Hashable, Sendable {
        let keys: String
        let action: String
    }

    enum Block: Hashable, Sendable {
        /// Markdown, rendered inline: `code`, **bold** and links.
        case paragraph(String)
        case bullets([String])
        case keys([KeyRow])
    }

    let id: ID
    let title: String
    let symbol: String
    let blocks: [Block]
}

enum HelpGuide {
    /// Every topic, in the order the sidebar lists them.
    static func topics(adHoc: Bool? = !CodeIdentity.current.survivesRebuild) -> [HelpTopic] {
        // The Finder menu has an ⌥ alternate only from macOS 15 (`FinderMenuItems.reveal`); before that the same action
        // is a second, always visible item, and "hold ⌥" described something the menu there never does.
        let openFolderInstead: String
        if #available(macOS 15, *) { openFolderInstead = "Hold ⌥ in the menu to open the folder instead" }
        else { openFolderInstead = "Choose Open in Finder in the menu to open the folder instead" }
        // macOS keeps the settings under the bundle identifier, which project.yml sets; this copy knows its own.
        let settingsFile = Bundle.main.bundleIdentifier.map { "`~/Library/Preferences/\($0).plist`" } ?? "`~/Library/Preferences`"
        let signatureAdvice: [HelpTopic.Block] = adHoc.map { adHoc in
            [.paragraph(adHoc
                ? "This copy of Herdway is not signed with a certificate, so to macOS each new version is a new app: it asks about the folders once more after an update."
                : "This copy is signed with a certificate, so macOS keeps your answers for later versions signed the same way.")]
        } ?? []
        return [
            HelpTopic(id: .start, title: HerdwayL10n.string("What Herdway is for"), symbol: "sparkles", blocks: [
                .paragraph("Herdway brings together the local records that Claude Code, Codex, Cursor, Antigravity, OpenCode and Copilot CLI keep on your Mac. Use it to return to a conversation, compare usage across agents or find out what an agent loads before your first prompt."),
                .paragraph("Start in **Overview**. Choose **Now**, **Usage** or **Quotas** in the toolbar."),
                .bullets([
                    "**Now** shows live and recent conversations alongside your remaining quota and a suggested fix when Doctor finds one. Choose an agent’s monogram above the live sessions to open its details. To return to a project, choose it under **Recent projects** in the sidebar.",
                    "**Usage** shows startup context and session counts. Compare daily token use and estimated costs at API rates across agents. Choose a day in **Your week** to see the sessions behind the totals.",
                    "**Quotas** shows each limit, its reset time and a chart of readings over time. Choose **All windows** on **Now** or **Quota details** in the menu bar to open it directly.",
                ]),
                .paragraph("Press **⌘K** anywhere to search projects, sessions, skills and settings. Choose **Projects**, **Sessions**, **Capabilities** or **Actions** to narrow your search, or **Everything** to search all four. Use **↑** and **↓** or a row’s eye button to preview a result. A conversation preview includes its project and the opening words of its first prompt when available. Click a result or press **Return** to open it."),
                .paragraph("**Help ▸ Quick Start** brings back the guide on **Overview ▸ Now**. For details about QuotaPier, MemoPier and MCPTare, open **Settings ▸ Suite**."),
                .paragraph("Before you apply a Doctor fix, Herdway shows you what will change. You can undo a file edit from the Doctor card or restore a backup in **Settings ▸ Backups**."),
            ]),
            HelpTopic(id: .places, title: HerdwayL10n.string("The seven places"), symbol: "sidebar.left", blocks: [
                .bullets([
                    "**Overview** — On **Now**, the dial shows how much quota remains. The small line marks how much you’d have left at an even pace. Open **Quotas** for the timeline of readings in each window, or **Usage** for daily totals by agent.",
                    "**Doctor** — Start with up to three suggestions in **Next up**. The badge counts high-priority issues that still need you. Lower-priority issues appear under *When you have time*. *For awareness* explains limits. Choose **Mark reviewed** to set an issue aside without changing any files. It returns if it becomes more serious or goes away and comes back. Use **Restore** under **Reviewed** to bring it back yourself.",
                    "**Projects** — Choose a folder, then open **Activity** to see recent sessions, changes by agent and, when available, where the last Claude Code session spent its time. Choose **All sessions** to search that project’s indexed history.",
                    "In **Memory & notes**, expand **Work notes for this folder** and choose **What the next agent gets…** to preview the handoff. Manage work notes across projects in **Settings ▸ General ▸ Work notes**. You can also enable shared project memory for a folder. Connecting agents is a separate step. Disabling memory keeps saved entries and leaves any context already sent to a session in place.",
                    "In **Agent setup**, check the project’s configuration and what each agent loads before the first prompt. Hatched areas show estimates. The solid line marks the median context measured at the first request. Dots show measured context that Herdway couldn’t match to a listed item. Point to part of the bar to highlight its rows. Click it or use the arrow keys and Return to filter the rows, then select a row to open it in **Inventory**.",
                    "To reveal the project in Finder, right-click it or press **⌥⌘R**. \(openFolderInstead). You can also open each folder in the path under the project name. If a folder has disappeared since the scan, Herdway opens its nearest existing parent.",
                    "**Sessions** — every indexed session with tokens, context at start and end, cost and effort. Seven columns show at first — title, project, agent, start, duration, tokens and cost; right-click a column header, or use **Columns**, to show the others (how the session ended, files changed, turns, output, context, effort). The **Any day** filter opens thirteen weeks of days, shaded by the tokens your agents measured: click a day, or move with the arrow keys and press Return, to list only that day's sessions, and the day's chip takes you back to every day. A patterned day had sessions whose agent records no token counters; a dashed day is one Herdway has not indexed. Select a session to see its context grow request by request. **Resume in Terminal**, beside the timeline and matching passages, opens the session’s recorded command in its recorded folder. A running session offers its host app instead. A missing or guessed folder keeps **Copy resume command**, with an explanation. Copy is also in Resume options and the right-click menu. “Opened in Terminal” confirms the handoff; the agent confirms whether the conversation resumed. Right-click a session, or press ⌥⌘R, to reveal its transcript in Finder — for Cursor, OpenCode and Copilot CLI, the database that holds the session. Every Reveal names its path before you choose it, and Copy Path (⌥⌘C) copies that path whole. **Search conversations:** type words in the field above the table, then press Return or choose Search conversations. Typing alone filters titles, projects and first prompts. Use **All conversations** to find and select one project, or the conversations with none; Clear scope widens the search again. Herdway reads the transcripts of the sessions listed, including Cursor's local desktop conversation records, and shows the ones where the words were said, newest first, with the passages under the table. It searches what you typed and what the agent replied; tick *Include tool calls and output* for the tools and for what one Codex agent sent another. Thinking, system prompts and injected context — such as the open tabs an editor lists above your request — are never searched, nothing is indexed or copied, and the ⓘ on the strip lists anything that was not read.",
                    "**Live Runtime** — agents running now, each **Working**, **Waiting for you** (and for what) or **Ready**, with how long — as the agent itself recorded it — and a button that brings the app it runs in to the front; under a Claude Code session that is ready or waiting, Claude Code's own recap of what happened while you were away, labelled as its words; then their MCP server processes, and MCP servers whose agent has gone (which you can quit).",
                    "**Inventory** — Skills, Sub-Agents, MCP Servers (**MCPTare** calibration and inline Schema Tare bars), Rules & Commands, Hooks and Plugins across every agent, with what each costs in context and how often it is used. Select a row to open it in the inspector beside the table. In MCP Servers and Rules & Commands, right-click a column header (or use **Columns**) to show additional columns.",
                    "**Agents** — installed versions, the version Herdway's readers were checked on, disk use, and *Switches*: each setting as your file configures it beside what the sessions actually ran with.",
                ]),
            ]),
            HelpTopic(id: .numbers, title: HerdwayL10n.string("Where numbers come from"), symbol: "number", blocks: [
                .paragraph("**Load session details.** The background scan may read only the end of an older or large Codex session. Select it in **Sessions** and choose **Load session details** above the conversation to read that saved local history, with progress and **Cancel**. **View details** opens its recorded ending, file changes and commands. Resume stays available while it reads. Missing, changed or unsupported records keep an explanation; **Try again** retries a failed or cancelled read. Git's answers have their own check time."),
                .bullets([
                    "**Measured** numbers come from the agents' own records: token counts in Claude Code transcripts and Codex rollouts, the session metrics Claude Code writes to `~/.claude.json`, OpenCode's and Copilot's session databases.",
                    "**Cursor desktop history** comes from `~/Library/Application Support/Cursor/User/globalStorage` and `workspaceStorage`. Herdway lists local composer conversations and searches their prompts and replies. Token counts, cost, per-request context, quota and a Terminal resume command are unavailable for these conversations; Cursor CLI and cloud-only history are not covered.",
                    "**Estimated** numbers, marked ≈, come from Herdway's tokenizer and are within about ±15% on English and JSON.",
                    "**API-rate cost** is what the tokens would cost at the vendors' public API prices. It is not your bill: a subscription is priced differently, and models the vendor does not sell show *n/a*.",
                    "**Quota** shows how old each reading is. Herdway reads local Claude Code and Codex caches during scans. For Antigravity, **Check usage** or **Refresh usage** in the menu bar asks `agy` to contact the provider for account limits. Automatic checks can run when you open Overview or the menu bar, finish an Antigravity turn, or reach a Claude Code or Codex limit. To stop automatic checks, turn off **Refresh Antigravity quota on agent activity** in **Settings ▸ General ▸ Scans**. After a reset, the balance stays blank until another reading arrives.",
                    "**Even pace** assumes you use the same amount of quota every hour, including overnight. If the dial on **Now** shows 40% left and the small line marks 50%, you’ve used 10 percentage points more than an even pace. The dashed diagonal on the timeline in **Quotas** shows that same reference across the window. Herdway doesn’t predict when you’ll run out. Readings older than 30 minutes show their age without a pace comparison.",
                    "**Live states** are the agents' own records. Claude Code writes *busy*, *waiting* (with what for) or *idle* beside each running session, with the time; Codex writes the start and the end of every turn into the thread's file. Herdway reads those and infers nothing from silence: an agent that records no such state is *Running*. A turn you stopped, or one the agent recorded an error for, says so instead of looking finished. Codex does not record approval prompts, so a Codex thread waiting on one reads *Working*.",
                    "**Windows are per agent.** Claude Code deletes transcripts after 30 days unless `cleanupPeriodDays` says otherwise, while Codex keeps them, so totals that add agents together use the window both still have, and say which.",
                    "**Why it stopped, what it asked and what it ran** are the agents' own records, read as Claude Code 2.1.294 and Codex 0.160–0.162 write them: Claude Code's API-error and *[Request interrupted by user]* records, the decision it writes beside each tool result from 2.1.294 (who allowed or refused the call), the commands its Bash calls carried, and its compaction and cost records; Codex's turn errors and aborts, the commands it ran or declined (from 0.149) and its compactions. A usage limit counts once per window reset, however many sessions and spawned runs hit it. Herdway keeps kinds, counts and line numbers — never a command line or a sentence — and reads the words back from the transcript when you open a session. A Codex thread read from its tail (older than 14 days, or over 60 MB) says *not read* for these, and Cursor, Antigravity, OpenCode and Copilot CLI are not read for them.",
                    "**What it changed** is the agents' own record of their edit tools. Beside each Edit and Write result Claude Code writes the file, whether it was created, the patch it applied and its own notes — you edited the proposed change before accepting it; the file had changed on disk since it was read — as builds 2.1.257 to 2.1.294 write them. Codex writes a `FileChange` item for every patch it applies, declines or fails, file by file (read in codex-rs 0.160.1). Herdway keeps counts, places and line numbers — never a patch or a file's content — and reads a change back from the transcript when you press *Show in conversation*. The lines are the patches' own; a created file's lines are counted apart. Claude Code's own session count adds them in — the runs it spawned included, and with one more line for each created file by its own way of counting. A command that wrote a file through a shell is not in the list. Cursor's come from each message's tool record in its local store — the tool, the file, whether the call completed and, where the record has them, the lines of its diff; its current edit tool records no line count, so those files read *lines not recorded*. Antigravity's come from each step of a conversation's database — the edit tool's call, the step's own status and the result it recorded: whether the file was created, and the lines its diff inserted and deleted. Neither has a transcript line to open, so their rows have no *Show in conversation*. A Codex thread read from its end, a conversation Antigravity stores encrypted and a Cursor conversation whose messages could not all be read say *not read*; OpenCode and Copilot CLI are not read for it.",
                    "**What git says now** comes from three read-only commands in the checkout each changed file is in — `git status`, `git ls-files` and `git log` — with the time they were asked: *modified, uncommitted*, *deleted, uncommitted*, *untracked*, *committed since* (unchanged in the tree, and a commit on the branch checked out now touches it at or after the edit), *clean, nothing committed since the edit* (reverted, restored, or committed on another branch — git does not say which), *ignored by git*, *file gone*, *folder gone*. It is the tree as it is now, shared by every session and by you: git cannot say whose change a file is, and Herdway does not. A changed file outside its session's project, in a place macOS asks about before an app may read it — another volume, a cloud-storage folder — is not looked for; nor is one on a disk that is not connected, or one whose checkout is your whole home folder. A scan asks about sessions of the last 30 days and keeps an answer for five minutes; **Check again** in a session's details asks afresh, and opening an older session asks about its files then.",
                    "**A handoff note** is quotation: the session's first and last prompts, the agent's last reply and Claude Code's recap, read from the end of the transcript when you ask for the note; the files it changed with git's word on each; the kinds of command worth a look; the resume line. Nothing in it is generated, each cut is marked, it stays under 4,000 characters, and it goes to the pasteboard and nowhere else.",
                    "**Room elsewhere.** When Claude Code or Codex ends a turn on a limit, the line about the other agent — *Codex: 71% of its Weekly window left, as it reported at 10:02 AM (18m ago).* — is that agent's own cached quota window, the one its quota card leads with, with the age of the reading: older than 30 minutes it reads *at its last reading, 2h ago*, and a window past its own reset prints no percentage. With automatic checks enabled, a Claude Code or Codex limit can also refresh the Antigravity reading through agy.",
                    "**Fast mode and service tier.** Claude Code writes `speed`, `service_tier` and `inference_geo` in each request's usage; Herdway counts them per request. A fast request is priced at the fast-mode rate Anthropic lists for its model (Opus 5.5, Opus 5 and Opus 4.8 on 2026-10-12), a batch request at half, a US-only request at 1.1 times, and a Priority Tier request at the standard rate, since no per-token price is listed for it. A fast request on any other model makes the session's estimate *n/a*, with the count; a session whose requests named no speed reads *not recorded*.",
                    "**The agents' own counts** are labelled as theirs: lines Claude Code changed, its web searches, and the time its retries took, which its cost record keeps apart from the API time itself. A compaction's length is Claude Code's own `durationMs`; Codex records none. A Codex compaction request's tokens, which Codex leaves out of its running total when the compaction ran on the server, are added to the thread as their own part.",
                ]),
            ]),
            HelpTopic(id: .changes, title: HerdwayL10n.string("Changes and Undo"), symbol: "arrow.uturn.backward", blocks: [
                .paragraph("Every button that changes something — a Doctor fix, Enable or Disable in Inventory, Move to Trash, Quit — first opens a sheet that shows what would happen: the file and the exact lines, the items and their sizes, or the processes. Return applies exactly what is shown. If the file changed after the preview, nothing is written and the sheet shows the new preview."),
                .bullets([
                    "Herdway uses each agent's own switches — `skillOverrides`, `disabledMcpjsonServers`, `enabled = false` — and never renames or moves an agent's files.",
                    "Before an edit, Herdway backs the file up to `~/Library/Application Support/Herdway/Backups`. **Undo** on the Doctor card or on the notification restores it, and so do **Edit ▸ Undo** and **⌘Z** for the most recent change; **Settings ▸ Backups** lists every change with Restore.",
                    "Claude Code deletes transcripts once they are 30 days old unless `cleanupPeriodDays` says otherwise. The Doctor offers to keep them 90 days or a year, previewed like any other change; a transcript already deleted cannot come back.",
                    "A file moved to the Trash comes back from the Trash in Finder. A stopped process cannot be undone; your agent starts the servers it needs next session.",
                    "Reveal, Open and Copy change nothing, so they act at once.",
                ]),
            ]),
            HelpTopic(id: .limits, title: HerdwayL10n.string("What Herdway cannot do"), symbol: "info.circle", blocks:
                HerdwayLimits.all.map { .paragraph("**\($0.title).** \($0.text)") }),
            HelpTopic(id: .privacy, title: HerdwayL10n.string("Reads, writes and runs"), symbol: "lock.shield", blocks: [
                .paragraph("**Reads** the folders your agents keep (`~/.claude`, `~/.claude.json`, `~/.codex`, `~/.cursor`, Cursor's `~/Library/Application Support/Cursor/User`, Antigravity's `~/.gemini/config`, `~/.gemini/GEMINI.md` and `~/.gemini/antigravity*`, `~/.config/opencode`, `~/.local/share/opencode`, `~/.copilot`, `~/.agents`) and, in the projects those agents have opened, their instruction files, skills, settings and MCP configuration. From `~/.codex/auth.json` it reads only the sign-in mode, which decides how Codex loads plugins; the credentials in that file are never decoded."),
                .paragraph("**Writes** only the files a change you applied names, and its own data in `~/Library/Application Support/Herdway`: the session index, the backups, and the list of changes it made."),
                .bullets([
                    "**Runs** each agent's `--version` once per installed binary — with a throwaway home folder of Herdway's own, so a CLI that creates its folder on first run does not create one in yours — your login shell once to learn the PATH your terminal has, `ps` to list running processes, `git status` in a skill's folder when you verify that skill, and — after each scan, unless **Settings ▸ General ▸ Scans ▸ Check git for files agents changed** is off — `git status`, `git ls-files` and `git log`, read-only, in the checkouts where your agents changed files. Git is never written to: no add, commit, stash or checkout, no refreshed index, and no fetch — in a partial clone that is missing what a question needs, the file reads *not checked*. The checkout's file-system monitor is not started; a clean filter your git configuration names for a file (Git LFS, for one) runs as it does for your own `git status`, because that is how git tells whether the file is modified. On a first launch the login shell waits until you have read this welcome, because your own shell start-up files can make macOS ask about a folder.",
                    "**MCPTare checks** can start personal stdio servers and enabled stdio servers in folders trusted by Claude Code or Codex. Turn automatic checks on or off in **Settings ▸ MCPTare**. To check a server skipped by a bulk check, select it in **Inventory ▸ MCP Servers** and choose **Review check…**. Verify the program or destination and any variables before choosing **Allow Once**.",
                    "**Network** — Herdway sends no session data with these checks. MCPTare contacts an HTTP MCP server only when you press Weigh or Check. A stdio server can use the network just as it does when your agent starts it. Antigravity quota checks use `agy` to contact the provider. Herdway checks its release feed only when you choose **Check for Updates…** or opt into weekly checks.",
                ]),
            ]),
            HelpTopic(id: .folders, title: HerdwayL10n.string("Folder access"), symbol: "folder.badge.questionmark", blocks: [
                .paragraph("macOS guards Desktop, Documents and Downloads and asks you before any app reads them. Herdway asks only for the ones your agents' projects are in, so a folder you keep no projects in is never asked about."),
                .paragraph("If you answered Don't Allow, macOS does not ask again. Open **System Settings ▸ Privacy & Security ▸ Files & Folders**, turn Herdway on for the folder, and reopen Herdway. **Settings ▸ Diagnostics** shows what macOS answered for each folder."),
            ] + signatureAdvice),
            HelpTopic(id: .shortcuts, title: HerdwayL10n.string("Keyboard"), symbol: "keyboard", blocks: [
                .keys(shortcutRows),
            ]),
            HelpTopic(id: .menuBar, title: HerdwayL10n.string("Menu bar, notices and login"), symbol: "menubar.rectangle", blocks: [
                .paragraph("The menu bar ring shows how much is left in the quota window shown on **Overview ▸ Now**. Herdway considers readings whose reset time hasn’t passed. It gives priority to recent readings, then to windows marked active, then to the one with the most spent. The title shows the percentage left and the time until reset, such as `68% · 5d`. The ring turns amber when quota runs low and red when it’s nearly gone. After 30 minutes, or if the time of the reading is unknown, the title says `cached` and the ring stops showing a balance."),
                .paragraph("Rest the pointer on the ring to see cached windows. Click it to compare their balances, reset times and reading ages. The tick on each bar marks an even pace when that comparison is available. Older readings show the percentage as of the recorded time. **Quota details** opens **Overview ▸ Quotas**, where you can check the timeline. Opening a provider’s usage page leaves the local reading unchanged."),
                .paragraph("In **Settings ▸ General ▸ Workspace**, set **Quota display** to **Compact** or **Detailed**. Turn off **Show remaining quota beside the icon** to hide the text. Closing the window keeps Herdway running. Choose **Open Herdway** to return or **Quit Herdway** from the menu bar options to stop it."),
                .paragraph("**Quota notices.** Herdway sends a notification when a window runs low (80% spent or your agent’s own warning), when it’s nearly used up (95%) and when a low window reaches its recorded reset time. Each notice appears once per window per period. Low-quota warnings require a reading from the last 30 minutes. A reset reminder uses the recorded time and can’t confirm that quota has returned. macOS asks permission the first time a notice is due. Turning off quota notices in **Settings ▸ General ▸ Notifications** cancels pending notices. Herdway can’t recall a notice that macOS has already displayed."),
                .paragraph("**Live session notices.** Herdway alerts you when a Claude Code permission prompt or question goes unanswered for \(Int(LiveNotifier.waitGrace)) seconds, or a dialog blocks running work for \(Int(LiveNotifier.dialogGrace)) seconds. A dialog over an idle session won’t trigger a notice. The ring shows a dot while a session waits. Answering clears the waiting notice."),
                .paragraph("After a long turn, Herdway tells you whether the agent finished or recorded an error such as a usage limit. The default minimum is three minutes. You get one notice per event. Stopping a turn yourself won’t trigger a notice. When the session’s terminal is in front, Herdway waits \(Int(LiveNotifier.waitGraceInFront)) seconds before alerting you to a prompt and skips end-of-turn notices."),
                .paragraph("Click the notice or select the waiting session in the menu bar to bring its app forward. If Herdway can’t find the app, the menu bar opens **Live Runtime**. You may still need to choose the right tab. Adjust both notices and the minimum turn length in **Settings ▸ General ▸ Notifications ▸ Live session notices**."),
                .paragraph("**Open at login.** Herdway needs to be running to keep work notes and deliver notices. If Herdway is running from a disk image or a temporary folder, move it to Applications before enabling **Settings ▸ General ▸ Workspace ▸ Open Herdway at login**. macOS lists it under Login Items, where you can remove it even if Herdway is closed."),
            ]),
            HelpTopic(id: .problems, title: HerdwayL10n.string("Reporting a problem"), symbol: "ladybug", blocks: [
                .paragraph("**Help ▸ Diagnostic Report** puts together what a report needs — Herdway's version and build, macOS, your agents' versions, how long each step of the last scan took, what could not be read, and a summary of Herdway's most recent crash if macOS recorded one — as text you can read before you copy it. It holds counts, not the contents of your files; paths in your home folder are shortened to `~`."),
                .paragraph("If a number looks wrong after an agent updated, check **Agents**: it shows the version each reader was checked on, and the Doctor says when your sessions were written by a newer one."),
            ]),
            HelpTopic(id: .updating, title: HerdwayL10n.string("Updating and uninstalling"), symbol: "arrow.down.app", blocks: [
                .paragraph("**Help ▸ Check for Updates…** checks the release feed configured for this copy. The request carries no version, identifier or cookie. If an update is available, Herdway offers a link to download the disk image in your browser. Herdway never downloads or installs an update automatically. Weekly checks stay off until you opt in. Change that choice in **Settings ▸ General ▸ Workspace**. A copy without a feed makes no request and shows its version, build and source. Get updates from whoever provided that copy."),
                .paragraph("**Help ▸ Report a Problem…** explains how to review a Diagnostic Report and open the public issue form."),
                .paragraph("To update, quit Herdway and replace it in Applications with the new version. Your settings, index and backups stay where they are."),
                .paragraph("To uninstall, quit Herdway and move it to the Trash. Its data is in `~/Library/Application Support/Herdway` (keep the Backups folder if you may want to restore a file by hand) and its settings in \(settingsFile). Your agents' own files are left as they are."),
            ]),
        ]
    }

    /// The keys, from the same table the Go menu and the ⌘K palette are built from, plus the three chords the
    /// app answers outside it.
    static var shortcutRows: [HelpTopic.KeyRow] {
        [HelpTopic.KeyRow(keys: "⌘K", action: HerdwayL10n.string("Jump to a place, project, session, skill or server")),
         HelpTopic.KeyRow(keys: "⌘R", action: HerdwayL10n.string("Rescan everything"))]
        + HerdwayShortcut.all.map { HelpTopic.KeyRow(keys: $0.label, action: $0.hint.prefix(1).uppercased() + $0.hint.dropFirst()) }
        + [HelpTopic.KeyRow(keys: "⌥⌘R", action: HerdwayL10n.string("Reveal the selected project or session in Finder")),
           HelpTopic.KeyRow(keys: "⌥⌘C", action: HerdwayL10n.string("Copy its full path")),
           HelpTopic.KeyRow(keys: "⌘↵", action: HerdwayL10n.string("In ⌘K, reveal the highlighted project or session in Finder")),
           HelpTopic.KeyRow(keys: "← → ↑ ↓", action: HerdwayL10n.string("In the Sessions calendar, move a week or a day; Return or Space lists that day")),
           HelpTopic.KeyRow(keys: "⌘,", action: HerdwayL10n.string("Settings"))]
    }
}

// MARK: - The window

struct HelpView: View {
    @State private var selection: HelpTopic.ID? = .start
    private let topics: [HelpTopic]

    init(signature: CodeIdentity.Signature? = nil) {
        // SwiftUI constructs this scene even while its window is closed.
        topics = HelpGuide.topics(adHoc: signature.map { !$0.survivesRebuild })
    }

    var body: some View {
        NavigationSplitView {
            List(topics, selection: $selection) { topic in
                Label(topic.title, systemImage: topic.symbol).tag(topic.id)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            if let topic = topics.first(where: { $0.id == selection }) {
                HelpTopicView(topic: topic)
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}

struct HelpTopicView: View {
    let topic: HelpTopic

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    IconTile(symbol: topic.symbol, tint: HerdwayTheme.accentText, size: 32)
                    Text(topic.title)
                        .font(.herdwayPageTitle)
                        .tracking(-0.5)
                }
                .padding(.bottom, 6)
                ForEach(Array(topic.blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .paragraph(let text):
                        Text(Self.markdown(text)).fixedSize(horizontal: false, vertical: true)
                    case .bullets(let items):
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(items, id: \.self) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("•").foregroundStyle(.secondary)
                                    Text(Self.markdown(item)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    case .keys(let rows):
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                            ForEach(rows, id: \.self) { row in
                                GridRow {
                                    ShortcutKey(text: row.keys)
                                    Text(row.action)
                                }
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
                    }
                }
            }
            .font(.body)
            .textSelection(.enabled)
            .padding(28)
            .frame(maxWidth: 660, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(HerdwayTheme.canvas)
    }

    /// Inline Markdown only — the guide's text has no block syntax — and the plain string if it does not parse,
    /// so a stray asterisk shows as an asterisk instead of taking the paragraph with it.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
