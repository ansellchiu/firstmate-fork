#!/usr/bin/env bash
# Deferred startup work keeps per-mate diagnostics intact and spaces the
# potentially expensive operations it used to launch as a burst.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-bootstrap-network-parallel)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
export FM_BACKEND_CMUX_BUNDLE_BIN="$TMP_ROOT/no-bundled-cmux"
unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH \
  CMUX_WORKSPACE_ID CMUX_SURFACE_ID CMUX_SOCKET_PATH CMUX_TAB_ID CMUX_PANEL_ID \
  2>/dev/null || true

command -v python3 >/dev/null 2>&1 \
  || fail "python3 is required to decode the fm-on.sh argv payload"

REAL_GIT=$(command -v git) || fail "git is required"
fm_git_identity fmtest fmtest@example.invalid

[ -z "${FM_TEST_EVIDENCE_FILE:-}" ] || : > "$FM_TEST_EVIDENCE_FILE"

write_remote_registry_line() { # <file> <id> <host> <root> <home>
  printf -- '- %s - %s delivery (host: %s; root: %s; home: %s; scope: test work; projects: alpha; added 2026-08-02)\n' \
    "$2" "$2" "$3" "$4" "$5" >> "$1"
}

install_fake_ssh() {
  local fakebin=$1
  cat > "$fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
log=${FM_FAKE_SSH_LOG:?}
sleep_s=${FM_FAKE_SSH_SLEEP:-0.4}
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
host=${1:-}
entry=${2:-}
shift 2 || true
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
argv_b64=${4:-}
cmd=$(python3 -c 'import sys, base64
raw = base64.b64decode(sys.argv[1])
parts = [p.decode() for p in raw.split(b"\0") if p]
print(parts[0] if parts else "")
print(parts[1] if len(parts) > 1 else "")
print(parts[2] if len(parts) > 2 else "")
' "$argv_b64")
command_name=$(printf '%s\n' "$cmd" | sed -n '1p')
subcommand=$(printf '%s\n' "$cmd" | sed -n '2p')
item_rel=$(printf '%s\n' "$cmd" | sed -n '3p')
slow=0
case "$command_name" in
  fm-remote-doctor.sh) slow=1 ;;
  fm-remote-secondmate-control.sh)
    case "$subcommand" in state|sync) slow=1 ;; esac
    ;;
esac
if [ "$slow" -eq 1 ]; then
  printf 'START %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
  sleep "$sleep_s"
  printf 'END %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
else
  printf 'QUICK %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
fi
case "$host" in
  "${FM_FAKE_SSH_UNREACHABLE_HOST:-host-bravo}")
    exit 255
    ;;
esac
case "$command_name" in
  fm-remote-doctor.sh)
    exit 0
    ;;
  fm-remote-secondmate-control.sh)
    case "$subcommand" in
      state)
        printf '%s\n' "${FM_FAKE_SSH_STATE:-alive}"
        exit 0
        ;;
      route)
        printf 'backend=herdr\n'
        exit 0
        ;;
      sync)
        case "$host" in
          "${FM_FAKE_SSH_FAIL_HOST:-host-alpha}")
            printf 'synthetic tracked-file sync refusal for %s\n' "$host"
            exit 1
            ;;
          "${FM_FAKE_SSH_DIRTY_HOST:-host-charlie}")
            printf 'remote secondmate checkout is dirty; sync skipped\n'
            exit 1
            ;;
        esac
        printf 'current: test\n'
        exit 0
        ;;
    esac
    exit 0
    ;;
  fm-remote-inherit.sh)
    case "$subcommand" in
      generation) printf '0\n' ;;
      put) printf 'unchanged: %s\n' "$item_rel" ;;
    esac
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/fake-ssh"
}

install_slow_git() {
  local fakebin=$1 real_git=$2 log=$3
  cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
set -eu
slow=0
for arg in "\$@"; do
  if [ "\$arg" = fetch ]; then
    slow=1
    break
  fi
done
if [ "\$slow" -eq 1 ]; then
  printf 'START fleet-fetch git fetch\n' >> '$log'
  sleep "\${FM_FAKE_GIT_FETCH_SLEEP:-0.4}"
  printf 'END fleet-fetch git fetch\n' >> '$log'
fi
exec '$real_git' "\$@"
SH
  chmod +x "$fakebin/git"
}

test_remote_probe_scheduling_keeps_per_mate_lines() {
  local dir home primary fakebin log out n liveness_starts
  local alpha_root alpha_home bravo_root bravo_home charlie_root charlie_home
  dir="$TMP_ROOT/serial-lines"
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$primary"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  log="$dir/probe.log"
  : > "$log"
  install_fake_ssh "$fakebin"
  install_slow_git "$fakebin" "$REAL_GIT" "$log"
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$*" = 1 ]; then printf 'GAP\n' >> "$FM_FAKE_SSH_LOG"; fi
exec /bin/sleep "$@"
SH
  chmod +x "$fakebin/sleep"

  alpha_root="$dir/remote/alpha/root"
  alpha_home="$dir/remote/alpha/home"
  bravo_root="$dir/remote/bravo/root"
  bravo_home="$dir/remote/bravo/home"
  charlie_root="$dir/remote/charlie/root"
  charlie_home="$dir/remote/charlie/home"
  mkdir -p "$alpha_root" "$alpha_home" "$bravo_root" "$bravo_home" "$charlie_root" "$charlie_home"

  : > "$home/data/secondmates.md"
  write_remote_registry_line "$home/data/secondmates.md" alpha host-alpha "$alpha_root" "$alpha_home"
  write_remote_registry_line "$home/data/secondmates.md" bravo host-bravo "$bravo_root" "$bravo_home"
  write_remote_registry_line "$home/data/secondmates.md" charlie host-charlie "$charlie_root" "$charlie_home"

  fm_write_secondmate_meta "$home/state/alpha.meta" "$alpha_home"
  printf 'remote_host=host-alpha\n' >> "$home/state/alpha.meta"
  fm_write_secondmate_meta "$home/state/bravo.meta" "$bravo_home"
  printf 'remote_host=host-bravo\n' >> "$home/state/bravo.meta"
  fm_write_secondmate_meta "$home/state/charlie.meta" "$charlie_home"
  printf 'remote_host=host-charlie\n' >> "$home/state/charlie.meta"

  fm_git_init_commit "$home/projects/alpha"
  fm_git_add_origin "$home/projects/alpha" "$dir/alpha.origin.git"

  out=$(
    PATH="$fakebin:$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_FAKE_SSH_LOG="$log" \
    FM_FAKE_SSH_SLEEP=0.4 \
    FM_FAKE_SSH_UNREACHABLE_HOST=host-bravo \
    FM_FAKE_SSH_FAIL_HOST=host-alpha \
    FM_FAKE_SSH_DIRTY_HOST=host-charlie \
    FM_FAKE_GIT_FETCH_SLEEP=0.4 \
    FM_INHERITABLE_CONFIG='' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )

  assert_contains "$out" \
    "SECONDMATE_LIVENESS: secondmate bravo: skipped: remote host unavailable or endpoint state unknown; route preserved on host-bravo" \
    "an unreachable mate must fail closed with its own liveness line"
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate bravo: skipped:" \
    "an unreachable mate must also fail closed on convergence rather than disappearing"
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate charlie: skipped: remote tracked-file sync failed on host-charlie:" \
    "a dirty remote mate must fail closed with its own sync line"
  assert_contains "$out" "dirty" \
    "the dirty mate's skip line must still name dirtiness"

  n=$(printf '%s\n' "$out" | grep -c 'SECONDMATE_LIVENESS: secondmate bravo:' || true)
  [ "$n" -eq 1 ] || fail "bravo liveness line was lost or duplicated (count=$n)"$'\n'"$out"
  n=$(printf '%s\n' "$out" | grep -c 'SECONDMATE_SYNC: secondmate charlie:' || true)
  [ "$n" -eq 1 ] || fail "charlie sync line was lost or duplicated (count=$n)"$'\n'"$out"
  n=$(printf '%s\n' "$out" | sed -n 's/^SECONDMATE_SYNC: secondmate \([^:]*\):.*/\1/p' | tr '\n' ' ')
  [ "$n" = "alpha bravo bravo charlie " ] \
    || fail "sync diagnostics were lost, duplicated, or replayed outside spawn order: $n"$'\n'"$out"

  assert_not_contains "$out" \
    "SECONDMATE_LIVENESS: secondmate alpha: skipped: remote host unavailable or endpoint state unknown" \
    "a reachable mate must not inherit the unreachable mate's liveness skip"
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate alpha: skipped: remote tracked-file sync failed on host-alpha: synthetic tracked-file sync refusal for host-alpha" \
    "the first worker's diagnostic must retain its own host and complete message"
  assert_not_contains "$out" \
    "SECONDMATE_SYNC: secondmate alpha: skipped: remote tracked-file sync failed on host-alpha: remote secondmate checkout is dirty" \
    "the first worker must not inherit the dirty mate's reason"

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      SECONDMATE_LIVENESS:\ secondmate\ [A-Za-z0-9._-]*:*|SECONDMATE_SYNC:\ secondmate\ [A-Za-z0-9._-]*:*) ;;
      *) fail "a per-mate line was interleave-corrupted: $line" ;;
    esac
    n=0
    case "$line" in *" secondmate alpha:"*) n=$((n + 1)) ;; esac
    case "$line" in *" secondmate bravo:"*) n=$((n + 1)) ;; esac
    case "$line" in *" secondmate charlie:"*) n=$((n + 1)) ;; esac
    [ "$n" -le 1 ] || fail "a per-mate line named more than one mate: $line"
  done <<EOF
$(printf '%s\n' "$out" | grep '^SECONDMATE_' || true)
EOF

  liveness_starts=$(grep -c '^START .* fm-remote-secondmate-control.sh state$' "$log" || true)
  [ "$liveness_starts" -ge 2 ] \
    || fail "expected at least two remote state probes, got $liveness_starts"$'\n'"$(cat "$log")"

  awk '
    $1 == "GAP" { gap = 1 }
    $1 == "START" {
      if (running || fleet_finished) bad = 1
      if ($3 == "fm-remote-doctor.sh" || $4 == "sync" || $2 == "fleet-fetch") {
        if (operations++ && !gap) bad = 1
        gap = 0
      }
      running = 1
    }
    $1 == "END" {
      if (!running) bad = 1
      running = 0
      if ($2 == "fleet-fetch") fleet_finished = 1
    }
    END { exit (bad || running || !fleet_finished || operations != 7) }
  ' "$log" || fail "deferred operations overlapped, skipped their gap, or did not finish with fleet sync"$'\n'"$(cat "$log")"

  awk '
    /END .* fm-remote-secondmate-control.sh state$/ { last_liveness = NR }
    /START .* fm-remote-secondmate-control.sh sync$/ && !first_sync { first_sync = NR }
    END { exit !(last_liveness && first_sync && last_liveness < first_sync) }
  ' "$log" || fail "convergence began before all liveness probes finished"$'\n'"$(cat "$log")"

  if [ -n "${FM_TEST_EVIDENCE_FILE:-}" ]; then
    {
      printf '=== bootstrap network output ===\n%s\n' "$out"
      printf '=== remote operation timeline ===\n'
      cat "$log"
    } >> "$FM_TEST_EVIDENCE_FILE"
  fi

  pass "bootstrap network: per-mate output stays intact, fail-closed, and correctly sequenced"
}

# Sets up three remote mates plus <clone-count> origin-backed project clones
# under <dir>, starts a locked deferred stage with a 22s bound and any extra
# <env> assignments, waits for it to publish, and leaves the result in
# STAGE_STATE, STAGE_REPORT, STAGE_ELAPSED, and STAGE_LOG.
run_serial_stage_fixture() {  # <dir> <clone-count> [env...]
  local dir=$1 clones=$2 home primary fakebin log spec id host n
  shift 2
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$primary"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  log="$dir/probe.log"
  : > "$log"
  install_fake_ssh "$fakebin"
  install_slow_git "$fakebin" "$REAL_GIT" "$log"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
pid= previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then
  case "$*" in
    *comm=*) printf '/usr/local/bin/claude\n' ;;
    *args=*) printf 'claude\n' ;;
    *ppid=*) /bin/ps -o ppid= -p "$pid" ;;
  esac
else
  /bin/ps "$@"
fi
SH
  chmod +x "$fakebin/ps"

  : > "$home/data/secondmates.md"
  for spec in alpha:host-alpha bravo:host-bravo charlie:host-charlie; do
    id=${spec%%:*}
    host=${spec#*:}
    mkdir -p "$dir/remote/$id/root" "$dir/remote/$id/home"
    write_remote_registry_line "$home/data/secondmates.md" "$id" "$host" \
      "$dir/remote/$id/root" "$dir/remote/$id/home"
    fm_write_secondmate_meta "$home/state/$id.meta" "$dir/remote/$id/home"
    printf 'remote_host=%s\n' "$host" >> "$home/state/$id.meta"
  done
  for id in ${SERIAL_STAGE_PARKED_IDS:-}; do
    printf '%s\tmissing\n' "$(date +%s)" > "$home/state/.secondmate-relaunch-bound-$id"
  done
  n=1
  while [ "$n" -le "$clones" ]; do
    fm_git_init_commit "$home/projects/p$n"
    fm_git_add_origin "$home/projects/p$n" "$dir/p$n.origin.git"
    n=$((n + 1))
  done

  printf '%s\n' $$ > "$home/state/.lock"
  (
    env PATH="$fakebin:$BASE_PATH" \
    FM_FAKE_HARNESS_PID=$$ \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_STARTUP_NETWORK_TIMEOUT=22 \
    FM_SSH_CONNECT_TIMEOUT=2 \
    FM_INACTIVE_RECONCILE_BUDGET_SECS=1 \
    FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_FAKE_SSH_LOG="$log" \
    FM_FAKE_SSH_SLEEP=2 \
    FM_FAKE_SSH_UNREACHABLE_HOST=host-bravo \
    FM_FAKE_SSH_FAIL_HOST=host-alpha \
    FM_FAKE_SSH_DIRTY_HOST=host-charlie \
    FM_FAKE_GIT_FETCH_SLEEP=0.4 \
    FM_INHERITABLE_CONFIG='' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$@" \
    "$ROOT/bin/fm-startup-network.sh" start --locked 1 --harvest-pid $$ >/dev/null 2>&1
  ) || fail "deferred stage start failed for the serial remote-mate fixture in $dir"

  FM_HOME="$home" FM_ROOT_OVERRIDE="$primary" \
    "$ROOT/bin/fm-startup-network.sh" wait 60 >/dev/null \
    || fail "serial remote-mate stage did not publish: status=$(cat "$home/state/.startup-network.status" 2>/dev/null); report=$(cat "$home/state/.startup-network.report" 2>/dev/null)"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$primary" \
    "$ROOT/bin/fm-startup-network.sh" harvest --pid $$ >/dev/null 2>&1 || true
  STAGE_STATE=$(sed -n 's/^state=//p' "$home/state/.startup-network.status")
  STAGE_REPORT=$(cat "$home/state/.startup-network.report" 2>/dev/null || true)
  STAGE_ELAPSED=$(( $(sed -n 's/^finished=//p' "$home/state/.startup-network.status") \
    - $(sed -n 's/^started=//p' "$home/state/.startup-network.status") ))
  STAGE_LOG=$log
}

test_deferred_stage_completes_serial_mates_and_fleet_sync() {
  local id
  run_serial_stage_fixture "$TMP_ROOT/stage-serial-budget" 1 FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=5
  [ "$STAGE_STATE" = "done" ] \
    || fail "the configured 22s bound cut the stage off ($STAGE_STATE) instead of deferring work that could not fit: $STAGE_REPORT"$'\n'"$(cat "$STAGE_LOG")"
  [ "$STAGE_ELAPSED" -le 22 ] \
    || fail "the stage ran ${STAGE_ELAPSED}s past its configured 22s bound"
  assert_contains "$STAGE_REPORT" "deferred: the FM_STARTUP_NETWORK_TIMEOUT stage bound leaves no room for it before the reserved project clone refresh" \
    "per-mate work that could not fit under the configured bound was not reported as deferred"
  for id in alpha bravo charlie; do
    printf '%s\n' "$STAGE_REPORT" | grep -q "^SECONDMATE_SYNC: secondmate $id: " \
      || fail "mate $id neither converged nor was reported as deferred: $STAGE_REPORT"
  done
  grep -q '^START fleet-fetch git fetch$' "$STAGE_LOG" \
    || fail "trailing fleet sync never started under the configured bound"$'\n'"$(cat "$STAGE_LOG")"
  grep -q '^END fleet-fetch git fetch$' "$STAGE_LOG" \
    || fail "trailing fleet sync was cut off before completion under the configured bound"$'\n'"$(cat "$STAGE_LOG")"
  assert_not_contains "$STAGE_REPORT" "FLEET_SYNC: fleet: skipped: bootstrap refresh timed out" \
    "trailing fleet sync ran out of its reserved time"
  pass "deferred stage: serial mates that cannot fit are deferred so trailing fleet sync completes under the configured bound"
}

# Eight origin-backed clones give clone refresh a 5+3*8=29s timeout
# (docs/configuration.md), more than the whole 22s stage. Holding all of it back
# would defer every mate on every startup; the stage must still probe a mate
# and finish its clone refresh inside the bound.
test_deferred_stage_many_clones_keep_room_for_mates() {
  run_serial_stage_fixture "$TMP_ROOT/stage-many-clones" 8
  [ "$STAGE_STATE" = "done" ] \
    || fail "the 22s bound cut off the many-clone stage ($STAGE_STATE): $STAGE_REPORT"$'\n'"$(cat "$STAGE_LOG")"
  [ "$STAGE_ELAPSED" -le 22 ] \
    || fail "the many-clone stage ran ${STAGE_ELAPSED}s past its configured 22s bound"
  grep -q '^START host-alpha ' "$STAGE_LOG" \
    || fail "a clone-refresh reserve sized by the clone count starved every mate probe: $STAGE_REPORT"$'\n'"$(cat "$STAGE_LOG")"
  assert_not_contains "$STAGE_REPORT" "SECONDMATE_LIVENESS: secondmate alpha: deferred" \
    "the first mate's liveness was deferred although half the stage was free for it"
  [ "$(grep -c '^END fleet-fetch git fetch$' "$STAGE_LOG")" -ge 1 ] \
    || fail "trailing clone refresh never fetched in the many-clone stage"$'\n'"$(cat "$STAGE_LOG")"
  pass "deferred stage: many clones cannot reserve the whole bound away from per-mate work"
}

# A remote doctor that hangs well past the whole 22s stage must not take the
# clone-refresh reserve with it: the admitted probe is stopped at the room left
# before that reserve, reported per mate, and the trailing clone refresh still
# completes inside the configured bound.
test_deferred_stage_stops_a_slow_remote_probe_before_the_reserve() {
  run_serial_stage_fixture "$TMP_ROOT/stage-slow-probe" 1 \
    FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=5 FM_FAKE_SSH_SLEEP=60
  [ "$STAGE_STATE" = "done" ] \
    || fail "a slow remote probe ran the stage into its 22s bound ($STAGE_STATE): $STAGE_REPORT"$'\n'"$(cat "$STAGE_LOG")"
  [ "$STAGE_ELAPSED" -le 22 ] \
    || fail "the slow-probe stage ran ${STAGE_ELAPSED}s past its configured 22s bound"
  assert_contains "$STAGE_REPORT" "SECONDMATE_LIVENESS: secondmate alpha: stopped: it outran the room the FM_STARTUP_NETWORK_TIMEOUT stage bound leaves before the reserved project clone refresh" \
    "the slow probe was not stopped and reported at its slot's room"
  grep -q '^END fleet-fetch git fetch$' "$STAGE_LOG" \
    || fail "a slow remote probe starved the trailing clone refresh"$'\n'"$(cat "$STAGE_LOG")"
  assert_not_contains "$STAGE_REPORT" "FLEET_SYNC: fleet: skipped: bootstrap refresh timed out" \
    "the trailing clone refresh ran out of its reserved time behind a slow probe"
  pass "deferred stage: a slow remote probe is stopped before the clone-refresh reserve"
}

# The deferred stage only reports a dead secondmate; the watcher's liveness
# check owns its relaunch and retry ledger (docs/configuration.md, Liveness
# classification). Under the default FM_STARTUP_NETWORK_TIMEOUT and
# FM_SECONDMATE_LIVENESS_TIMEOUT, every mate whose remote endpoint is missing is
# reported as left to the watcher, no relaunch attempt is recorded or sent, and
# the trailing clone refresh still completes inside the stage.
test_deferred_stage_never_relaunches_at_defaults() {
  local id
  SERIAL_STAGE_PARKED_IDS=bravo run_serial_stage_fixture "$TMP_ROOT/stage-dead-defaults" 1 \
    FM_STARTUP_NETWORK_TIMEOUT=120 FM_FAKE_SSH_SLEEP=0.4 FM_FAKE_SSH_STATE=missing \
    FM_FAKE_SSH_UNREACHABLE_HOST=host-none
  [ "$STAGE_STATE" = "done" ] \
    || fail "the default-bound stage with dead mates did not finish cleanly ($STAGE_STATE): $STAGE_REPORT"$'\n'"$(cat "$STAGE_LOG")"
  for id in alpha charlie; do
    assert_contains "$STAGE_REPORT" \
      "SECONDMATE_LIVENESS: secondmate $id: remote endpoint missing on its configured host; not relaunched: the deferred startup stage only reports a dead secondmate" \
      "dead mate $id was not reported as left to the watcher"
  done
  assert_contains "$STAGE_REPORT" \
    "SECONDMATE_LIVENESS: secondmate bravo: remote endpoint missing on its configured host; not relaunched: the watcher paused its automatic relaunch" \
    "a watcher-parked dead mate was not reported as paused"
  assert_contains "$STAGE_REPORT" "relaunch it manually or retire the route" \
    "a watcher-parked dead mate did not ask for a manual relaunch or retirement"
  assert_not_contains "$(printf '%s\n' "$STAGE_REPORT" | grep '^SECONDMATE_LIVENESS: secondmate bravo: ')" \
    "the watcher's secondmate liveness check relaunches it" \
    "a watcher-parked dead mate was promised an automatic relaunch"
  [ -e "$TMP_ROOT/stage-dead-defaults/home/state/.secondmate-relaunch-bound-bravo" ] \
    || fail "the deferred stage cleared the watcher's park marker for bravo"
  for id in alpha bravo charlie; do
    [ ! -e "$TMP_ROOT/stage-dead-defaults/home/state/.secondmate-relaunch-$id" ] \
      || fail "the deferred stage recorded a relaunch attempt for $id: $(cat "$TMP_ROOT/stage-dead-defaults/home/state/.secondmate-relaunch-$id")"
  done
  assert_not_contains "$(cat "$STAGE_LOG")" "fm-remote-secondmate-control.sh relaunch" \
    "the deferred stage sent a remote relaunch"
  assert_not_contains "$STAGE_REPORT" "relaunched after" \
    "the deferred stage reported a relaunch it must leave to the watcher"
  grep -q '^END fleet-fetch git fetch$' "$STAGE_LOG" \
    || fail "trailing clone refresh did not complete behind dead mates at the default bound"$'\n'"$(cat "$STAGE_LOG")"
  pass "deferred stage: at default settings a dead mate is reported for the watcher (or as paused when parked), never relaunched, and clone refresh still runs"
}

# Even with a stage bound far above the spawn bound, the deferred stage leaves
# relaunch to the watcher rather than starting a spawn it cannot finish safely.
test_deferred_stage_never_relaunches_with_ample_room() {
  local dir home primary fakebin log out
  dir="$TMP_ROOT/relaunch-ample-room"
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data" "$home/config" "$primary" "$dir/remote/alpha/root" "$dir/remote/alpha/home"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  log="$dir/probe.log"
  : > "$log"
  install_fake_ssh "$fakebin"
  : > "$home/data/secondmates.md"
  write_remote_registry_line "$home/data/secondmates.md" alpha host-alpha \
    "$dir/remote/alpha/root" "$dir/remote/alpha/home"
  fm_write_secondmate_meta "$home/state/alpha.meta" "$dir/remote/alpha/home"
  printf 'remote_host=host-alpha\n' >> "$home/state/alpha.meta"

  out=$(
    PATH="$fakebin:$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_STARTUP_NETWORK_DEADLINE="$(( $(date +%s) + 300 ))" \
    FM_SSH_CONNECT_TIMEOUT=2 \
    FM_SECONDMATE_LIVENESS_TIMEOUT=5 \
    FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_FAKE_SSH_LOG="$log" \
    FM_FAKE_SSH_SLEEP=0.2 \
    FM_FAKE_SSH_STATE=missing \
    FM_FAKE_SSH_UNREACHABLE_HOST=host-none \
    FM_INHERITABLE_CONFIG='' \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )
  grep -q '^END host-alpha fm-remote-secondmate-control.sh state$' "$log" \
    || fail "the remote probe never ran, so the relaunch decision was not reached: $out"$'\n'"$(cat "$log")"
  assert_contains "$out" \
    "SECONDMATE_LIVENESS: secondmate alpha: remote endpoint missing on its configured host; not relaunched:" \
    "a dead mate with ample stage room was not reported as left to the watcher"
  [ ! -e "$home/state/.secondmate-relaunch-alpha" ] \
    || fail "the deferred stage recorded a relaunch attempt with ample room: $(cat "$home/state/.secondmate-relaunch-alpha")"
  assert_not_contains "$(cat "$log")" "fm-remote-secondmate-control.sh relaunch" \
    "the deferred stage sent a remote relaunch with ample room"
  pass "deferred stage: ample room still leaves a dead mate's relaunch to the watcher"
}

# A delivered remote handoff whose receiver wake failed leaves only a
# wake-pending marker for `fm-backlog-handoff.sh --resume-pending` to retry. A
# stage with no room left must still report that owed resume as deferred.
test_deferred_handoff_reports_a_pending_receiver_wake() {
  local dir home primary fakebin out
  dir="$TMP_ROOT/handoff-wake-deferred"
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data/handoff" "$home/config" "$primary"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  : > "$home/data/secondmates.md"
  printf 'pending:corr-1\n' > "$home/state/.backlog-handoff-ios.wake-pending"

  out=$(
    PATH="$fakebin:$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_STARTUP_NETWORK_DEADLINE="$(date +%s)" \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )
  assert_contains "$out" \
    "SECONDMATE_HANDOFF: pending delivery deferred: the FM_STARTUP_NETWORK_TIMEOUT stage bound leaves no room for it" \
    "an owed receiver wake with no room left vanished from the digest"
  [ -e "$home/state/.backlog-handoff-ios.wake-pending" ] \
    || fail "a deferred resume consumed the owed receiver wake"
  pass "deferred stage: a pending receiver wake without room is reported as deferred"
}

# An admitted resume that outruns its room is cut off. With only a wake-pending
# marker owed, no outbox reaches the handoff detector, so the cut itself must be
# reported rather than leaving the retried wake silently unfinished.
test_deferred_handoff_reports_a_stopped_receiver_wake_resume() {
  local dir home primary fakebin out started began
  dir="$TMP_ROOT/handoff-wake-stopped"
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data/handoff" "$home/config" "$primary"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  started="$dir/resume-started"
  cat > "$primary/bin/fm-backlog-handoff.sh" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = --resume-pending ] || exit 2
: > "$started"
sleep 30
SH
  chmod +x "$primary/bin/fm-backlog-handoff.sh"
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  : > "$home/data/secondmates.md"
  printf 'pending:corr-1\n' > "$home/state/.backlog-handoff-ios.wake-pending"

  began=$SECONDS
  out=$(
    PATH="$fakebin:$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_SSH_CONNECT_TIMEOUT=1 \
    FM_STARTUP_NETWORK_DEADLINE="$(( $(date +%s) + 6 ))" \
    "$primary/bin/fm-bootstrap.sh" 2>&1
  )
  [ -e "$started" ] || fail "the pending receiver wake resume was never admitted: $out"
  [ $(( SECONDS - began )) -lt 20 ] \
    || fail "the slow resume was not cut off at its room: $(( SECONDS - began ))s"$'\n'"$out"
  assert_contains "$out" \
    "SECONDMATE_HANDOFF: pending delivery stopped: it outran the room the FM_STARTUP_NETWORK_TIMEOUT stage bound leaves" \
    "a receiver wake resume cut off by its room vanished from the digest"
  assert_not_contains "$out" "pending delivery deferred:" \
    "an admitted resume was reported as never attempted"
  [ -e "$home/state/.backlog-handoff-ios.wake-pending" ] \
    || fail "a stopped resume lost the owed receiver wake"
  pass "deferred stage: a receiver wake resume that outruns its room is reported as stopped"
}

# An admitted resume that finishes inside its room, whether it succeeds or
# fails on its own, did not outrun the stage bound: it is reported neither as
# stopped nor as deferred.
test_deferred_handoff_admitted_resume_within_room_is_not_reported_stopped() {
  local dir home primary fakebin out started status
  for status in 0 3; do
    dir="$TMP_ROOT/handoff-wake-finished-$status"
    home="$dir/home"
    primary="$dir/primary"
    mkdir -p "$home/state" "$home/data/handoff" "$home/config" "$primary"
    git init -q -b main "$primary"
    cp -R "$ROOT/bin" "$primary/bin"
    printf 'test primary\n' > "$primary/AGENTS.md"
    git -C "$primary" add AGENTS.md bin
    git -C "$primary" commit -qm 'seed primary default branch'
    started="$dir/resume-started"
    cat > "$primary/bin/fm-backlog-handoff.sh" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = --resume-pending ] || exit 2
: > "$started"
exit $status
SH
    chmod +x "$primary/bin/fm-backlog-handoff.sh"
    fakebin=$(fm_fakebin "$dir")
    fm_fake_exit0 "$fakebin" gh treehouse tmux node
    : > "$home/data/secondmates.md"
    printf 'pending:corr-1\n' > "$home/state/.backlog-handoff-ios.wake-pending"

    out=$(
      PATH="$fakebin:$BASE_PATH" \
      FM_HOME="$home" \
      FM_ROOT_OVERRIDE="$primary" \
      FM_BOOTSTRAP_NETWORK=only \
      FM_SSH_CONNECT_TIMEOUT=1 \
      FM_STARTUP_NETWORK_DEADLINE="$(( $(date +%s) + 30 ))" \
      "$primary/bin/fm-bootstrap.sh" 2>&1
    )
    [ -e "$started" ] || fail "the pending receiver wake resume (exit $status) was never admitted: $out"
    assert_not_contains "$out" "pending delivery stopped:" \
      "a resume that finished inside its room (exit $status) was reported as stopped"
    assert_not_contains "$out" "pending delivery deferred:" \
      "an admitted resume (exit $status) was reported as never attempted"
  done
  pass "deferred stage: an admitted receiver wake resume that finishes inside its room is not reported stopped"
}

test_remote_inheritance_failure_names_its_own_error_not_an_unchanged_item() {
  local dir home primary fakebin log out sm_root sm_home line
  dir="$TMP_ROOT/inherit-failure"
  home="$dir/home"
  primary="$dir/primary"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$primary"
  git init -q -b main "$primary"
  cp -R "$ROOT/bin" "$primary/bin"
  printf 'test primary\n' > "$primary/AGENTS.md"
  git -C "$primary" add AGENTS.md bin
  git -C "$primary" commit -qm 'seed primary default branch'
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" gh treehouse tmux node
  log="$dir/probe.log"
  : > "$log"
  install_fake_ssh "$fakebin"

  sm_root="$dir/remote/sm/root"
  sm_home="$dir/remote/sm/home"
  mkdir -p "$sm_root" "$sm_home"

  : > "$home/data/secondmates.md"
  write_remote_registry_line "$home/data/secondmates.md" sm host-sm "$sm_root" "$sm_home"
  fm_write_secondmate_meta "$home/state/sm.meta" "$sm_home"
  printf 'remote_host=host-sm\n' >> "$home/state/sm.meta"

  fm_git_init_commit "$home/projects/alpha"
  fm_git_add_origin "$home/projects/alpha" "$dir/alpha.origin.git"

  printf '{}\n' > "$home/config/crew-dispatch.json"
  printf 'codex\n' > "$home/config/crew-harness"
  # Header omits "must not be edited there" so the local check fails before
  # any ssh call for this item, after the two config items above already
  # reported "unchanged:" from the (faked) remote.
  cat > "$home/data/captain-shared.md" <<'EOF'
# Shared captain preferences

This file is main-authoritative in the main firstmate home.
In secondmate homes it is read-only in secondmate homes.
Route new captain-preference discoveries to the main firstmate through marked status or a document pointer.
EOF

  out=$(
    PATH="$fakebin:$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$primary" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_FAKE_SSH_LOG="$log" \
    FM_FAKE_SSH_SLEEP=0 \
    FM_FAKE_GIT_FETCH_SLEEP=0 \
    FM_INHERITABLE_CONFIG='crew-dispatch.json crew-harness' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )

  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_SYNC: secondmate sm: skipped: remote inheritance failed on host-sm:' || true)
  [ -n "$line" ] || fail "expected a remote inheritance failure line: $out"
  case "$line" in
    *"shared captain preferences"*) ;;
    *) fail "the failure reason should name the shared captain header problem, got: $line" ;;
  esac
  case "$line" in
    *"unchanged:"*) fail "the failure reason must not report an earlier unchanged item, got: $line" ;;
  esac

  if [ -n "${FM_TEST_EVIDENCE_FILE:-}" ]; then
    printf '=== inherit-failure bootstrap output ===\n%s\n' "$out" >> "$FM_TEST_EVIDENCE_FILE"
  fi

  pass "a remote inheritance failure reports its own error line, not an earlier unchanged item"
}

# install_item_ssh <fakebin>: a fake ssh for the convergence path. Every
# remote command logs START and END lines; an inheritance item sleeps
# FM_FAKE_ITEM_SLEEP and answers "unchanged: <item>", or fails when it is
# FM_FAKE_ITEM_FAIL. A tracked-file sync on FM_FAKE_SYNC_HANG_HOST never
# answers within the test's budget.
install_item_ssh() {
  local fakebin=$1
  cat > "$fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_SSH_LOG:?}
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
host=${1:-}
shift 2 || true
argv_b64=${4:-}
cmd=$(python3 -c 'import sys, base64
parts = [p.decode() for p in base64.b64decode(sys.argv[1]).split(b"\0") if p]
print("\n".join((parts + ["", "", ""])[:3]))' "$argv_b64")
command_name=$(printf '%s\n' "$cmd" | sed -n '1p')
subcommand=$(printf '%s\n' "$cmd" | sed -n '2p')
item_rel=$(printf '%s\n' "$cmd" | sed -n '3p')
if [ "$command_name" = fm-remote-inherit.sh ] && [ -n "${FM_FAKE_OLDER_RECEIVER_CONFIG:-}" ]; then
  printf 'START %s %s %s %s\n' "$host" "$command_name" "$subcommand" "$item_rel" >> "$log"
  remote_home=$(python3 -c 'import sys, base64; sys.stdout.write(base64.b64decode(sys.argv[1]).decode())' "${3:-}")
  argv=()
  while IFS= read -r -d '' part; do argv+=("$part"); done \
    < <(python3 -c 'import sys, base64; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))' "$argv_b64")
  rc=0
  env -i PATH="$PATH" HOME="$remote_home" FM_HOME="$remote_home" \
    FM_INHERITABLE_CONFIG="$FM_FAKE_OLDER_RECEIVER_CONFIG" \
    "${FM_FAKE_RECEIVER_BIN:?}/${argv[0]}" "${argv[@]:1}" || rc=$?
  printf 'END %s %s %s %s\n' "$host" "$command_name" "$subcommand" "$item_rel" >> "$log"
  exit "$rc"
fi
cat > /dev/null
printf 'START %s %s %s %s\n' "$host" "$command_name" "$subcommand" "$item_rel" >> "$log"
case "$command_name:$subcommand" in
  fm-remote-secondmate-control.sh:sync)
    if [ "$host" = "${FM_FAKE_SYNC_HANG_HOST:-none}" ]; then
      sleep 120
    fi
    printf 'END %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
    [ "${FM_FAKE_SYNC_UNKNOWN:-0}" != 1 ] || exit 255
    printf 'current: test\n'
    exit 0
    ;;
  fm-remote-secondmate-control.sh:state) printf 'END %s\n' "$host" >> "$log"; printf 'alive\n'; exit 0 ;;
  fm-remote-secondmate-control.sh:route) printf 'END %s\n' "$host" >> "$log"; printf 'backend=herdr\n'; exit 0 ;;
  fm-remote-inherit.sh:generation)
    sleep "${FM_FAKE_QUERY_SLEEP:-0}"
    printf 'END %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
    printf '0\n'
    exit 0
    ;;
  fm-remote-inherit.sh:*)
    if [ "$item_rel" = "${FM_FAKE_ITEM_UNKNOWN:-none}" ]; then
      sleep 0.2
      exit 255
    fi
    # The failing item answers at once, so it settles before any sibling.
    if [ "$item_rel" = "${FM_FAKE_ITEM_FAIL:-none}" ]; then
      printf 'END %s %s %s %s\n' "$host" "$command_name" "$subcommand" "$item_rel" >> "$log"
      printf 'error: synthetic refusal of %s\n' "$item_rel" >&2
      exit 1
    fi
    sleep "${FM_FAKE_ITEM_SLEEP:-0}"
    printf 'END %s %s %s %s\n' "$host" "$command_name" "$subcommand" "$item_rel" >> "$log"
    if [ "$item_rel" = "${FM_FAKE_ITEM_PUSHED:-none}" ]; then
      printf 'pushed: %s\n' "$item_rel"
      exit 0
    fi
    printf 'unchanged: %s\n' "$item_rel"
    exit 0
    ;;
esac
printf 'END %s %s %s\n' "$host" "$command_name" "$subcommand" >> "$log"
exit 0
SH
  chmod +x "$fakebin/fake-ssh"
}

# convergence_fixture <dir> <mate:host>...: a primary checkout and a home whose
# registry records each mate as a remote route. Sets CF_HOME, CF_PRIMARY,
# CF_FAKEBIN, and CF_LOG.
convergence_fixture() {
  local dir=$1 spec id host
  shift
  CF_HOME="$dir/home"
  CF_PRIMARY="$dir/primary"
  mkdir -p "$CF_HOME/state" "$CF_HOME/data" "$CF_HOME/config" "$CF_HOME/projects" "$CF_PRIMARY"
  git init -q -b main "$CF_PRIMARY"
  cp -R "$ROOT/bin" "$CF_PRIMARY/bin"
  printf 'test primary\n' > "$CF_PRIMARY/AGENTS.md"
  git -C "$CF_PRIMARY" add AGENTS.md bin
  git -C "$CF_PRIMARY" commit -qm 'seed primary default branch'
  CF_FAKEBIN=$(fm_fakebin "$dir")
  fm_fake_exit0 "$CF_FAKEBIN" gh treehouse tmux node
  CF_LOG="$dir/remote.log"
  : > "$CF_LOG"
  install_item_ssh "$CF_FAKEBIN"
  : > "$CF_HOME/data/secondmates.md"
  for spec in "$@"; do
    id=${spec%%:*}
    host=${spec#*:}
    mkdir -p "$dir/remote/$id/root" "$dir/remote/$id/home"
    write_remote_registry_line "$CF_HOME/data/secondmates.md" "$id" "$host" "$dir/remote/$id/root" "$dir/remote/$id/home"
    fm_write_secondmate_meta "$CF_HOME/state/$id.meta" "$dir/remote/$id/home"
    printf 'remote_host=%s\n' "$host" >> "$CF_HOME/state/$id.meta"
  done
}

run_inherit_push() {  # <id> <generation> -> stdout+stderr; status of the push
  PATH="$CF_FAKEBIN:$BASE_PATH" \
    FM_HOME="$CF_HOME" \
    FM_ROOT_OVERRIDE="$CF_PRIMARY" \
    FM_SSH_BIN="$CF_FAKEBIN/fake-ssh" \
    FM_FAKE_SSH_LOG="$CF_LOG" \
    FM_INHERITABLE_CONFIG='item-a item-b item-c item-d item-e item-f' \
    "$ROOT/bin/fm-remote-inherit-push.sh" "$@" 2>&1
}

max_inherit_overlap() {  # <log>: the most inheritance items in flight at once
  awk '
    $1 == "START" && $3 == "fm-remote-inherit.sh" { n++; if (n > max) max = n }
    $1 == "END" && $3 == "fm-remote-inherit.sh" { n-- }
    END { print max + 0 }
  ' "$1"
}

test_inherit_push_overlaps_items_and_replays_in_order() {
  local out rc order
  convergence_fixture "$TMP_ROOT/push-overlap" sm:host-sm
  out=$(FM_FAKE_ITEM_SLEEP=0.4 run_inherit_push sm 1); rc=$?
  expect_code 0 "$rc" "a clean push should succeed: $out"
  [ "$(max_inherit_overlap "$CF_LOG")" -ge 2 ] \
    || fail "inheritance items did not overlap"$'\n'"$(cat "$CF_LOG")"
  [ "$(max_inherit_overlap "$CF_LOG")" -le 4 ] \
    || fail "more than the default four inheritance items were in flight"$'\n'"$(cat "$CF_LOG")"
  order=$(printf '%s\n' "$out" | sed -n 's/^unchanged: //p' | tr '\n' ' ')
  [ "$order" = "config/item-a config/item-b config/item-c config/item-d config/item-e config/item-f data/captain-shared.md " ] \
    || fail "the push output was not replayed in allowlist order: $order"$'\n'"$out"

  : > "$CF_LOG"
  out=$(FM_FAKE_ITEM_SLEEP=0.2 FM_REMOTE_INHERIT_PUSH_JOBS=1 run_inherit_push sm 2); rc=$?
  expect_code 0 "$rc" "a one-at-a-time push should succeed: $out"
  [ "$(max_inherit_overlap "$CF_LOG")" -eq 1 ] \
    || fail "FM_REMOTE_INHERIT_PUSH_JOBS=1 must send one item at a time"$'\n'"$(cat "$CF_LOG")"
  pass "remote inheritance push: items overlap up to the bound and replay in allowlist order"
}

test_inherit_push_failure_stops_new_sends() {
  local out rc
  convergence_fixture "$TMP_ROOT/push-failure" sm:host-sm
  out=$(FM_FAKE_ITEM_FAIL=config/item-c FM_REMOTE_INHERIT_PUSH_JOBS=1 run_inherit_push sm 1); rc=$?
  [ "$rc" -ne 0 ] || fail "a failed item must fail the push: $out"
  assert_contains "$out" "error: synthetic refusal of config/item-c" "the failed item's own error must be reported"
  assert_contains "$out" "unchanged: config/item-b" "items sent before the failure are still reported"
  if grep -q 'START .* config/item-d' "$CF_LOG"; then
    fail "an item after the failed one was still sent"$'\n'"$(cat "$CF_LOG")"
  fi
  assert_not_contains "$out" "config/item-d" "no item after the failure may be reported as sent"

  : > "$CF_LOG"
  out=$(FM_FAKE_ITEM_FAIL=config/item-a FM_FAKE_ITEM_SLEEP=2 run_inherit_push sm 2); rc=$?
  [ "$rc" -ne 0 ] || fail "a failed first item must fail a concurrent push: $out"
  if grep -q 'START .* data/captain-shared.md' "$CF_LOG"; then
    fail "a concurrent push kept starting items after the first item failed"$'\n'"$(cat "$CF_LOG")"
  fi
  pass "remote inheritance push: a failed item fails the push and no later item is started"
}

# An older remote code root declares fewer items. The real receiver runs with
# that older allowlist, so its refusal is the receiver's own words.
run_inherit_push_to_older_receiver() {  # <id> <generation>
  FM_FAKE_OLDER_RECEIVER_CONFIG='item-a item-b item-d item-e item-f' \
    FM_FAKE_RECEIVER_BIN="$ROOT/bin" \
    FM_REMOTE_INHERIT_PUSH_JOBS=1 \
    run_inherit_push "$@"
}

test_inherit_push_older_receiver_absent_item_is_unchanged() {
  local out rc remote_home
  convergence_fixture "$TMP_ROOT/push-older-absent" sm:host-sm
  remote_home="$TMP_ROOT/push-older-absent/remote/sm/home"
  printf 'first\n' > "$CF_HOME/config/item-a"
  printf 'last\n' > "$CF_HOME/config/item-f"
  out=$(run_inherit_push_to_older_receiver sm 1); rc=$?
  expect_code 0 "$rc" "an older receiver's refusal of an absent item it does not declare must not fail the push: $out"
  assert_contains "$out" "unchanged: config/item-c" "the undeclared absent item reads as unchanged"
  assert_not_contains "$out" "error:" "the older receiver's refusal of an absent item is not reported as an error"
  assert_contains "$out" "pushed: config/item-f" "items after the undeclared one are still sent"
  assert_contains "$out" "unchanged: data/captain-shared.md" "the shared captain file is still converged"
  [ "$(cat "$remote_home/config/item-f")" = last ] \
    || fail "an item after the undeclared one did not land in the remote home"
  assert_absent "$remote_home/config/item-c" "the older receiver must not gain the undeclared item"

  : > "$CF_LOG"
  printf 'present\n' > "$CF_HOME/config/item-c"
  out=$(run_inherit_push_to_older_receiver sm 2); rc=$?
  expect_code 1 "$rc" "an older receiver's refusal of a present item must still fail the push: $out"
  assert_contains "$out" "error: path is not inherited material: config/item-c" "the refusal of a present item is reported"
  if grep -q 'START .* config/item-d' "$CF_LOG"; then
    fail "an item after the refused present item was still sent"$'\n'"$(cat "$CF_LOG")"
  fi
  pass "remote inheritance push: an older receiver's refusal counts as unchanged only for an absent item"
}

test_inherit_push_local_refusal_sends_nothing() {
  local out rc
  convergence_fixture "$TMP_ROOT/push-refusal" sm:host-sm
  # item-a is ordinary and comes first; only item-e is unsafe.
  printf 'local\n' > "$CF_HOME/config/item-a"
  printf 'local\n' > "$CF_HOME/config/item-e"
  ln "$CF_HOME/config/item-e" "$TMP_ROOT/push-refusal/item-e.extra-link"
  out=$(run_inherit_push sm 1); rc=$?
  [ "$rc" -ne 0 ] || fail "a hardlinked source must refuse the push: $out"
  assert_contains "$out" "inherited source is hardlinked" "the refusal names the unsafe source"
  [ ! -s "$CF_LOG" ] || fail "a local refusal must send nothing, even items before it"$'\n'"$(cat "$CF_LOG")"
  pass "remote inheritance push: a local refusal is decided before any item is sent"
}

test_convergence_budget_isolates_a_hung_mate() {
  local out start elapsed
  convergence_fixture "$TMP_ROOT/convergence-budget" alpha:host-alpha bravo:host-bravo
  start=$(date +%s)
  out=$(
    PATH="$CF_FAKEBIN:$BASE_PATH" \
    FM_HOME="$CF_HOME" \
    FM_ROOT_OVERRIDE="$CF_PRIMARY" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_SSH_BIN="$CF_FAKEBIN/fake-ssh" \
    FM_FAKE_SSH_LOG="$CF_LOG" \
    FM_FAKE_SYNC_HANG_HOST=host-alpha \
    FM_SECONDMATE_CONVERGENCE_TIMEOUT=15 \
    FM_INHERITABLE_CONFIG='item-a' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -lt 90 ] || fail "a hung mate held the network phase for ${elapsed}s past its 15s budget"$'\n'"$out"
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate alpha: skipped: remote tracked-file sync failed on host-alpha: no answer within the 15s per-mate convergence budget" \
    "the hung mate must be reported as its own skip"
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate alpha: skipped: remote inheritance failed on host-alpha: no answer within the 15s per-mate convergence budget" \
    "an exhausted budget skips the hung mate's inheritance push too"
  assert_not_contains "$out" "SECONDMATE_SYNC: secondmate bravo:" "the healthy mate must converge without a skip"
  grep -q 'START host-bravo fm-remote-inherit.sh' "$CF_LOG" \
    || fail "the healthy mate's inheritance push did not run"$'\n'"$(cat "$CF_LOG")"
  [ -f "$CF_HOME/state/.secondmate-nudge-pending/alpha.pending" ] \
    || fail "the hung mate's retry marker must survive so the next session start retries it"
  assert_grep 'owed=1' "$CF_HOME/state/.secondmate-nudge-pending/alpha.pending" \
    "a step cut off by the budget may have changed the home, so the re-read must stay owed"
  [ ! -f "$CF_HOME/state/.secondmate-nudge-pending/bravo.pending" ] \
    || fail "the converged mate's retry marker must be cleared"
  pass "per-mate convergence budget: a hung host is that mate's skip, keeps its retry marker, and does not hold the others"
}

test_partial_push_failure_keeps_the_reread_owed() {
  local out
  convergence_fixture "$TMP_ROOT/partial-push-owed" alpha:host-alpha
  out=$(
    PATH="$CF_FAKEBIN:$BASE_PATH" \
    FM_HOME="$CF_HOME" \
    FM_ROOT_OVERRIDE="$CF_PRIMARY" \
    FM_BOOTSTRAP_NETWORK=only \
    FM_SSH_BIN="$CF_FAKEBIN/fake-ssh" \
    FM_FAKE_SSH_LOG="$CF_LOG" \
    FM_FAKE_ITEM_PUSHED=config/item-a \
    FM_FAKE_ITEM_FAIL=config/item-b \
    FM_REMOTE_INHERIT_PUSH_JOBS=1 \
    FM_INHERITABLE_CONFIG='item-a item-b' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
  )
  assert_contains "$out" \
    "SECONDMATE_SYNC: secondmate alpha: skipped: remote inheritance failed on host-alpha: error: synthetic refusal of config/item-b" \
    "the failed push must be reported with its own error"
  assert_grep 'owed=1' "$CF_HOME/state/.secondmate-nudge-pending/alpha.pending" \
    "an item the failed push already applied changed the home, so the re-read must stay owed"
  pass "a push that fails after applying an item keeps the mate's re-read owed"
}

run_nudge_convergence() {
  PATH="$CF_FAKEBIN:$BASE_PATH" \
    FM_HOME="$CF_HOME" FM_ROOT_OVERRIDE="$CF_PRIMARY" \
    FM_BOOTSTRAP_NETWORK=only FM_SSH_BIN="$CF_FAKEBIN/fake-ssh" \
    FM_FAKE_SSH_LOG="$CF_LOG" FM_INHERITABLE_CONFIG='item-a item-b' \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_SEND_SETTLE=0 \
    FM_BOOTSTRAP_VERBOSE_FACTS=1 \
    "$ROOT/bin/$1" 2>&1
}

assert_owed_reread_survives_unchanged_retry() {  # <script> <why>
  local script=$1 why=$2 marker out
  marker="$CF_HOME/state/.secondmate-nudge-pending/sm.pending"
  assert_grep 'owed=1' "$marker" "$why"
  out=$(run_nudge_convergence "$script")
  if [ "$script" = fm-config-push.sh ]; then
    assert_contains "$out" 'config-reread:' "unchanged retry must deliver the owed reread: $out"
  else
    case "$out" in
      *NUDGE_SECONDMATES*) ;;
      *'BOOTSTRAP_INFO: nudged remote fm-sm'*) ;;
      *) fail "unchanged retry must attempt the owed reread: $out" ;;
    esac
  fi
}

test_config_push_partial_failure_keeps_the_reread_owed() {
  local out rc
  convergence_fixture "$TMP_ROOT/config-push-partial-owed" sm:host-sm
  out=$(FM_REMOTE_INHERIT_PUSH_JOBS=1 FM_FAKE_ITEM_PUSHED=config/item-a \
    FM_FAKE_ITEM_FAIL=config/item-b run_nudge_convergence fm-config-push.sh); rc=$?
  expect_code 1 "$rc" "a push that fails after applying an item must fail: $out"
  assert_contains "$out" 'pushed: config/item-a' "the applied item must still be reported: $out"
  assert_owed_reread_survives_unchanged_retry fm-config-push.sh \
    "an item the failed config-push already applied changed the home, so the re-read must stay owed"
  pass "config-push: a push that fails after applying an item keeps the mate's re-read owed"
}

test_unknown_completion_keeps_the_reread_owed() {
  local out rc
  convergence_fixture "$TMP_ROOT/bootstrap-sync-unknown" sm:host-sm
  out=$(FM_FAKE_SYNC_UNKNOWN=1 run_nudge_convergence fm-bootstrap.sh); rc=$?
  assert_owed_reread_survives_unchanged_retry fm-bootstrap.sh \
    "an unknown-completion sync must keep the re-read owed: $out"

  convergence_fixture "$TMP_ROOT/bootstrap-push-unknown" sm:host-sm
  out=$(FM_FAKE_ITEM_UNKNOWN=config/item-a run_nudge_convergence fm-bootstrap.sh); rc=$?
  assert_owed_reread_survives_unchanged_retry fm-bootstrap.sh \
    "an unknown-completion push must keep the re-read owed: $out"

  convergence_fixture "$TMP_ROOT/config-push-unknown" sm:host-sm
  out=$(FM_FAKE_ITEM_UNKNOWN=config/item-a run_nudge_convergence fm-config-push.sh); rc=$?
  expect_code 1 "$rc" "config-push must report unknown completion as failure: $out"
  assert_owed_reread_survives_unchanged_retry fm-config-push.sh \
    "an unknown-completion config-push must keep the re-read owed: $out"
  pass "unknown-completion sync or push keeps the mate's re-read owed across an unchanged retry"
}

test_parallel_unknown_completion_overrides_known_failure() {
  local out rc
  convergence_fixture "$TMP_ROOT/mixed-failure" sm:host-sm
  out=$(FM_FAKE_ITEM_UNKNOWN=config/item-b FM_FAKE_ITEM_SLEEP=1 \
    FM_FAKE_ITEM_FAIL=config/item-a run_inherit_push sm 1); rc=$?
  expect_code 255 "$rc" "unknown completion must survive another item's refusal: $out"
  pass "parallel push preserves unknown completion status"
}

# The startup network bound stops its stage the way `timeout -k 1` does: TERM to
# the stage's process group, then KILL one second later. The remote call itself
# runs in its own timed process group, so the stage dies while that call is
# still in flight and may yet change the home.
test_kill_during_remote_call_keeps_the_reread_owed() {
  local script pid marker waited started pg own_pg
  for script in fm-bootstrap.sh fm-config-push.sh; do
    convergence_fixture "$TMP_ROOT/kill-$script" sm:host-sm
    marker="$CF_HOME/state/.secondmate-nudge-pending/sm.pending"
    if [ "$script" = fm-bootstrap.sh ]; then
      started='fm-remote-secondmate-control.sh sync'
    else
      started='^START host-sm fm-remote-inherit[.]sh (put|absent) '
    fi
    set -m
    PATH="$CF_FAKEBIN:$BASE_PATH" \
      FM_HOME="$CF_HOME" FM_ROOT_OVERRIDE="$CF_PRIMARY" \
      FM_BOOTSTRAP_NETWORK=only FM_SSH_BIN="$CF_FAKEBIN/fake-ssh" \
      FM_FAKE_SSH_LOG="$CF_LOG" FM_INHERITABLE_CONFIG='item-a item-b' \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_SEND_SETTLE=0 \
      FM_BOOTSTRAP_VERBOSE_FACTS=1 \
      FM_FAKE_SYNC_HANG_HOST=host-sm FM_FAKE_ITEM_SLEEP=120 FM_FAKE_QUERY_SLEEP=2 \
      "$ROOT/bin/$script" >/dev/null 2>&1 &
    pid=$!
    set +m
    waited=0
    while ! grep -Eq "$started" "$CF_LOG" && [ "$waited" -lt 200 ]; do
      sleep 0.05
      waited=$((waited + 1))
    done
    grep -Eq "$started" "$CF_LOG" \
      || fail "$script never started a remote mutation"$'\n'"$(cat "$CF_LOG")"
    if [ "$script" = fm-config-push.sh ]; then
      grep -Eq '^START host-sm fm-remote-inherit[.]sh (put|absent) ' "$CF_LOG" \
        || fail "config-push kill was triggered by the query before any payload write"$'\n'"$(cat "$CF_LOG")"
    fi
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    sleep 1
    kill -KILL -- "-$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    own_pg=$(ps -o pgid= -p $$ | tr -d ' ')
    for pg in $(ps -eo pgid=,args= | awk -v f="$CF_FAKEBIN/fake-ssh" 'index($0, f) { print $1 }' | sort -u); do
      [ "$pg" = "$own_pg" ] || kill -KILL -- "-$pg" 2>/dev/null || true
    done
    assert_grep 'owed=1' "$marker" \
      "$script killed mid-mutation must keep the re-read owed"
    assert_owed_reread_survives_unchanged_retry "$script" \
      "$script killed mid-mutation must keep the re-read owed"
  done
  pass "a kill during the remote call keeps the mate's re-read owed"
}

test_remote_probe_scheduling_keeps_per_mate_lines
test_deferred_stage_completes_serial_mates_and_fleet_sync
test_deferred_stage_many_clones_keep_room_for_mates
test_deferred_stage_stops_a_slow_remote_probe_before_the_reserve
test_deferred_stage_never_relaunches_at_defaults
test_deferred_stage_never_relaunches_with_ample_room
test_deferred_handoff_reports_a_pending_receiver_wake
test_deferred_handoff_reports_a_stopped_receiver_wake_resume
test_deferred_handoff_admitted_resume_within_room_is_not_reported_stopped
test_remote_inheritance_failure_names_its_own_error_not_an_unchanged_item
test_inherit_push_overlaps_items_and_replays_in_order
test_inherit_push_failure_stops_new_sends
test_inherit_push_older_receiver_absent_item_is_unchanged
test_inherit_push_local_refusal_sends_nothing
test_convergence_budget_isolates_a_hung_mate
test_partial_push_failure_keeps_the_reread_owed
test_config_push_partial_failure_keeps_the_reread_owed
test_unknown_completion_keeps_the_reread_owed
test_parallel_unknown_completion_overrides_known_failure
test_kill_during_remote_call_keeps_the_reread_owed
echo "# all fm-bootstrap-network-parallel tests passed"
