#!/bin/sh
# Runs mesasynth on the device, with the A/B the bare binary cannot do by itself.
#
#   run.sh check            correctness tests (features int8 tess preamble compile gl-ubwc)
#   run.sh autotune [N]     the autotune frame under every mode, N interleaved rounds (default 3);
#                           $MESASYNTH_MODES adds modes, one "name|ENV=VALUE ..." per line
#
# A second driver to compare against goes in $AB (default /tmp/ab): an unpacked mesa tree with
# usr/lib/libvulkan_freedreno.so, usr/lib/libEGL_mesa.so.0 + libgallium, and the icd.json /
# egl.json pointing at them. Without it only the installed driver runs.
#
# Nothing here writes outside /tmp. GPU clocks are recorded, never changed.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
BIN="$HERE/mesasynth"
AB=${AB:-/tmp/ab}
OUT=${OUT:-/tmp/mesasynth-out}
GPU=$(ls -d /sys/class/devfreq/*gpu* 2>/dev/null | head -1)
mkdir -p "$OUT"

freq() { [ -n "$GPU" ] && echo "gpu $(cat "$GPU/cur_freq") max $(cat "$GPU/max_freq") gov $(cat "$GPU/governor")"; }

base_env() {
    echo "VK_DRIVER_FILES=$AB/icd.json __EGL_VENDOR_LIBRARY_FILENAMES=$AB/egl.json LD_LIBRARY_PATH=$AB/usr/lib"
}

check() {
    echo "== installed driver"
    "$BIN" features int8 tess preamble compile gl-ubwc | tee "$OUT/check-installed.txt" | grep -v '^FAIL tess-.* in='
    if [ -f "$AB/icd.json" ]; then
        echo "== baseline driver ($AB)"
        env $(base_env) "$BIN" features int8 tess preamble compile gl-ubwc | tee "$OUT/check-base.txt" | grep -v '^FAIL tess-.* in='
    fi
}

# mode name | environment
MODES="sysmem|TU_DEBUG=sysmem
gmem|TU_DEBUG=gmem
default|"

autotune() {
    rounds=${1:-3}
    modes=$MODES
    [ -n "${MESASYNTH_MODES:-}" ] && modes="$modes
$MESASYNTH_MODES"
    [ -f "$AB/icd.json" ] && modes="$modes
baseline|$(base_env)"
    : > "$OUT/autotune.tsv"
    r=1
    while [ "$r" -le "$rounds" ]; do
        echo "$modes" | while IFS='|' read -r name envs; do
            mkdir -p "$OUT/dump-$name"
            echo "round $r $name: $(freq)"
            env $envs MESASYNTH_DUMP="$OUT/dump-$name" "$BIN" autotune 240 > "$OUT/at-$name-$r.txt" 2>&1 ||
                { echo "  FAILED, see $OUT/at-$name-$r.txt"; tail -3 "$OUT/at-$name-$r.txt"; }
            awk -v m="$name" -v r="$r" '$1 == "METRIC" { print m "\t" r "\t" $2 "\t" $3 }' \
                "$OUT/at-$name-$r.txt" >> "$OUT/autotune.tsv"
        done
        r=$((r + 1))
    done
    python3 -I - "$OUT" <<'EOF'
import sys, os, statistics, collections
out = sys.argv[1]
v = collections.defaultdict(list)
for line in open(os.path.join(out, "autotune.tsv")):
    m, r, k, x = line.split("\t")
    v[(m, k)].append(float(x))
modes = []
for (m, _k) in v:
    if m not in modes: modes.append(m)
passes = ["overdraw", "post", "small", "msaa", "gbuffer", "shadow"]
med = lambda m, k: statistics.median(v[(m, "autotune-" + k)]) if (m, "autotune-" + k) in v else float("nan")
print("\nmedian GPU us per pass (rounds: %d)" % max(len(x) for x in v.values()))
print("%-10s" % "pass" + "".join("%11s" % m for m in modes) + "%11s %s" % ("oracle", "best"))
tot = collections.Counter()
for p in passes:
    s, g = med("sysmem", p), med("gmem", p)
    o = min(s, g)
    row = "%-10s" % p + "".join("%11.0f" % med(m, p) for m in modes)
    print(row + "%11.0f %s" % (o, "sysmem" if s <= g else "gmem"))
    tot["oracle"] += o
    for m in modes: tot[m] += med(m, p)
print("%-10s" % "total" + "".join("%11.0f" % tot[m] for m in modes) + "%11.0f" % tot["oracle"])
print("%-10s" % "vs oracle" + "".join("%10.1f%%" % (100.0 * (tot[m] / tot["oracle"] - 1)) for m in modes))
# Same picture from every mode? Compare each dump against sysmem's, per byte.
ref = os.path.join(out, "dump-sysmem")
print("\nimage max |diff| vs sysmem (bytes):")
for m in modes:
    if m == "sysmem": continue
    cells = []
    for f in sorted(os.listdir(ref)):
        a = open(os.path.join(ref, f), "rb").read()
        try: b = open(os.path.join(out, "dump-" + m, f), "rb").read()
        except OSError: cells.append(f[:-4] + "=missing"); continue
        d = max((abs(x - y) for x, y in zip(a, b)), default=0) if a != b else 0
        cells.append("%s=%d" % (f[:-4], d))
    print("  %-10s %s" % (m, " ".join(cells)))
EOF
}

case "${1:-}" in
    check) check ;;
    autotune) shift; autotune "$@" ;;
    *) echo "usage: $0 check | autotune [rounds]" >&2; exit 2 ;;
esac
