#!/bin/sh
# pin-gpu.sh <MHz> <command...>: run a command with the GPU devfreq pinned (min = max = MHz), then
# put the previous min/max back, also on failure or Ctrl-C. Only for benchmark runs the user asked for.
set -eu
D=$(ls -d /sys/class/devfreq/*gpu* | head -1)
HZ=$(( $1 * 1000000 )); shift
grep -qw "$HZ" "$D/available_frequencies" || { echo "pin-gpu: $HZ not in $(cat "$D/available_frequencies")" >&2; exit 2; }
OLD_MIN=$(cat "$D/min_freq"); OLD_MAX=$(cat "$D/max_freq")
restore() { echo "$OLD_MIN" > "$D/min_freq"; echo "$OLD_MAX" > "$D/max_freq"; echo "pin-gpu: restored min $(cat "$D/min_freq") max $(cat "$D/max_freq")"; }
trap restore EXIT INT TERM
echo "$HZ" > "$D/max_freq"; echo "$HZ" > "$D/min_freq"
echo "pin-gpu: pinned min $(cat "$D/min_freq") max $(cat "$D/max_freq") cur $(cat "$D/cur_freq")"
"$@"
