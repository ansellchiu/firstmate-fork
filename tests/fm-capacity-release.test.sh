#!/usr/bin/env bash
# Behavior tests for releasing a verified-inactive worker's project-capacity
# place while the task keeps everything it owns, and for taking the place back
# before any resume (bin/fm-capacity-release.sh owns which waits release;
# bin/fm-project-capacity-lib.sh owns the record, its count-time proof, and
# admission).
#
# Every case runs against isolated fixtures: a real project clone with an
# origin, real git worktrees for every held task, a fake tmux and treehouse
# that log every call, Claude hook busy records, and a fake crew-state reader
# whose answer each case sets per task. Admission is judged through the real
# bin/fm-spawn.sh and bin/fm-send.sh, and by what each command left behind.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
SEND="$ROOT/bin/fm-send.sh"
RELEASE="$ROOT/bin/fm-capacity-release.sh"
TMP_ROOT=$(fm_test_tmproot fm-capacity-release)
DEFER_EXIT=75

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise capacity release.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin id
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state" "$case_dir/home/config" "$case_dir/home/data" "$case_dir/home/projects"
  touch "$case_dir/home/state/.last-watcher-beat"
  printf '%s\n' codex > "$case_dir/home/config/crew-harness"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  : > "$case_dir/calls.log.window"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
case "$*" in
  *"#{pane_current_path}"*)
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      : > "$FM_FAKE_HOLD.reached"
      i=0
      while [ ! -f "$FM_FAKE_HOLD.release" ]; do
        i=$((i + 1))
        [ "$i" -lt 400 ] || exit 1
        sleep 0.05
      done
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "$*" in
  *"#{pane_tty}"*) printf '/dev/ttysfake\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) cat "$window_file" ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
esac
exit 0
SH
  # Every fake pane's foreground is a bare shell: no agent is running in it.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" -t ttysfake "*) echo "1 1 1 zsh"; exit 0 ;;
  *" -p 1 "*) echo "zsh"; exit 0 ;;
esac
exec /bin/ps "$@"
SH
  chmod +x "$fakebin/ps"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  cat > "$fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
cat "$case_dir/crew.\$1" 2>/dev/null || echo 'state: unknown · source: none · no fixture'
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse" "$fakebin/fm-crew-state.sh"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  for id in "$@"; do write_brief "$case_dir/home" "$id"; done
  printf '%s\n' "$case_dir"
}

declare_capacity() {  # <case-dir> <line>...
  local case_dir=$1
  shift
  printf '%s\n' "$@" > "$case_dir/home/config/project-capacity"
}

# A worker already on the project, in its own real worktree, with an idle
# Claude agent, a status log ending in <status-line>, and <crew-line> as what
# the crew-state reader reports for it.
write_worker() {  # <case-dir> <id> <status-line> <crew-line>
  local case_dir=$1 id=$2 home="$1/home" wt="$1/wt-$2"
  write_brief "$home" "$id"
  git -C "$case_dir/project" worktree add --quiet -b "fm/$id" "$wt"
  printf 'work for %s\n' "$id" > "$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit --quiet -m "work for $id"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$case_dir/project" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "yolo=off" "branch=fm/$id" "spawn_gen=s-$id"
  printf 'fm-%s\n' "$id" >> "$case_dir/calls.log.window"
  set_busy "$case_dir" "$id" idle
  printf '%s\n' "$3" > "$home/state/$id.status"
  printf '%s\n' "$4" > "$case_dir/crew.$id"
}

set_busy() {  # <case-dir> <id> <idle|busy>
  local event=Stop
  [ "$3" = idle ] || event=UserPromptSubmit
  printf 'gen-%s\n' "$2" > "$1/home/state/$2.busy-gen"
  printf 'v1 gen=gen-%s seq=3 state=%s source=claude-hook event=%s ts=%s\n' "$2" "$3" "$event" "$(date +%s)" \
    > "$1/home/state/$2.busy-state"
}

run_release() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_CAPACITY_RELEASE_CREW_STATE_BIN="$case_dir/fakebin/fm-crew-state.sh" \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$RELEASE" "$@" 2>&1
}

run_spawn() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  if [ -z "$pane" ]; then
    git -C "$case_dir/project" worktree add --quiet -b "wt-$id" "$case_dir/new-$id"
    pane="$case_dir/new-$id"
  fi
  FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$id" "$case_dir/project" --mode no-mistakes --yolo off 2>&1
}

run_send() {  # <case-dir> <id> <text>
  local case_dir=$1
  FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    TMUX="fake,1,0" FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$SEND" "$2" "$3" 2>&1
}

inbox_count() {  # <case-dir> <id>
  find "$1/home/state/$2.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '
}

# Everything the task owns, which a release and a reacquire must leave alone.
assert_task_preserved() {  # <case-dir> <id> <status-before>
  local case_dir=$1 id=$2
  assert_present "$case_dir/home/state/$id.meta" "$id lost its task record"
  assert_present "$case_dir/wt-$id/work.txt" "$id lost its worktree"
  git -C "$case_dir/project" rev-parse --verify -q "refs/heads/fm/$id" >/dev/null ||
    fail "$id lost its branch"
  assert_equals "$3" "$(cat "$case_dir/home/state/$id.status")" "$id's status log and open decisions changed"
  assert_present "$case_dir/home/data/$id/brief.md" "$id lost its brief"
}

DONE_LINE='done [at=1]: local branch fm/x ready'
DONE_CREW='state: done · source: status-log · local branch ready'
DECISION_LINE='needs-decision [at=1] [key=pick-db]: choose sqlite or postgres'
DECISION_CREW='state: parked · source: status-log · needs-decision: choose sqlite or postgres'
SETUP_LINE='paused [at=1]: waiting for the captain to finish a login at the terminal'
SETUP_CREW='state: paused · source: status-log · attended setup'
CI_LINE='paused [wait=job] [at=1]: no-mistakes run waiting on CI'
CI_CREW='state: working · source: run-step · ci: waiting on checks'

# --- cases ------------------------------------------------------------------

# The reported incident: four places held by a finished local branch, an
# attended setup wait, and two CI waits. Only the finished branch is proven
# unable to resume without Firstmate, so it alone releases, which admits
# exactly one more worker; the other three keep their places.
test_four_waits_release_only_the_provably_inactive_one() {
  local case_dir out rc=0 before
  case_dir=$(make_case four-waits new-a new-b)
  declare_capacity "$case_dir" "project 4"
  write_worker "$case_dir" local-done "$DONE_LINE" "$DONE_CREW"
  write_worker "$case_dir" setup-wait "$SETUP_LINE" "$SETUP_CREW"
  write_worker "$case_dir" ci-a "$CI_LINE" "$CI_CREW"
  write_worker "$case_dir" ci-b 'done [at=1]: implementation committed' "$CI_CREW"
  out=$(run_spawn "$case_dir" new-a "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the four-wait project admitted a fifth worker: $out"

  before=$(cat "$case_dir/home/state/local-done.status")
  rc=0
  out=$(run_release "$case_dir" release local-done) || rc=$?
  expect_code 0 "$rc" "the finished local branch was not released: $out"
  assert_contains "$out" "released local-done" "the release did not report its outcome"
  assert_task_preserved "$case_dir" local-done "$before"

  rc=0
  out=$(run_release "$case_dir" release setup-wait) || rc=$?
  expect_code 3 "$rc" "an attended setup wait was released: $out"
  assert_contains "$out" "resumes by itself" "the setup-wait refusal did not say why it stays counted"
  rc=0
  out=$(run_release "$case_dir" release ci-a) || rc=$?
  expect_code 3 "$rc" "a CI wait declared as the worker's job was released: $out"
  rc=0
  out=$(run_release "$case_dir" release ci-b) || rc=$?
  expect_code 3 "$rc" "a task with a validation run attributed to it was released: $out"
  assert_contains "$out" "validation is still in progress" "the active-validation refusal did not say why"
  for id in setup-wait ci-a ci-b; do
    assert_absent "$case_dir/home/state/$id.capacity-release" "a refused release left a record for $id"
  done

  rc=0
  out=$(run_spawn "$case_dir" new-a) || rc=$?
  expect_code 0 "$rc" "the released place did not admit a worker: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "one released place admitted two workers: $out"
  assert_contains "$out" "4 already hold a place" "the deferral did not count the four remaining holders"
  assert_not_contains "$out" "local-done" "the released task was still counted as a holder"
  pass "in the four-wait case only the finished local branch releases, and it frees exactly one place"
}

# A worker stopped on a decision releases; answering it takes the place back
# first, and while the project is full nothing is delivered and it stays
# released with its decision still open.
test_steering_a_released_worker_reacquires_its_place_first() {
  local case_dir out rc=0 before
  case_dir=$(make_case steer new-a)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" decision "$DECISION_LINE" "$DECISION_CREW"
  before=$(cat "$case_dir/home/state/decision.status")
  out=$(run_release "$case_dir" release decision) || rc=$?
  expect_code 0 "$rc" "a worker stopped on a decision was not released: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-a) || rc=$?
  expect_code 0 "$rc" "the released place did not admit a worker: $out"

  rc=0
  out=$(run_send "$case_dir" decision "use sqlite") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a steer to a released worker on a full project was delivered: $out"
  assert_equals 0 "$(inbox_count "$case_dir" decision)" "a deferred steer left a message in the inbox"
  assert_present "$case_dir/home/state/decision.capacity-release" "a deferred steer dropped the release"
  assert_task_preserved "$case_dir" decision "$before"

  rm -f "$case_dir/home/state/new-a.meta"
  rc=0
  out=$(run_send "$case_dir" decision "use sqlite") || rc=$?
  expect_code 0 "$rc" "a steer with a free place was not delivered: $out"
  assert_equals 1 "$(inbox_count "$case_dir" decision)" "the steer was not recorded in the inbox"
  assert_absent "$case_dir/home/state/decision.capacity-release" "the steer did not take the place back"
  pass "a steer takes a released worker's place back first, and defers without delivering while the project is full"
}

# Keys and typed text reach the endpoint directly, so they take the place back
# under the delivery lock too: on a full project no key is sent, and while any
# send holds that lock a release cannot land.
test_direct_sends_reacquire_under_the_delivery_lock() {
  local case_dir out rc=0 before holder
  case_dir=$(make_case direct new-a)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" decision "$DECISION_LINE" "$DECISION_CREW"
  out=$(run_release "$case_dir" release decision) || rc=$?
  expect_code 0 "$rc" "a worker stopped on a decision was not released: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-a) || rc=$?
  expect_code 0 "$rc" "the released place did not admit a worker: $out"
  before=$(wc -l < "$case_dir/calls.log")
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    TMUX="fake,1,0" FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$SEND" decision --key Enter 2>&1) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a key to a released worker on a full project was sent: $out"
  assert_not_contains "$(tail -n +"$((before + 1))" "$case_dir/calls.log")" "send-keys" \
    "a deferred key reached the endpoint"
  assert_present "$case_dir/home/state/decision.capacity-release" "a deferred key dropped the release"
  assert_absent "$case_dir/home/state/.decision.inbox-delivery.lock" "a deferred key left its delivery lock held"

  rm -f "$case_dir/home/state/new-a.meta"
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    TMUX="fake,1,0" FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$SEND" decision --key Enter 2>&1) || rc=$?
  expect_code 0 "$rc" "a key with a free place was not sent: $out"
  assert_contains "$(tail -n +"$((before + 1))" "$case_dir/calls.log")" "send-keys" \
    "the admitted key never reached the endpoint"
  assert_absent "$case_dir/home/state/decision.capacity-release" "the key did not take the place back"
  assert_absent "$case_dir/home/state/.decision.inbox-delivery.lock" "a sent key left its delivery lock held"

  # A send in flight holds the delivery lock; a release waits it out and refuses.
  sleep 30 &
  holder=$!
  mkdir "$case_dir/home/state/.decision.inbox-delivery.lock"
  printf '%s\n' "$holder" > "$case_dir/home/state/.decision.inbox-delivery.lock/pid"
  rc=0
  out=$(FM_TASK_INBOX_LOCK_WAIT_SECS=1 run_release "$case_dir" release decision) || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 3 "$rc" "a release landed while a send held the delivery lock: $out"
  assert_contains "$out" "delivery lock" "the refusal did not name the in-flight delivery"
  assert_absent "$case_dir/home/state/decision.capacity-release" "a refused release left a record"
  pass "keys take the place back under the delivery lock, and no release lands while a send holds it"
}

# A resume and a fresh spawn racing for the last place: whichever holds the
# shared project lock first wins, and the other never executes past capacity.
test_concurrent_resume_and_start_cannot_both_take_the_last_place() {
  local case_dir out rc=0 hold i wt
  case_dir=$(make_case race new-a new-b)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" parked "$DONE_LINE" "$DONE_CREW"
  out=$(run_release "$case_dir" release parked) || rc=$?
  expect_code 0 "$rc" "the parked worker was not released: $out"

  # The spawn holds the project lock past its count; the resume waits for it,
  # then finds the place taken.
  hold="$case_dir/hold"
  git -C "$case_dir/project" worktree add --quiet -b wt-new-a "$case_dir/new-new-a"
  wt="$case_dir/new-new-a"
  FM_FAKE_HOLD="$hold" run_spawn "$case_dir" new-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  run_release "$case_dir" reacquire parked --wait 30 > "$case_dir/r.out" 2>&1 &
  sleep 0.5
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned new-a" "the lock-holding spawn did not finish"
  assert_contains "$(cat "$case_dir/r.out")" "deferred: parked stays released" \
    "the racing resume took a place the spawn had already taken"
  assert_present "$case_dir/home/state/parked.capacity-release" "the deferred resume dropped the release"

  # The other order: the resume takes the place, and the spawn is deferred.
  rm -f "$case_dir/home/state/new-a.meta"
  rc=0
  out=$(run_release "$case_dir" reacquire parked) || rc=$?
  expect_code 0 "$rc" "the resume did not take the free place: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn took the place a resume had just taken: $out"
  assert_contains "$out" "1 already hold a place (parked)" "the spawn did not count the resumed worker"
  pass "a racing resume and spawn are admitted one at a time and never both take the last place"
}

# The release is durable evidence, not session memory: after a restart (agent
# endpoints gone, every reader a fresh process) it still frees the place, and
# it is taken back from the durable record alone.
test_release_survives_restart() {
  local case_dir out rc=0
  case_dir=$(make_case restart new-a new-b)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" parked "$DONE_LINE" "$DONE_CREW"
  out=$(run_release "$case_dir" release parked) || rc=$?
  expect_code 0 "$rc" "the parked worker was not released: $out"
  : > "$case_dir/calls.log.window"
  rm -f "$case_dir/home/state/parked.busy-state" "$case_dir/home/state/parked.busy-gen"
  assert_equals "parked released" "$(run_release "$case_dir" list | cut -d' ' -f1,2)" \
    "the release did not survive the restart"
  rc=0
  out=$(run_spawn "$case_dir" new-a) || rc=$?
  expect_code 0 "$rc" "the released place was lost across the restart: $out"
  rc=0
  out=$(run_release "$case_dir" reacquire parked) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the restarted worker resumed past capacity: $out"
  rm -f "$case_dir/home/state/new-a.meta"
  rc=0
  out=$(run_release "$case_dir" reacquire parked) || rc=$?
  expect_code 0 "$rc" "the restarted worker could not take its place back: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the reacquired place was not counted: $out"
  pass "a release survives a restart and is taken back from the durable record alone"
}

# Work an active or held validation run is doing keeps its place, whatever the
# status log says.
test_active_or_held_validation_keeps_its_place() {
  local case_dir out rc=0 crew
  case_dir=$(make_case validation)
  declare_capacity "$case_dir" "project 2"
  for crew in 'state: working · source: run-step · running: test' \
    'state: parked · source: run-step · awaiting_approval: 2 ask-user findings' \
    'state: done · source: run-step · checks-passed'; do
    rm -rf "$case_dir/wt-v" "$case_dir/home/state/v."*
    git -C "$case_dir/project" worktree prune
    git -C "$case_dir/project" branch -q -D fm/v 2>/dev/null || true
    write_worker "$case_dir" v "$DONE_LINE" "$crew"
    rc=0
    out=$(run_release "$case_dir" release v) || rc=$?
    expect_code 3 "$rc" "a task whose crew state reads '$crew' was released: $out"
    assert_contains "$out" "validation is still in progress" "the refusal did not name the validation run"
    assert_absent "$case_dir/home/state/v.capacity-release" "a refused release left a record"
  done
  pass "a task with an executing, gated, or finished validation run attributed to it keeps its place"
}

# Uncertain state never releases, and a release whose proof stops holding is
# counted again without any further step.
test_uncertain_state_stays_counted() {
  local case_dir out rc=0
  case_dir=$(make_case uncertain new-a)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" w 'working [at=1]: implementing' "$DONE_CREW"
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 3 "$rc" "a worker whose last report is working was released: $out"

  printf '%s\n' "$DONE_LINE" > "$case_dir/home/state/w.status"
  printf 'state: unknown · source: none · unreadable\n' > "$case_dir/crew.w"
  rc=0
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 3 "$rc" "an unknown crew state was released: $out"
  printf 'garbage\n' > "$case_dir/crew.w"
  rc=0
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 3 "$rc" "an unreadable crew state was released: $out"

  printf '%s\n' "$DONE_CREW" > "$case_dir/crew.w"
  set_busy "$case_dir" w busy
  rc=0
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 3 "$rc" "a busy agent was released: $out"
  assert_contains "$out" "not proven idle" "the busy refusal did not say why"
  set_busy "$case_dir" w idle
  mkdir -p "$case_dir/home/state/w.inbox"
  printf 'schema=1\n\nanswer\n' > "$case_dir/home/state/w.inbox/001.msg"
  rc=0
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 3 "$rc" "a worker with an unhandled instruction was released: $out"
  rm -f "$case_dir/home/state/w.inbox/001.msg"
  assert_absent "$case_dir/home/state/w.capacity-release" "a refused release left a record"

  # Each change to the proof makes the released task hold its place again.
  rc=0
  out=$(run_release "$case_dir" release w) || rc=$?
  expect_code 0 "$rc" "a proven-inactive worker was not released: $out"
  cp "$case_dir/home/state/w.capacity-release" "$case_dir/record"
  assert_counted_after "$case_dir" "status log changed" \
    "printf 'working [at=2]: resumed\n' >> '$case_dir/home/state/w.status'"
  assert_counted_after "$case_dir" "worktree changed" "printf 'edit\n' > '$case_dir/wt-w/scratch.txt'"
  assert_counted_after "$case_dir" "worktree changed" "printf 'edit\n' >> '$case_dir/wt-w/work.txt'"
  assert_counted_after "$case_dir" "worktree changed" \
    "git -C '$case_dir/wt-w' -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m more"
  assert_counted_after "$case_dir" "steering inbox" \
    "mkdir -p '$case_dir/home/state/w.inbox' && printf 'x\n' > '$case_dir/home/state/w.inbox/002.msg'"
  assert_counted_after "$case_dir" "agent or worktree was replaced" \
    "printf 'spawn_gen=s-relaunched\n' >> '$case_dir/home/state/w.meta'"
  assert_counted_after "$case_dir" "incomplete" "printf 'released_at=1\n' > '$case_dir/home/state/w.capacity-release'"
  pass "uncertain state never releases, and any change to a release's proof counts the task again"
}

# Runs <change> against a fresh copy of the w fixture's release and asserts the
# task is counted again with <why>, then puts the fixture back.
assert_counted_after() {  # <case-dir> <why> <change>
  local case_dir=$1 why=$2 change=$3 out rc=0 head
  head=$(git -C "$case_dir/wt-w" rev-parse HEAD)
  cp "$case_dir/home/state/w.status" "$case_dir/status.bak"
  cp "$case_dir/home/state/w.meta" "$case_dir/meta.bak"
  cp "$case_dir/record" "$case_dir/home/state/w.capacity-release"
  assert_equals "w released" "$(run_release "$case_dir" list | cut -d' ' -f1,2)" "the fixture was not released before: $why"
  eval "$change"
  out=$(run_release "$case_dir" list)
  assert_contains "$out" "w counted" "a release survived: $why"
  assert_contains "$out" "$why" "the list did not say why the task is counted ($why)"
  out=$(run_spawn "$case_dir" "new-a" "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a release whose proof failed ($why) still freed its place: $out"
  rm -rf "$case_dir/home/state/w.inbox" "$case_dir/wt-w/scratch.txt"
  git -C "$case_dir/wt-w" checkout -q -- work.txt
  git -C "$case_dir/wt-w" reset -q --hard "$head"
  cp "$case_dir/status.bak" "$case_dir/home/state/w.status"
  cp "$case_dir/meta.bak" "$case_dir/home/state/w.meta"
}

# A relaunch replaces a worker that already holds its place, so it is not
# normally counted, but a released worker must take its place back first: on a
# full project the relaunch is deferred before anything launches.
test_relaunching_a_released_worker_reacquires_its_place_first() {
  local case_dir out rc=0 before
  case_dir=$(make_case relaunch new-a)
  declare_capacity "$case_dir" "project 1"
  write_worker "$case_dir" parked "$DONE_LINE" "$DONE_CREW"
  out=$(run_release "$case_dir" release parked) || rc=$?
  expect_code 0 "$rc" "the parked worker was not released: $out"
  rc=0
  out=$(run_spawn "$case_dir" new-a) || rc=$?
  expect_code 0 "$rc" "the released place did not admit a worker: $out"
  before=$(wc -l < "$case_dir/calls.log")
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" "$SPAWN" parked --relaunch --harness claude 2>&1) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a released worker was relaunched on a full project: $out"
  assert_contains "$out" "deferred: task parked stays released and was not relaunched" \
    "the relaunch deferral did not say the task stays released"
  assert_present "$case_dir/home/state/parked.capacity-release" "the deferred relaunch dropped the release"
  assert_not_contains "$(tail -n +"$((before + 1))" "$case_dir/calls.log")" "new-window" \
    "the deferred relaunch opened a terminal"
  rm -f "$case_dir/home/state/new-a.meta"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" "$SPAWN" parked --relaunch --harness claude 2>&1) || true
  assert_not_contains "$out" "deferred:" "a relaunch with a free place was deferred"
  assert_absent "$case_dir/home/state/parked.capacity-release" "a relaunch with a free place did not take it back"
  pass "a relaunch takes a released worker's place back first and defers on a full project"
}

# Nothing that is not a local, pre-handoff worker releases.
test_only_pre_handoff_local_workers_release() {
  local case_dir out rc=0
  case_dir=$(make_case shapes)
  declare_capacity "$case_dir" "project 2"
  write_worker "$case_dir" pr "$DONE_LINE" "$DONE_CREW"
  printf 'pr=https://github.com/o/r/pull/7\n' >> "$case_dir/home/state/pr.meta"
  out=$(run_release "$case_dir" release pr) || rc=$?
  expect_code 3 "$rc" "a task with a recorded PR was released: $out"
  assert_contains "$out" "already holds no place" "the PR refusal did not say why"
  rc=0
  out=$(run_release "$case_dir" release nonexistent) || rc=$?
  expect_code 1 "$rc" "a missing task was released: $out"
  rc=0
  out=$(run_release "$case_dir" release '../x') || rc=$?
  expect_code 2 "$rc" "an invalid task id was accepted: $out"
  pass "a task with a recorded PR, a missing task, and an invalid id never release"
}

test_four_waits_release_only_the_provably_inactive_one
test_steering_a_released_worker_reacquires_its_place_first
test_direct_sends_reacquire_under_the_delivery_lock
test_concurrent_resume_and_start_cannot_both_take_the_last_place
test_release_survives_restart
test_active_or_held_validation_keeps_its_place
test_uncertain_state_stays_counted
test_relaunching_a_released_worker_reacquires_its_place_first
test_only_pre_handoff_local_workers_release
