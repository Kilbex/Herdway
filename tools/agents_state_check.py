#!/usr/bin/env python3
"""Capture capability configuration and inspector UI with generated configurations and no live MCP servers.

Usage: python3 tools/agents_state_check.py path/to/Herdway.app [--output build/agents-state-check]
Each run creates its own fixture directory. Existing homes and preferences are not modified.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def write_json(path, value):
    write(path, json.dumps(value, indent=2))


def skill(path, name, extra=""):
    write(path / "SKILL.md", f"---\nname: {name}\ndescription: Review changes for the {name} fixture.\n{extra}---\nCheck the supplied fixture.\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--output", type=Path, default=Path("build/agents-state-check"))
    parser.add_argument("--interactive", action="store_true", help="Leave one isolated fixture app open for native UI checks; terminate only the printed PID afterward")
    parser.add_argument("--section", default="agents", help="Initial section for --interactive")
    parser.add_argument("--appearance", choices=("light", "dark"), default="light", help="Appearance for --interactive")
    parser.add_argument("--agent", choices=("claude", "codex", "cursor", "antigravity", "opencode", "copilot"), help="Select a consuming tool in interactive mode")
    parser.add_argument("--workflows", action="store_true", help="Also capture Agents and selected Skills/MCP inspectors in both appearances")
    parser.add_argument("--start-at", type=int, default=1, help="Resume at this numbered capture case after an interrupted run")
    args = parser.parse_args()
    binary = args.app.resolve() / "Contents/MacOS/Herdway"
    if not binary.is_file():
        parser.error(f"No Herdway executable at {binary}")
    args.output.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="t106-", dir=args.output.resolve()))
    write_json(output / "capture-run.json", {"binary": str(binary), "sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
               "window_points": "1100x760", "workflows": args.workflows, "start_at": args.start_at,
               "auto_bench_stdio": False, "live_agent_commands": False, "transcripts": "generated empty home"})
    persona = output / "persona"
    project_a, project_b = persona / "Projects/Atlas", persona / "Projects/Beacon"
    for project in (project_a, project_b):
        (project / ".git").mkdir(parents=True)
    nested = project_a / "packages/api"
    nested.mkdir(parents=True)

    for directory in (".claude", ".codex", ".cursor", ".config/opencode", ".copilot", ".gemini/config"):
        (persona / directory).mkdir(parents=True)
    for name, extra in (("review", ""), ("manual-check", "disable-model-invocation: true\n"), ("testing", "")):
        skill(persona / ".agents/skills" / name, name, extra)
    (persona / ".claude/skills").symlink_to(persona / ".agents/skills", target_is_directory=True)
    skill(project_a / ".agents/skills/project-review", "project-review")
    (project_b / ".agents/skills").mkdir(parents=True)
    (project_b / ".agents/skills/project-review").symlink_to(project_a / ".agents/skills/project-review", target_is_directory=True)
    (persona / ".agents/skills/broken-link").symlink_to(persona / "missing-skill", target_is_directory=True)

    server = {"command": "/usr/bin/true"}  # Never started; auto bench is off.
    write_json(persona / ".claude.json", {"projects": {str(p): {"hasTrustDialogAccepted": True} for p in (project_a, project_b, nested)}})
    write_json(persona / ".claude/settings.json", {"skillOverrides": {"review": "name-only"}})
    write_json(project_a / ".claude/settings.json", {"skillOverrides": {"testing": "off"}})
    write(persona / ".codex/config.toml", "[[skills.config]]\nname = 'review'\nenabled = false\n"
          + "".join(f"[projects.{json.dumps(str(p))}]\ntrust_level = 'trusted'\n" for p in (project_a, project_b))
          + "[mcp_servers.docs]\ncommand = '/usr/bin/true'\n")
    write(project_a / ".codex/config.toml", "[mcp_servers.docs]\nenabled = false\n")
    write_json(persona / ".cursor/mcp.json", {"mcpServers": {"docs": server}})
    write_json(project_a / ".cursor/mcp.json", {"mcpServers": {"docs": {"command": "/usr/bin/false"}}})
    write_json(persona / ".config/opencode/opencode.json", {"permission": {"skill": {"*": "allow", "review": "ask"}}})
    write_json(persona / ".copilot/config.json", {"trusted_folders": [str(project_a)]})
    write_json(project_a / ".mcp.json", {"mcpServers": {"project-tools": server}})
    write_json(persona / ".gemini/config/mcp_config.json", {"mcpServers": {}})
    plugin = persona / ".codex/plugins/cache/openai-curated-remote/account-tools/1.0.0"
    write_json(plugin / ".codex-plugin/plugin.json", {"name": "account-tools", "version": "1.0.0"})
    skill(plugin / "skills/account-review", "account-review")

    # Controlled version responders and login shell. No user rc file or installed agent is executed.
    bin_dir = persona / "fixture-bin"
    for name in ("claude", "codex", "cursor-agent", "agy", "opencode", "copilot"):
        path = bin_dir / name
        write(path, "#!/bin/sh\nprintf '0.0.0-fixture\\n'\n")
        path.chmod(0o755)
    shell = bin_dir / "fixture-shell"
    write(shell, "#!/bin/sh\nprintf '__HERDWAY_ENV_BEGIN__'\n/usr/bin/env -0\nprintf '__HERDWAY_ENV_END__\\0'\n")
    shell.chmod(0o755)
    environment = {key: value for key, value in os.environ.items() if key in ("USER", "LOGNAME", "TMPDIR", "LANG", "__CF_USER_TEXT_ENCODING")}
    environment.update(CFFIXED_USER_HOME=str(persona), SHELL=str(shell), PATH=f"{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin")
    preferences = {"firstLaunchDone": True, "autoBenchStdio": False, "showMenuBarQuota": False,
                   "autoRefreshOnFileChange": False, "checkGitForEdits": False, "notifyQuota": False,
                   "notifyLiveWaiting": False, "notifyLiveFinished": False}
    encoded = "<" + json.dumps(preferences).encode().hex() + ">"
    if args.interactive:
        stem = output / f"interactive-{args.section}-{args.appearance}"
        command = [str(binary), "-ApplePersistenceIgnoreState", "YES", "-herdway.background", "YES",
                   "-herdway.launchSection", args.section, "-herdway.appearance", args.appearance,
                   "-herdway.windowSize", "1100x760", "-herdway.preferences.v1", encoded,
                   "-herdway.capabilityProject", str(project_a), "-herdway.readyFile", str(stem) + ".ready"]
        if args.agent:
            command.extend(["-herdway.capabilityAgent", args.agent])
        with open(str(stem) + ".log", "w") as log:
            process = subprocess.Popen(command, env=environment, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        print(f"Isolated fixture PID: {process.pid}", flush=True)
        print(f"Fixture and ready receipt: {output}", flush=True)
        return
    cases = [("skills", "light", str(project_a)), ("skills", "dark", str(project_a)),
             ("mcp", "light", str(project_a)), ("mcp", "dark", str(project_b)),
             ("plugins", "light", "user"), ("mcp", "dark", str(project_b))]
    if args.workflows:
        cases += [("agents", appearance, str(project_a)) for appearance in ("light", "dark")]
        cases += [(section, appearance, str(project_a)) for section in ("skills", "mcp") for appearance in ("light", "dark")]
    for index, (section, appearance, context) in enumerate(cases):
        if index == 5:
            write(project_b / ".cursor/mcp.json", "{")
        if index + 1 < args.start_at:
            continue
        stem = output / f"{index + 1}-{section}-{appearance}"
        command = [str(binary), "-ApplePersistenceIgnoreState", "YES", "-herdway.background", "YES",
                   "-herdway.launchSection", section, "-herdway.appearance", appearance,
                   "-herdway.windowSize", "1100x760", "-herdway.preferences.v1", encoded,
                   "-herdway.capabilityProject", context, "-herdway.readyFile", str(stem) + ".ready",
                   "-herdway.screenshot", str(stem) + ".png"]
        if index >= 6:
            command.extend(["-herdway.capabilityAgent", "codex"])
        if index >= 8:
            command.extend(["-herdway.capabilityItem", "skill:review" if section == "skills" else "mcp:docs"])
        with open(str(stem) + ".log", "w") as log:
            subprocess.run(command, env=environment, stdout=log, stderr=subprocess.STDOUT, timeout=180, check=True)
        if not Path(str(stem) + ".png").is_file():
            raise RuntimeError(f"No capture for {stem.name}; inspect its log and ready file")
        print(stem.name, flush=True)
    print(f"Captures and scan receipts: {output}")


if __name__ == "__main__":
    main()
