#!/usr/bin/env python3
"""Fake Claude Code for the credit lane contract tests. Uses no network."""

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time

home = Path(os.environ["HOME"])
args = sys.argv[1:]
settings = Path(args[args.index("--settings") + 1])
assert stat.S_IMODE(settings.stat().st_mode) == 0o600 and settings.stat().st_uid == os.getuid()
assert stat.S_IMODE(settings.parent.stat().st_mode) == 0o700 and settings.parent.stat().st_uid == os.getuid()
document = json.loads(settings.read_text())
assert set(document) == {"apiKeyHelper"} and "fake-secret" not in settings.read_text()
helper = document["apiKeyHelper"]
assert subprocess.check_output(helper, shell=True) == b"fake-secret\n"
assert "--bare" in args and "--strict-mcp-config" in args
assert args[args.index("--setting-sources") + 1] == ""
assert os.environ["CLAUDE_CONFIG_DIR"] == str(home / ".local/state/claude-api-lane/profile")
assert not any(k.startswith(("ANTHROPIC_", "CLAUDE_CODE_")) for k in os.environ)
assert "fake-secret" not in repr(dict(os.environ)) and "fake-secret" not in repr(args)
assert not {
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "AWS_SESSION_TOKEN", "GOOGLE_APPLICATION_CREDENTIALS",
    "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE",
} & os.environ.keys()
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
if case == "credit-stream":
    # Claude Code 2.1.347's rendering of an Anthropic HTTP 400 credit refusal.
    print(json.dumps({"type": "system", "subtype": "init"}))
    print(json.dumps({
        "type": "assistant", "error": "billing_error", "is_api_error_message": True,
        "api_error_status": 400,
        "message": {"role": "assistant", "content": [{"type": "text", "text": "Credit balance is too low"}]},
    }))
    print(json.dumps({
        "type": "result", "subtype": "success", "is_error": True, "result": "Credit balance is too low",
        "total_cost_usd": 0, "terminal_reason": "api_error", "api_error_status": 400,
    }))
    sys.exit(1)
if case == "workspace":
    print(json.dumps({
        "type": "result", "is_error": True, "subtype": "error_during_execution",
        "errors": ["You have reached your specified workspace API usage limits"],
        "total_cost_usd": 0.125,
    }))
    sys.exit(0)
if case in ("resume", "hold-resume"):
    # Claude Code 2.1.347 reports the cumulative session cost on --resume.
    state = home / "sessions.json"
    sessions = json.loads(state.read_text()) if state.exists() else {}
    resumed = [arg.split("=", 1)[1] for arg in args if arg.startswith("--resume=")]
    session = resumed[0] if resumed else f"session-{len(sessions)}"
    sessions[session] = round(sessions.get(session, 0) + 1.6008, 4)
    state.write_text(json.dumps(sessions))
    print(json.dumps({"type": "result", "subtype": "success", "result": "diff-marker",
                      "session_id": session, "total_cost_usd": sessions[session]}))
    sys.exit(0)
if case in ("resume-regression", "resume-mismatch"):
    session = "session-0" if case == "resume-regression" else "other-session"
    print(json.dumps({"type": "result", "subtype": "success", "session_id": session, "total_cost_usd": 0.125}))
    sys.exit(0)
if case in ("truncated", "descendant-truncated"):
    sys.exit(1)
print(json.dumps({"type": "system", "subtype": "init"}))
cost = {"overrun": 3.01, "zero-error": 0, "bad-cost": True}.get(case, 0.125)
result = json.dumps({"type": "result", "subtype": "success", "result": "diff-marker", "total_cost_usd": cost})
print(result)
if case == "duplicate-result":
    print(result)
if case == "zero-error":
    sys.exit(1)
