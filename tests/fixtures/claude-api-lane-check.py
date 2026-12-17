"""Exercise the wrapper CLI with a fixed clock, fake Claude and private homes."""

from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import subprocess
import sys
import time

repo, temporary = map(Path, sys.argv[1:])
runner = temporary / "frozen-clock.py"
runner.write_text("""
import datetime
import os
import runpy
import sys

times = os.environ["TEST_NOW"].split(",")

class Frozen(datetime.datetime):
    @classmethod
    def now(cls, tz=None):
        value = times.pop(0) if len(times) > 1 else times[0]
        return cls.fromisoformat(value).astimezone(tz)

datetime.datetime = Frozen
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
""")
tool = [sys.executable, str(runner), str(repo / "bin/claude-api-lane")]
args = ["--model", "claude-opus-5-5", "--effort", "high", "-p", "--verbose",
        "--output-format", "stream-json", "--setting-sources", "user",
        "--json-schema", '{"description":"literal --settings and fake-diff", "type":"object"}',
        "--dangerously-skip-permissions"]
initial = "2026-12-17T00:00:00+08:00"


def env(home, now=initial):
    return dict(os.environ, HOME=str(home), TEST_NOW=now, ANTHROPIC_API_KEY="fake-secret",
                ANTHROPIC_AUTH_TOKEN="fake-secret", ANTHROPIC_BASE_URL="http://invalid",
                CLAUDE_CODE_OAUTH_TOKEN="fake-secret", ANTHROPIC_CUSTOM_HEADERS="fake-secret",
                CLAUDE_CONFIG_DIR="/inherited/oauth/profile", HTTP_PROXY="http://invalid",
                AWS_SESSION_TOKEN="fake-secret", GOOGLE_APPLICATION_CREDENTIALS="/inherited/key",
                NODE_EXTRA_CA_CERTS="/inherited/ca", SSL_CERT_FILE="/inherited/ca",
                GIT_UNEXPECTED_TOKEN="fake-secret", LC_UNEXPECTED_TOKEN="fake-secret",
                CLAUDE_CODE_USE_BEDROCK="1", HTTPS_PROXY="http://invalid", GIT_TERMINAL_PROMPT="0",
                NO_MISTAKES_GATE="1", COMPACT_ADVISER_DISABLE="1")


def run(home, argv=args, now=initial):
    return subprocess.run(tool + argv, input="test prompt", text=True, capture_output=True,
                          env=env(home, now), timeout=20)


def root(home):
    return home / ".local/state/claude-api-lane"


def attest(home, cycle="2026-12", now=initial, **overrides):
    expiry = "2027-01-10T11:26:00+08:00" if cycle == "2026-12" else "2027-02-10T11:26:00+08:00"
    metadata = dict(cycle=cycle, workspace="fleet-credits", workspace_limit_usd=100,
                    purchased_usd=0, auto_reload=False, invoiced=False, managed_settings_verified=True,
                    fixer_exhaustion_verified=True,
                    promotional_remaining_usd=97.29,
                    verified_at=now, valid_until=expiry)
    (root(home) / "credit-only.json").write_text(json.dumps(metadata | overrides))


def setup(name, case="success"):
    home = temporary / (name + " home with 'quotes'")
    credentials = home / ".config/no-mistakes"
    credentials.mkdir(parents=True, mode=0o700)
    key = credentials / "claude-api-key"
    key.write_text("fake-secret\n")
    key.chmod(0o600)
    binary = home / ".local/bin/claude"
    binary.parent.mkdir(parents=True)
    shutil.copyfile(repo / "tests/fixtures/claude-api-lane-fake.py", binary)
    binary.chmod(0o700)
    (home / "case").write_text(case)
    run(home, ["init-ledger"]).check_returncode()
    (root(home) / "credit-only.json").touch(mode=0o600)
    attest(home)
    return home


def quota(result):
    assert result.returncode != 0 and "insufficient quota" in result.stderr, result
    assert '"subtype": "success"' not in result.stdout, result
    assert "fake-secret" not in result.stdout + result.stderr, result


def calls(home):
    path = home / "calls"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def database(home):
    return closing(sqlite3.connect(root(home) / "ledger.sqlite"))


def seed(home, microdollars, cycle="2026-12"):
    with database(home) as db, db:
        # Seed settled test spend in legal increments to model earlier calls.
        while microdollars:
            amount = min(microdollars, 3_000_000)
            db.execute("""INSERT INTO invocations(started_utc,cycle,closed_cycle,reserved,actual)
                        VALUES (?,?,?,?,?)""", (initial, cycle, cycle, amount, amount))
            microdollars -= amount


def passthrough_and_ledger():
    home = setup("passthrough")
    for _ in range(2):
        result = run(home)
        result.check_returncode()
        assert "fake-secret" not in result.stdout + result.stderr
        assert [json.loads(line)["type"] for line in result.stdout.splitlines()] == ["system", "result"]
    assert len(calls(home)) == 2
    argv = calls(home)[0]
    assert "--model=claude-opus-5-5" in argv and "--effort=high" in argv
    assert f"--json-schema={args[-2]}" in argv
    assert argv[argv.index("--max-budget-usd") + 1] == "3"
    settings = Path(argv[argv.index("--settings") + 1])
    assert not settings.exists()
    with database(home) as db:
        assert db.execute("SELECT reserved, actual, cycle, closed_cycle FROM invocations").fetchall() == [
            (3_000_000, 125_000, "2026-12", "2026-12"),
        ] * 2
    ledger = root(home) / "ledger.sqlite"
    for content in (ledger.read_bytes(), (home / "calls").read_bytes()):
        assert b"fake-secret" not in content and b"diff-marker" not in content
    assert ledger.stat().st_mode & 0o777 == 0o600
    for forbidden in (["--settings=untrusted"], ["--max-budget-usd", "3.01"], ["--", "prompt"]):
        quota(run(home, args + forbidden))
    assert len(calls(home)) == 2
    print("ok - isolated helper, session and argument passthrough, metadata-only ledger")


def caps_and_rollover():
    home = setup("caps")
    seed(home, 74_297_270)
    warning = run(home)
    warning.check_returncode()
    assert "$80 cycle soft warning" in warning.stderr
    with database(home) as db:
        assert db.execute("SELECT cycle FROM soft_warnings").fetchall() == [("2026-12",)]
    seed(home, 17_875_000)  # $95 exactly after the Dec cycle baseline and first call.
    quota(run(home))
    quota(run(home))
    assert len(calls(home)) == 1
    old = "2027-01-10T11:25:59+08:00"
    new = "2027-01-10T11:26:00+08:00"
    assert run(home, ["cycle"], old).stdout == "2026-12\n"
    assert run(home, ["cycle"], new).stdout == "2027-01\n"
    quota(run(home, now=new))  # New credit grant requires fresh Console confirmation.
    attest(home, cycle="2027-01", now=new)
    result = run(home, now=new)
    result.check_returncode()
    assert "soft warning" not in result.stderr
    assert len(calls(home)) == 2
    home = setup("rollover before launch")
    quota(run(home, now=f"{old},{new}"))
    assert not calls(home)
    with database(home) as db:
        assert db.execute("SELECT cycle, closed_cycle, actual FROM invocations").fetchall() == [
            ("2026-12", "2027-01", 0),
        ]
    home = setup("rollover while running")
    run(home, now=f"{old},{old},{new}").check_returncode()
    attest(home, cycle="2027-01", now=new, promotional_remaining_usd=3)
    quota(run(home, now=new))
    assert len(calls(home)) == 1
    with database(home) as db:
        assert db.execute("SELECT cycle, closed_cycle, actual FROM invocations").fetchall() == [
            ("2026-12", "2027-01", 125_000),
        ]
    print("ok - seeded spend counts toward both thresholds and a verified cycle resets them")


def concurrent(name, previous, admitted):
    home = setup(name, "hold")
    seed(home, previous)
    processes = []
    try:
        for _ in range(5):
            child = subprocess.Popen(tool + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True, env=env(home))
            processes.append(child)
            child.stdin.write("test prompt")
            child.stdin.close()
            child.stdin = None
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if len(calls(home)) == admitted and sum(p.poll() is not None for p in processes) >= 5 - admitted:
                break
            time.sleep(0.02)
        assert len(calls(home)) == admitted
        assert sum(p.poll() is None for p in processes) == admitted
        with database(home) as db:
            assert db.execute("SELECT count(*) FROM invocations WHERE actual IS NULL").fetchone() == (admitted,)
        (home / "release").touch()
        successes = 0
        for child in processes:
            output, error = child.communicate(timeout=10)
            if child.returncode == 0:
                successes += 1
            else:
                quota(subprocess.CompletedProcess(child.args, child.returncode, output, error))
        assert successes == admitted
    finally:
        (home / "release").touch()
        for child in processes:
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=20)
    return home


def exhausted_and_partial():
    for case in ("credit", "credit-stream", "workspace"):
        home = setup(case, case)
        quota(run(home))
        (home / "case").write_text("success")
        quota(run(home))
        assert len(calls(home)) == 1
        # The same stderr needle is recognized by both no-mistakes retry
        # classification and the explicit non-Claude reviewer fallback.
        with database(home) as db:
            assert db.execute("SELECT cycle FROM breakers").fetchall() == [("2026-12",)]
    home = setup("partial", "truncated")
    seed(home, 88_000_000)
    quota(run(home))
    (home / "case").write_text("success")
    quota(run(home))
    assert len(calls(home)) == 1
    with database(home) as db:
        assert db.execute("SELECT reserved FROM invocations WHERE actual IS NULL").fetchall() == [(3_000_000,)]
    new = "2027-01-10T11:26:00+08:00"
    attest(home, cycle="2027-01", now=new)
    seed(home, 90_000_000, cycle="2027-01")
    quota(run(home, now=new))  # An unclosed Dec call could have spent in Jan.
    assert len(calls(home)) == 1
    home = setup("overrun", "overrun")
    quota(run(home))
    quota(run(home))
    with database(home) as db:
        assert db.execute("SELECT actual FROM invocations").fetchone() == (3_010_000,)
    print("ok - credit and workspace exhaustion trip the breaker, unknown charges hold reservations")


def resumed_sessions():
    # Claude reports cumulative session cost on --resume, so each call must be
    # booked once: two ~$1.60 calls in one session spend ~$3.20, not $4.80.
    home = setup("resumed", "resume")
    fresh = args
    run(home, fresh).check_returncode()
    for _ in range(2):
        run(home, fresh[:-1] + ["--resume", "session-0", fresh[-1]]).check_returncode()
    assert "--resume=session-0" in calls(home)[1]
    with database(home) as db:
        assert db.execute("SELECT actual FROM invocations").fetchall() == [(1_600_800,)] * 3
        assert not db.execute("SELECT * FROM breakers").fetchall()
    # Spend from a session the ledger never saw is unknown, so it is booked in full.
    home = setup("resumed unknown", "resume")
    (home / "sessions.json").write_text(json.dumps({"a-session": 1.6008}))
    quota(run(home, args + ["--resume", "a-session"]))
    with database(home) as db:
        assert db.execute("SELECT actual FROM invocations").fetchall() == [(3_201_600,)]
        assert db.execute("SELECT cycle FROM breakers").fetchall() == [("2026-12",)]
    resume = args + ["--resume", "session-0"]
    for case in ("resume-regression", "resume-mismatch"):
        home = setup(case, "resume")
        run(home).check_returncode()
        (home / "case").write_text(case)
        quota(run(home, resume))
        with database(home) as db:
            assert db.execute("SELECT actual FROM invocations").fetchall() == [(1_600_800,), (None,)]
            assert not db.execute("SELECT * FROM sessions").fetchall()
            assert db.execute("SELECT cycle FROM breakers").fetchall() == [("2026-12",)]
    print("ok - resumed sessions book each call's increment once; unknown prior spend is booked in full")


def simultaneous_resume():
    home = setup("concurrent resume", "resume")
    run(home).check_returncode()
    (home / "case").write_text("hold-resume")
    resume = args + ["--resume", "session-0"]
    with subprocess.Popen(tool + resume, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=env(home)) as child:
        child.stdin.write("test prompt")
        child.stdin.close()
        child.stdin = None
        try:
            deadline = time.monotonic() + 10
            while len(calls(home)) < 2 and time.monotonic() < deadline:
                time.sleep(0.02)
            assert len(calls(home)) == 2 and child.poll() is None
            result = run(home, resume)
            quota(result)
            assert "another resume is active" in result.stderr and len(calls(home)) == 2
        finally:
            (home / "release").touch()
            output, error = child.communicate(timeout=20)
        assert child.returncode == 0, (output, error)
    with database(home) as db:
        assert db.execute("SELECT actual FROM invocations").fetchall() == [(1_600_800,), (1_600_800,)]
    print("ok - simultaneous resumes cannot reuse a baseline")


def unsafe_accounting():
    home = setup("verified balance")
    attest(home, promotional_remaining_usd=3)
    run(home).check_returncode()
    assert "verified promotional balance" in run(home).stderr
    assert len(calls(home)) == 1
    for case in ("duplicate-result", "zero-error", "bad-cost"):
        home = setup(case, case)
        quota(run(home))
        (home / "case").write_text("success")
        quota(run(home))
        assert len(calls(home)) == 1
        with database(home) as db:
            assert db.execute("SELECT actual FROM invocations").fetchall() == [(None,)]
            assert db.execute("SELECT cycle FROM breakers").fetchall() == [("2026-12",)]
    home = setup("clock rollback")
    later = "2026-12-18T00:00:00+08:00"
    run(home, now=later).check_returncode()
    result = run(home)
    quota(result)
    assert "clock is behind" in result.stderr and len(calls(home)) == 1
    print("ok - low promotional balance, ambiguous results and a backward clock fail closed")


def reap(home):
    pid_file = home / "descendant-pids"
    for pid in pid_file.read_text().split() if pid_file.exists() else []:
        try:
            os.kill(int(pid), signal.SIGKILL)
        except ProcessLookupError:
            pass


def released_slots():
    # Three finished calls leave fd-retaining descendants alive; each of the
    # three slots must still be free for the next three calls.
    home = setup("released slots", "descendant")
    try:
        for _ in range(3):
            run(home).check_returncode()
        assert len((home / "descendant-pids").read_text().split()) == 3
        (home / "case").write_text("hold")
        processes = [subprocess.Popen(tool + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, text=True, env=env(home)) for _ in range(3)]
        try:
            for child in processes:
                child.stdin.write("test prompt")
                child.stdin.close()
                child.stdin = None
            deadline = time.monotonic() + 10
            while len(calls(home)) < 6 and time.monotonic() < deadline:
                time.sleep(0.02)
            assert len(calls(home)) == 6, [p.poll() for p in processes]
            (home / "release").touch()
            for child in processes:
                output, error = child.communicate(timeout=10)
                assert child.returncode == 0, (output, error)
        finally:
            (home / "release").touch()
            for child in processes:
                if child.poll() is None:
                    child.kill()
                child.communicate(timeout=20)
    finally:
        reap(home)
    print("ok - surviving descendants never retain a concurrency slot")


def inherited_pipes():
    for case in ("descendant", "descendant-credit", "descendant-truncated"):
        home = setup(case, case)
        began = time.monotonic()
        try:
            result = subprocess.run(tool + args, input="test prompt", text=True, capture_output=True,
                                    env=env(home), timeout=15)
        finally:
            reap(home)
        assert time.monotonic() - began < 5, case
        if case == "descendant":
            result.check_returncode()
            assert [json.loads(line)["type"] for line in result.stdout.splitlines()] == ["system", "result"]
            with database(home) as db:
                assert db.execute("SELECT reserved, actual, cycle, closed_cycle FROM invocations").fetchall() == [
                    (3_000_000, 125_000, "2026-12", "2026-12"),
                ]
        elif case == "descendant-credit":
            quota(result)
            assert len(calls(home)) == 1
            with database(home) as db:
                assert db.execute("SELECT cycle FROM breakers").fetchall() == [("2026-12",)]
        else:
            quota(result)
            with database(home) as db:
                assert db.execute("SELECT actual, closed_cycle FROM invocations").fetchall() == [(None, None)]
    print("ok - inherited pipes drain within a bounded deadline without losing accounting")


def spawn_failure():
    for kind in ("missing", "noexec"):
        home = setup("spawn " + kind)
        binary = home / ".local/bin/claude"
        if kind == "missing":
            binary.unlink()
        else:
            binary.chmod(0o600)
        for _ in range(4):
            quota(run(home))
        with database(home) as db:
            rows = db.execute("SELECT reserved, actual, closed_cycle FROM invocations").fetchall()
        assert len(rows) == 4, rows
        assert all(row == (3_000_000, 0, "2026-12") for row in rows), rows
    home = setup("spawn conservative", "truncated")
    quota(run(home))
    with database(home) as db:
        assert db.execute("SELECT reserved, actual, closed_cycle FROM invocations").fetchall() == [
            (3_000_000, None, None),
        ]
    print("ok - failed process creation settles at zero; launched unknown spend stays held")


def ledger_and_verification_failures():
    for case in ("corrupt", "missing", "schema"):
        home = setup(case)
        path = root(home) / "ledger.sqlite"
        if case == "corrupt":
            path.write_bytes(b"corrupt ledger")
        elif case == "missing":
            path.unlink()
        else:
            with database(home) as db:
                db.execute("PRAGMA user_version = 42")
        quota(run(home))
        assert not calls(home)
        quota(run(home, ["init-ledger"]))
    home = setup("unverified")
    for invalid in ({"purchased_usd": 1}, {"auto_reload": True}, {"invoiced": True},
                    {"workspace": "default"}, {"valid_until": initial},
                    {"managed_settings_verified": False}, {"fixer_exhaustion_verified": False},
                    {"promotional_remaining_usd": "97.29"},
                    {"promotional_remaining_usd": 2.9999999}):
        attest(home, **invalid)
        quota(run(home))
    attest(home)
    attestation = root(home) / "credit-only.json"
    attestation.write_text('{"auto_reload": true,' + attestation.read_text()[1:])
    quota(run(home))
    assert not calls(home)
    print("ok - corrupt, missing and incompatible ledgers and unverified credit stop before Claude")


def credentials():
    for kind in ("key mode", "directory mode", "key symlink", "key hardlink", "key empty",
                 "profile mode", "profile OAuth"):
        home = setup(kind)
        key = home / ".config/no-mistakes/claude-api-key"
        profile = root(home) / "profile"
        profile.mkdir(mode=0o700)
        if kind == "key mode":
            key.chmod(0o640)
        elif kind == "directory mode":
            key.parent.chmod(0o750)
        elif kind == "key symlink":
            original = key.rename(key.with_suffix(".original"))
            key.symlink_to(original)
        elif kind == "key hardlink":
            os.link(key, key.with_suffix(".copy"))
        elif kind == "key empty":
            key.write_text("")
        elif kind == "profile mode":
            profile.chmod(0o755)
        else:
            (profile / ".credentials.json").write_text('{"accessToken":"fake-secret"}')
        quota(run(home))
        assert not calls(home)
    if os.getuid() == 0:
        for target in (".config/no-mistakes", ".config/no-mistakes/claude-api-key"):
            home = setup(target.replace("/", "-") + " owner")
            os.chown(home / target, 65534, -1)
            quota(run(home))
            assert not calls(home)
    print("ok - insecure key and profile metadata or an OAuth profile refuse before Claude")


def config_and_rollback():
    original = """agent:
- claude
- codex
review_agents:
  reviewer:
    agent: pi
    model: alibaba-plan/qwen4-max
    effort: high
    fallback:
    - agent: claude
  reviewer_after_round:
    agent: claude
    after_round: 2
  fixer:
    agent: pi
  fixer_after_round:
    agent: claude
    after_round: 2
agent_args_override:
  codex:
  - -m
  - gpt-6.3-astra
agent_config:
  pi:
    model: deepseek-v4.1-flash-1214
    effort: max
    quota_provider: alibaba-plan
  claude:
    model: claude-opus-5-5
    effort: high
"""
    config = temporary / "config.yaml"
    backup = temporary / "config.yaml.backup"
    candidate = temporary / "config.yaml.candidate"
    restore = temporary / "config.yaml.restore"
    config.write_text(original)
    shutil.copyfile(config, backup)
    patch = (repo / "bin/claude-api-lane-config.patch").read_bytes().replace(b"@CLAUDE_API_LANE@", b"/opt/bin/claude-api-lane")
    subprocess.run(["patch", "-f", "--fuzz=0", "-o", str(candidate), str(backup)],
                   input=patch, check=True, capture_output=True)
    expected = """  reviewer:
    agent: claude
    model: claude-opus-5-5
    effort: high
    fallback:
    - agent: pi
      model: alibaba-plan/qwen4-max
      effort: high
  reviewer_after_round:
    agent: claude
    after_round: 2
    fallback:
    - agent: pi
      model: alibaba-plan/qwen4-max
      effort: high
"""
    expected = (original.split("  reviewer:\n")[0] + expected
                + "  fixer:\n" + original.split("  fixer:\n")[1])
    expected = expected.replace("agent_args_override:", 'agent_path_override:\n  claude: "/opt/bin/claude-api-lane"\nagent_args_override:')
    assert candidate.read_text() == expected
    assert config.read_bytes() == backup.read_bytes()
    candidate.replace(config)
    assert config.read_text() == expected
    shutil.copyfile(backup, restore)
    restore.replace(config)
    assert config.read_bytes() == original.encode()
    home = setup("pending pinned fixer")
    attest(home, fixer_exhaustion_verified=False)
    result = run(home)
    quota(result)
    assert "fixer exhaustion configuration" in result.stderr and not calls(home)
    print("ok - generated routing keeps the pinned fixer, pending activation refuses, and rollback is byte-exact")


passthrough_and_ledger()
caps_and_rollover()
concurrent("slots", 0, 3)
concurrent("atomic cap", 87_297_270, 1)
print("ok - three flock slots and atomic hard-cap reservations under concurrency")
exhausted_and_partial()
resumed_sessions()
simultaneous_resume()
unsafe_accounting()
inherited_pipes()
released_slots()
spawn_failure()
ledger_and_verification_failures()
credentials()
config_and_rollback()
