#!/usr/bin/env bash
# Stand-in for the session-start digest generator (not under test): prints an
# actionable or empty-queue digest the way the native Pi delivery injects it.
state=${FM_HOME:?}/state
printf 'startup-run %s\n' "$*" >> "$state/runner-calls"
if [ "$(cat "$state/queue-kind")" = actionable ]; then
  printf 'STARTUP_DIGEST session-start complete.\nWAKE QUEUE: 1 actionable wake\n[seq 7] scout-x: survey complete, ready for review\nWAKE_ACK_REQUIRED bin/fm-wake-drain.sh --ack-through 7\n'
else
  printf 'STARTUP_DIGEST session-start complete.\nWAKE QUEUE: empty\n'
fi
