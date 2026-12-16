#!/usr/bin/env bash
# fm-startup-budget-lib.sh - shared bounds for the deferred startup network stage
# and the serial work it runs inside bin/fm-bootstrap.sh.
#
# Sourced, never executed.
#
# The stage serializes its potentially heavy operations with a one-second gap
# after each one, so its aggregate default deadline must cover every step it
# runs in sequence: the inactive-outcome scan, local and remote secondmate
# liveness with its SSH connect bounds, each remote mate's shared convergence
# budget, pending handoff routes, and the fleet-sync timeout. Explicit
# FM_STARTUP_NETWORK_TIMEOUT still overrides the derived aggregate, and the
# individual budget variables keep their existing owners and parsing rules.

fm_startup_ssh_connect_timeout() {
  local timeout=${FM_SSH_CONNECT_TIMEOUT:-15}
  case "$timeout" in ''|*[!0-9]*|0) timeout=15 ;; esac
  printf '%s' "$timeout"
}

fm_startup_convergence_budget() {
  local budget=${FM_SECONDMATE_CONVERGENCE_TIMEOUT:-75}
  case "$budget" in ''|*[!0-9]*|0) budget=75 ;; esac
  printf '%s' "$budget"
}

fm_startup_inactive_reconcile_budget() {
  local budget=${FM_INACTIVE_RECONCILE_BUDGET_SECS:-10}
  case "$budget" in ''|*[!0-9]*|0) budget=10 ;; esac
  [ "$budget" -le 30 ] || budget=30
  printf '%s' "$budget"
}

fm_startup_origin_backed_project_count() { # <projects-dir>
  local projects=$1 count=0 proj
  [ -d "$projects" ] || { printf '0'; return 0; }
  for proj in "$projects"/*; do
    [ -d "$proj" ] || continue
    git -C "$proj" rev-parse --git-dir >/dev/null 2>&1 || continue
    git -C "$proj" remote get-url origin >/dev/null 2>&1 || continue
    count=$((count + 1))
  done
  printf '%s' "$count"
}

fm_startup_fleet_sync_timeout() { # <projects-dir>
  local projects=$1 count timeout
  if [ -n "${FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT:-}" ]; then
    case "$FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT" in
      *[!0-9]*) printf '20' ;;
      *) printf '%s' "$FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT" ;;
    esac
    return 0
  fi
  count=$(fm_startup_origin_backed_project_count "$projects")
  timeout=$((5 + (3 * count)))
  [ "$timeout" -ge 20 ] || timeout=20
  printf '%s' "$timeout"
}

fm_startup_stage_budget() { # <state-dir> <data-dir> <projects-dir>
  local state=$1 data=$2 projects=$3
  local base=60 inactive fleet connect converge
  local remote_mates=0 local_mates=0 handoff_routes=0
  local meta file id seen_ids=' ' total
  if [ -d "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      grep -q '^kind=secondmate$' "$meta" 2>/dev/null || continue
      if grep -q '^remote_host=.' "$meta" 2>/dev/null; then
        remote_mates=$((remote_mates + 1))
      else
        local_mates=$((local_mates + 1))
      fi
    done
  fi
  if [ -d "$data/handoff" ]; then
    for file in "$data/handoff"/*.outbox.md; do
      [ -e "$file" ] || [ -L "$file" ] || continue
      id=$(basename "$file" .outbox.md)
      case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
      case "$seen_ids" in
        *" $id "*) ;;
        *) seen_ids="$seen_ids$id "; handoff_routes=$((handoff_routes + 1)) ;;
      esac
    done
  fi
  if [ -d "$state" ]; then
    for file in "$state"/.backlog-handoff-*.wake-pending; do
      [ -e "$file" ] || [ -L "$file" ] || continue
      id=$(basename "$file")
      id=${id#.backlog-handoff-}
      id=${id%.wake-pending}
      case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
      case "$seen_ids" in
        *" $id "*) ;;
        *) seen_ids="$seen_ids$id "; handoff_routes=$((handoff_routes + 1)) ;;
      esac
    done
  fi
  inactive=$(fm_startup_inactive_reconcile_budget)
  fleet=$(fm_startup_fleet_sync_timeout "$projects")
  connect=$(fm_startup_ssh_connect_timeout)
  converge=$(fm_startup_convergence_budget)
  total=$((base + inactive + 1 + fleet + 2))
  total=$((total + remote_mates * (3 * connect + converge + 2)))
  total=$((total + local_mates * 2))
  total=$((total + handoff_routes * (converge + 2 * connect + 1)))
  [ "$total" -ge 120 ] || total=120
  printf '%s' "$total"
}
