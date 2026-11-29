#!/bin/sh
# gpu-busy.sh <cmdline-substring> [seconds] [label]
#
# GPU time a running game used over a window, from its DRM fdinfo (drm-engine-gpu, deduplicated by
# drm-client-id), plus the GPU clock sampled once a second. At a fixed frame cap, less GPU time over
# the same window is less GPU work per frame. A game that cannot reach the cap reads over 100%
# (overlapping submits are each counted): use the game's own frame rate there. Read-only.
set -eu
pat=$1
secs=${2:-30}
label=${3:-run}
D=$(ls -d /sys/class/devfreq/*gpu* | head -1)

pid=""
for p in /proc/[0-9]*; do
    tr "\0" " " < "$p/cmdline" 2>/dev/null | grep -qF -- "$pat" || continue
    grep -qs '^drm-engine-gpu' "$p"/fdinfo/* 2>/dev/null || continue
    pid=${p#/proc/}
    break
done
[ -n "$pid" ] || { echo "gpu-busy: no process matching '$pat' with a DRM fd" >&2; exit 2; }

sample() {
    for f in /proc/"$pid"/fdinfo/*; do
        awk '/^drm-client-id:/{c=$2} /^drm-engine-gpu:/{e=$2} END{if (c != "") print c, e}' "$f" 2>/dev/null
    done | sort -u -k1,1 | awk '{s += $2} END{printf "%d\n", s}'
}

b0=$(sample)
fsum=0
i=0
while [ "$i" -lt "$secs" ]; do
    sleep 1
    fsum=$((fsum + $(cat "$D/cur_freq") / 1000000))
    i=$((i + 1))
done
b1=$(sample)
awk -v l="$label" -v p="$pid" -v d="$((b1 - b0))" -v s="$secs" -v f="$((fsum / secs))" \
    'BEGIN{printf "%s pid %s: GPU busy %.2f%% (%.1f ms/s) over %ds, mean clock %d MHz\n", l, p, 100*d/(s*1e9), d/(s*1e6), s, f}'
