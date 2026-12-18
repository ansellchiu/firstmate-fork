#!/usr/bin/env bash
# Exercise the watcher check through macOS command fixtures and a private home.
set -eu

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-host-pressure-check)
trap 'rm -rf "$tmp"' EXIT
export FM_HOME="$tmp/home"
export FM_PRESSURE_FIXTURE="$tmp/sample"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CHECK_INTERVAL
mkdir -p "$FM_HOME/state"
fakebin=$(fm_fakebin "$tmp")
export PATH="$fakebin:$PATH"
cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_PRESSURE_OS:-Darwin}"
SH
cat > "$fakebin/date" <<'SH'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then head -1 "$FM_PRESSURE_FIXTURE"; else exec /bin/date "$@"; fi
SH
cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
set -eu
read -r load pressure swap count cpu boot < <(tail -1 "$FM_PRESSURE_FIXTURE")
case "$*" in
  '-n hw.logicalcpu') echo 12 ;;
  '-n vm.loadavg') printf '{ %s 2.20 1.10 }\n' "$load" ;;
  '-n kern.memorystatus_vm_pressure_level') echo "$pressure" ;;
  '-n vm.swapusage') printf 'total = 9216.00M  used = %s.25M  free = 8000.00M  (encrypted)\n' "$swap" ;;
  '-n kern.boottime') printf '{ sec = %s, usec = 0 }\n' "$boot" ;;
  *) exit 1 ;;
esac
SH
cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -eu
read -r load pressure swap count cpu boot < <(tail -1 "$FM_PRESSURE_FIXTURE")
awk -v count="$count" -v cpu="$cpu" 'BEGIN {
  printf "  123 %s /lab/Core Audio\n", cpu
  for (i = 2; i <= count; i++) printf "%d 0.0 /lab/worker\n", 1000 + i
}'
SH
chmod +x "$fakebin/"*

observe() { # <epoch> <load> <pressure> <swap MiB> <process count> <CPU %> [boot epoch]
  printf '%s\n%s %s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" "$6" "${7:-100000}" > "$FM_PRESSURE_FIXTURE"
  "$ROOT/bin/fm-host-pressure-check.sh"
}

boot=100000
assert_equals "" "$(observe 100100 1.10 1 1000 500 2.0 "$boot")" "healthy baseline"
assert_equals "" "$(observe 100400 12.50 2 8300 620 230.5 "$boot")" "one high sample"
assert_equals "" "$(observe 100500 12.50 2 8300 620 230.5 "$boot")" "early repeat cannot confirm"
out=$(observe 100700 12.50 4 8500 640 245.5 "$boot")
assert_contains "$out" "load 12 (1 min, threshold 10)" "sustained host load"
assert_contains "$out" "CPU 245% (/lab/Core Audio, pid 123)" "sustained hot process"
assert_contains "$out" "memory pressure level 4" "kernel pressure"
assert_contains "$out" "swap 92% used" "swap saturation"
assert_contains "$out" "swap up 7500 MiB" "swap growth"
assert_contains "$out" "process count up 140 to 640" "process growth"
assert_equals "" "$(observe 101000 12.50 4 8500 650 241.0 "$boot")" "same sustained conditions stay quiet"
assert_equals "" "$(observe 101300 3.00 1 8200 660 1.0 "$boot")" "CPU and pressure recover while growth stays active"
assert_equals "" "$(observe 101600 3.00 2 8200 670 1.0 "$boot")" "pressure still needs a second sample"
out=$(observe 101900 3.00 2 8200 680 1.0 "$boot")
assert_equals "host-pressure: sustained memory pressure level 2" "$out" "only the recovered and renewed pressure condition fires"
assert_equals "" "$(observe 103200 13.00 4 8400 700 240.0 "$boot")" "stale sample gap breaks continuity and resets growth baselines"
assert_equals "" "$(observe 103500 13.00 4 8500 710 240.0 103300)" "reboot breaks continuity"
if observe 103800 bad 4 8500 710 240.0 103300 > "$tmp/out" 2> "$tmp/err"; then
  fail "malformed metrics unexpectedly succeeded"
fi
assert_equals "" "$(cat "$tmp/out")" "unavailable metrics are never a pressure wake"
out=$(observe 103800 13.00 4 8500 710 240.0 103300)
assert_contains "$out" "memory pressure level 4" "a failed read cannot consume the due sample"
assert_not_contains "$out" "process count up" "pre-reboot process baseline cannot leak into new boot"
assert_equals "" "$(FM_CHECK_INTERVAL=1800 observe 105600 3.00 1 9050 900 1.0 103300)" "longer watcher cadence still requires a second growth reading"
out=$(FM_CHECK_INTERVAL=1800 observe 107400 3.00 1 9200 940 1.0 103300)
assert_contains "$out" "swap up 700 MiB" "a configured slower watcher cadence retains the growth baseline"
assert_contains "$out" "process count up 230" "a configured slower watcher cadence retains the process baseline"
assert_equals "" "$(FM_PRESSURE_OS=Linux observe 104100 13.00 4 8500 710 240.0 103300)" "Linux check is quiet"
pass "host pressure warnings confirm persistence, deduplicate, and rearm per signal"
