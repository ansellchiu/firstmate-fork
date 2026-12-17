#!/usr/bin/env python3
"""Fake Claude Code for the credit lane contract tests. Uses no network."""

import json
import os
from pathlib import Path
import subprocess
import sys
import time

home = Path(os.environ["HOME"])
args = sys.argv[1:]
settings = Path(args[args.index("--settings") + 1])
assert settings.stat().st_mode & 0o077 == 0
helper = json.loads(settings.read_text())["apiKeyHelper"]
assert subprocess.check_output(helper, shell=True) == b"fake-secret\n"
assert "--bare" in args and "--strict-mcp-config" in args
assert args[args.index("--setting-sources") + 1] == ""
assert os.environ["CLAUDE_CONFIG_DIR"] == str(home / ".local/state/claude-api-lane/profile")
assert not any(k.startswith(("ANTHROPIC_", "CLAUDE_CODE_")) for k in os.environ)
assert "HTTPS_PROXY" not in os.environ
assert os.environ["GIT_TERMINAL_PROMPT"] == "0"
assert os.environ["NO_MISTAKES_GATE"] == os.environ["COMPACT_ADVISER_DISABLE"] == "1"
assert sys.stdin.read() == "test prompt"
with (home / "calls").open("a") as calls:
    print(json.dumps(args), file=calls)
case = (home / "case").read_text()
if case.startswith("hold"):
    deadline = time.monotonic() + 15
    while not (home / "release").exists() and time.monotonic() < deadline:
        time.sleep(0.02)
if case.startswith("descendant"):
    # Model a backgrounded Bash-tool process that keeps every inherited fd.
    descendant = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"],
                                  stdin=subprocess.DEVNULL, close_fds=False)
    with (home / "descendant-pids").open("a") as pids:
        print(descendant.pid, file=pids)
if case in ("credit", "descendant-credit"):
    print("Your credit balance is too low", file=sys.stderr)
    sys.exit(1)
if case == "workspace":
    print(json.dumps({
        "type": "result", "is_error": True, "subtype": "error_during_execution",
        "errors": ["You have reached your specified workspace API usage limits"],
        "total_cost_usd": 0.125,
    }))
    sys.exit(0)
if case in ("truncated", "descendant-truncated"):
    sys.exit(1)
print(json.dumps({"type": "system", "subtype": "init"}))
cost = 3.01 if case == "overrun" else 0.125
print(json.dumps({"type": "result", "subtype": "success", "result": "diff-marker", "total_cost_usd": cost}))
