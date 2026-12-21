#!/usr/bin/env bash
# Usage: fm-upstream-review.sh <primary-home>
# Invoke through the registered upstream-review check in that home's state/.
# The first eligible slot is 04:00 Asia/Singapore on the registration date.
# Each sweep considers only the latest elapsed slot, coalescing missed days.
# A failed or interrupted attempt stays due after 30 minutes. Only a complete
# comparison closes the slot. A private atomic state record remembers the
# latest outcome, last wake, and deduplication across watcher restarts.
# state/.upstream-review.json retains last_notice if the watcher stops between
# committing the deduplication record and queuing its stdout wake.
# Unregister the shim to stop future sweeps. Keep the record and lock file so
# re-registration preserves deduplication and an in-flight check can finish.
set -eu

if [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
  printf '%s\n' 'Usage: fm-upstream-review.sh <primary-home>' \
    'Run via the registered upstream-review watcher check at 04:00 Asia/Singapore.' \
    'Disable with fm-check-unregister.sh upstream-review in that home.'
  exit 0
fi
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo 'Usage: fm-upstream-review.sh <primary-home>'; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Failures python3 cannot record itself wake once per distinct message. The
# stamp clears as soon as python3 runs the review again.
FALLBACK="$1/state/.upstream-review.fallback"
fallback_failure() {
  if [ "$(cat "$FALLBACK" 2>/dev/null)" != "$1" ]; then
    echo "$1"
    (umask 077 && printf '%s\n' "$1" > "$FALLBACK.tmp" && mv -f "$FALLBACK.tmp" "$FALLBACK") 2>/dev/null || true
  fi
  exit "$2"
}
if ! command -v python3 >/dev/null 2>&1; then
  fallback_failure 'Firstmate upstream review failed. python3 is unavailable.' 1
fi

status=0
output=$(python3 - "$SCRIPT_DIR" "$1" <<'PY'
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo


RETRY_SECONDS = 30 * 60
SINGAPORE = ZoneInfo("Asia/Singapore")
SCRIPTS = Path(sys.argv[1])
HOME = Path(sys.argv[2]).resolve()
STATE = HOME / "state"
RECORD = STATE / ".upstream-review.json"
TRUST = STATE / "upstream-review.check-trust"
SHA = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})\Z")


def save(record):
    with tempfile.NamedTemporaryFile(mode="w", dir=STATE, prefix=".upstream-review-", delete=False) as out:
        pending = Path(out.name)
        try:
            json.dump(record, out)
            out.flush()
            os.fsync(out.fileno())
            pending.replace(RECORD)
        finally:
            pending.unlink(missing_ok=True)


def comparison(lock):
    # Leave room to persist the result and release the lock before the watcher
    # cuts the whole registered check. The watchdog gets the same lock fd so
    # even a killed review process cannot admit overlapping Git work.
    watcher_bound = os.environ.get("FM_CHECK_TIMEOUT", "30")
    budget = min(24, int(watcher_bound) - 3) if watcher_bound.isdecimal() else 24
    if budget < 1:
        raise RuntimeError("FM_CHECK_TIMEOUT is too short for upstream review")
    env = dict(os.environ, FM_HOME=str(HOME), FM_STATE_OVERRIDE=str(STATE), FM_ROOT_OVERRIDE=str(HOME),
               FM_EXEC_TIMED_OWNER_PID=str(os.getpid()))
    cmd = [
        "bash", "-c", '. "$1"; fm_exec_timed "$2" 1 "$3" check --review', "_",
        str(SCRIPTS / "fm-timeout-lib.sh"), str(budget), str(SCRIPTS / "fm-upstream.sh"),
    ]
    with tempfile.TemporaryDirectory(prefix="fm-upstream-review-") as scratch:
        env["TMPDIR"] = scratch
        return subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, pass_fds=(lock,),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", check=False)


def outcome(result):
    lines = result.stdout.splitlines()
    facts = dict(line.split(": ", 1) for line in lines if ": " in line)
    status = facts.get("upstream-status", "")
    upstream = facts.get("upstream-tip", "")
    origin = facts.get("origin-tip", "")
    if (result.returncode or status not in {"current", "contained", "ancestry-gap", "diverged"}
            or not SHA.fullmatch(upstream) or not SHA.fullmatch(origin)
            or facts.get("inventory") not in {"ok", "attention"}):
        diagnosis = next(
            (line for line in lines if line.startswith(("upstream-check: degraded:",
             "inventory: invalid:", "upstream-ancestry-proof: unavailable:"))),
            f"comparison did not complete (exit {result.returncode})",
        )
        topology = facts.get("upstream-topology", "")
        if topology and topology != "ok" and result.returncode == 2:
            diagnosis = f"upstream topology {topology}"
        if result.returncode in (124, 137):
            diagnosis = "comparison exceeded the review time budget"
        detail = facts.get("upstream-fetch", "")
        if detail.startswith("failed: timed out"):
            diagnosis = detail
        return "failure", diagnosis, (
            f"Firstmate upstream review failed. {diagnosis}. "
            "Inspect with fm-upstream.sh check. Will retry after 30 minutes."
        )

    risks = [line for line in lines if (
        line.startswith(("inventory-contended: ", "upstream-ancestry-proof: unavailable:",
                         "upstream-ancestry-candidates: local-only:",
                         "inventory-drift: unavailable:"))
        or (line.startswith("inventory-entry: ") and not line.endswith(" ok")
            and " parked: restore from " not in line)
    )]
    if status in {"current", "contained"} and not risks and facts["inventory"] == "ok":
        return "success", "", ""

    count = facts.get("upstream-new-commits", "?")
    proposal = "Propose attended /updatefirstmate after reviewing the private divergence evidence."
    if status == "ancestry-gap":
        through = facts.get("upstream-ancestry-gap-through", "")[:12]
        proposal = f"Propose attended /updatefirstmate starting with ancestry repair through {through}."
    message = (f"Firstmate upstream {upstream[:12]} vs cached origin {origin[:12]}. "
               f"{status} with {count} new commits. {proposal}")
    if risks:
        message += " Compatibility evidence: " + " | ".join(risks[:3])
        if len(risks) > 3:
            message += f" | {len(risks) - 3} more findings in fm-upstream.sh check"
    changes = [line.removeprefix("upstream-commit: ") for line in lines if line.startswith("upstream-commit: ")]
    if changes:
        message += " Recent upstream changes: " + " | ".join(changes[:2])
    key = hashlib.sha256(json.dumps([upstream, status, sorted(risks)]).encode()).hexdigest()
    return "success", key, message


def review(lock):
    try:
        registered = TRUST.stat().st_mtime
    except FileNotFoundError:
        return
    now = int(subprocess.check_output(["date", "+%s"]))
    local = datetime.fromtimestamp(now, SINGAPORE)
    due = local.date() - timedelta(days=local.hour < 4)
    if due < datetime.fromtimestamp(registered, SINGAPORE).date():
        return
    try:
        record = json.loads(RECORD.read_text())
    except FileNotFoundError:
        record = {}
    window = due.isoformat()
    if window <= record.get("completed", "") or now < record.get("retry_after", 0):
        return

    # Persist admission first so a cut before classification also has backoff.
    record.update(retry_after=now + RETRY_SECONDS, window=window, outcome="started")
    save(record)
    kind, key, message = outcome(comparison(lock))
    record["outcome"] = kind
    if kind == "success":
        record.update(completed=window, retry_after=0, failure="")
    notice = key and record.get(kind) != key
    if key:
        record[kind] = key
    if notice:
        message = " ".join(message.split())[:900]
        record["last_notice"] = message
    save(record)
    if notice:
        print(message, flush=True)


def main():
    if not TRUST.is_file():
        return
    os.umask(0o077)
    with os.fdopen(os.open(STATE / ".upstream-review.lock", os.O_CREAT | os.O_NOFOLLOW | os.O_RDWR, 0o600), "r+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        review(lock.fileno())


try:
    main()
except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError, RuntimeError) as exc:
    print("Firstmate upstream review failed. " + " ".join(str(exc).split())[:400])
    sys.exit(1)
PY
) || status=$?
if [ -z "$output" ] && [ "$status" -ne 0 ]; then
  fallback_failure "Firstmate upstream review failed. python3 could not complete the review (exit $status)." "$status"
fi
rm -f "$FALLBACK"
[ -z "$output" ] || printf '%s\n' "$output"
exit "$status"
