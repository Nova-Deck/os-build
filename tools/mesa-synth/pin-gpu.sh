#!/bin/sh
# pin-gpu.sh <MHz> <command...>: run a command with the GPU devfreq pinned (min = max = MHz), then
# put the previous min/max back, also on failure or Ctrl-C. Only for benchmark runs the user asked for.
#
# min_freq / max_freq read back the EFFECTIVE range, PM QoS included: a fence-wait deadline boost
# (msm, 2x the clock for 50 ms) raises min_freq while it lasts. So the previous values are the
# lowest min and highest max over 300 ms, and the restore is read back after the boost the
# command's own last fence wait left has expired.
set -eu
D=$(ls -d /sys/class/devfreq/*gpu* | head -1)
HZ=$(( $1 * 1000000 )); shift
grep -qw "$HZ" "$D/available_frequencies" || { echo "pin-gpu: $HZ not in $(cat "$D/available_frequencies")" >&2; exit 2; }
OLD_MIN=$(cat "$D/min_freq"); OLD_MAX=$(cat "$D/max_freq")
for _ in 1 2 3 4 5; do
    sleep 0.06
    m=$(cat "$D/min_freq"); [ "$m" -lt "$OLD_MIN" ] && OLD_MIN=$m
    m=$(cat "$D/max_freq"); [ "$m" -gt "$OLD_MAX" ] && OLD_MAX=$m
done
restore() {
    echo "$OLD_MIN" > "$D/min_freq"; echo "$OLD_MAX" > "$D/max_freq"; sleep 0.1
    echo "pin-gpu: restored min $OLD_MIN max $OLD_MAX (reads $(cat "$D/min_freq") / $(cat "$D/max_freq"))"
}
trap restore EXIT INT TERM
echo "$HZ" > "$D/max_freq"; echo "$HZ" > "$D/min_freq"
echo "pin-gpu: pinned min $(cat "$D/min_freq") max $(cat "$D/max_freq") cur $(cat "$D/cur_freq")"
"$@"
