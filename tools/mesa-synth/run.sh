#!/bin/sh
# Runs mesasynth on the device, with the A/B the bare binary cannot do by itself.
#
#   run.sh check            correctness tests (features int8 tess preamble compile gl-ubwc)
#   run.sh autotune [N]     the autotune frame under every mode, N interleaved rounds (default 3);
#                           $MESASYNTH_MODES adds modes, one "name|ENV=VALUE ..." per line
#   run.sh coherent         flush / invalidate cost and correctness per memory type, both drivers
#   run.sh lrz [N]          N LRZ iterations (default 300) per driver, default and TU_DEBUG=gmem,
#                           counting GPU hangs and faults in dmesg around each run (needs root)
#   run.sh dot              int8 dot products with uniform operands, exact, both drivers, and per
#                           variant how many dp*acc read a const and the instruction count
#   run.sh dot-perf [N]     GPU time of the int8 dot loop, N interleaved rounds per driver (default 5)
#   run.sh deadline [N]     the fence-wait deadline matrix (tu_wait_deadline x pacing), N
#                           interleaved rounds (default 2): GPU time, GPU clock, battery draw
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

coherent() {
    echo "== installed driver"
    "$BIN" coherent | tee "$OUT/coherent-installed.txt"
    [ -f "$AB/icd.json" ] || return 0
    echo "== baseline driver ($AB)"
    env $(base_env) "$BIN" coherent | tee "$OUT/coherent-base.txt"
    echo
    echo "ms per 64 MiB, median of 9      installed   baseline"
    awk '$1 == "METRIC" { v[FILENAME ~ /base/ ? "b" : "i", $2] = $3; k[$2] = 1 }
         END { for (m in k) printf "  %-30s %9.3f  %9.3f\n", m, v["i", m], v["b", m] }' \
        "$OUT/coherent-installed.txt" "$OUT/coherent-base.txt" | sort
}

# GPU trouble the kernel logged: hangcheck recoveries, lockups and SMMU / GPU faults.
gpu_events() { dmesg 2>/dev/null | grep -c -E 'hangcheck|gpu lockup|gpu fault|smmu.*fault' || true; }

lrz() {
    iters=${1:-300}
    drivers="installed|"
    [ -f "$AB/icd.json" ] && drivers="$drivers
baseline|$(base_env)"
    printf '%-10s %-8s %-6s %s\n' driver mode events result
    echo "$drivers" | while IFS='|' read -r drv envs; do
        for mode in default gmem; do
            menv=""
            [ "$mode" = gmem ] && menv="TU_DEBUG=gmem"
            before=$(gpu_events)
            log="$OUT/lrz-$drv-$mode.txt"
            env $envs $menv "$BIN" lrz "$iters" > "$log" 2>&1 || true
            after=$(gpu_events)
            res=$(grep -E '^(PASS|FAIL) lrz|fence wait|^FATAL' "$log" | tail -1)
            printf '%-10s %-8s %-6s %s\n' "$drv" "$mode" "$((after - before))" "${res:-no result, see $log}"
        done
    done
}

dot() {
    echo "== installed driver"
    "$BIN" dot > "$OUT/dot-installed.txt" 2>&1 || true
    grep -E '^(PASS|FAIL|SKIP|FATAL|METRIC)' "$OUT/dot-installed.txt"
    [ -f "$AB/icd.json" ] || return 0
    echo "== baseline driver ($AB)"
    env $(base_env) "$BIN" dot > "$OUT/dot-base.txt" 2>&1 || true
    grep -E '^(PASS|FAIL|SKIP|FATAL|METRIC)' "$OUT/dot-base.txt"
    echo
    printf '%-24s %21s   %21s\n' "" "installed" "baseline"
    printf '%-24s %10s %10s   %10s %10s\n' variant const-dp inst const-dp inst
    awk '$1 == "INFO" && $2 ~ /^dot-/ {
             k = $2; sub(":", "", k)
             for (i = 3; i < NF; i++) { if ($(i+1) == "read") c = $i; if ($i == "inst") n = $(i+1) }
             d = FILENAME ~ /base/ ? "b" : "i"; C[d, k] = c; N[d, k] = n; K[k] = 1 }
         END { for (k in K) printf "%-24s %10s %10s   %10s %10s\n", k, C["i", k], N["i", k], C["b", k], N["b", k] }' \
        "$OUT/dot-installed.txt" "$OUT/dot-base.txt" | sort
}

dot_perf() {
    rounds=${1:-5}
    drivers="installed|"
    [ -f "$AB/icd.json" ] && drivers="$drivers
baseline|$(base_env)"
    : > "$OUT/dot-perf.tsv"
    r=1
    while [ "$r" -le "$rounds" ]; do
        echo "$drivers" | while IFS='|' read -r drv envs; do
            log="$OUT/dot-perf-$drv-$r.txt"
            env $envs "$BIN" dot-perf > "$log" 2>&1 || { echo "  $drv FAILED, see $log"; tail -3 "$log"; }
            echo "round $r $drv: $(freq) $(grep -E '^METRIC dot-perf-ms' "$log")"
            awk -v d="$drv" '$1 == "METRIC" { print d "\t" $2 "\t" $3 }' "$log" >> "$OUT/dot-perf.tsv"
        done
        r=$((r + 1))
    done
    grep -h '^INFO dot-perf: [0-9]* dp' "$OUT"/dot-perf-*-1.txt || true
    awk -F'\t' '{ v[$1, $2] = v[$1, $2] " " $3; k[$2] = 1; d[$1] = 1 }
         END { for (m in k) { printf "%-16s", m; for (x in d) printf "  %s:%s", x, v[x, m]; print "" } }' \
        "$OUT/dot-perf.tsv" | sort
}

# name | tu_wait_deadline | ms of the frame gap spent pacing | 1 = that time is in vkAcquireNextImageKHR
DEADLINE_MODES="off|0|0|0
auto|1|0|0
always|2|0|0
off-busy8|0|8|0
auto-busy8|1|8|0
auto-paced8|1|8|1
always-paced8|2|8|1
auto-light|1|0.5|1"

deadline() {
    rounds=${1:-2}
    : > "$OUT/deadline.tsv"
    r=1
    while [ "$r" -le "$rounds" ]; do
        echo "$DEADLINE_MODES" | while IFS='|' read -r name mode pace sc; do
            log="$OUT/deadline-$name-$r.txt"
            echo "round $r $name: $(freq)"
            env tu_wait_deadline="$mode" MESASYNTH_PACE_MS="$pace" MESASYNTH_SWAPCHAIN="$sc" \
                "$BIN" deadline > "$log" 2>&1 || { echo "  FAILED, see $log"; tail -3 "$log"; }
            awk -v m="$name" -v r="$r" '$1 == "METRIC" { print m "\t" r "\t" $2 "\t" $3 }' "$log" >> "$OUT/deadline.tsv"
        done
        r=$((r + 1))
    done
    python3 -I - "$OUT" "$DEADLINE_MODES" <<'EOF'
import sys, os, statistics, collections
out, modes = sys.argv[1], [l.split("|") for l in sys.argv[2].splitlines()]
v = collections.defaultdict(list)
for line in open(os.path.join(out, "deadline.tsv")):
    m, r, k, x = line.rstrip("\n").split("\t")
    v[(m, k)].append(float(x))
expect = {"off": "no", "auto": "yes", "always": "yes", "off-busy8": "no", "auto-busy8": "yes",
          "auto-paced8": "no", "always-paced8": "yes", "auto-light": "yes"}
cols = [("deadline-gpu-ms", "gpu ms"), ("deadline-wait-ms", "wait ms"), ("deadline-mhz", "MHz"),
        ("deadline-mhz-max", "MHz max"), ("deadline-watts", "W")]
print("\nmedian over rounds; 'boost?' is what 0019 should do in that mode")
print("%-14s %7s" % ("mode", "boost?") + "".join("%10s" % c[1] for c in cols))
for name, mode, pace, sc in modes:
    row = "%-14s %7s" % (name, expect.get(name, "?"))
    for k, _ in cols:
        x = v.get((name, k))
        row += "%10.3f" % statistics.median(x) if x else "%10s" % "-"
    print(row)
EOF
}

case "${1:-}" in
    check) check ;;
    autotune) shift; autotune "$@" ;;
    coherent) coherent ;;
    lrz) shift; lrz "$@" ;;
    dot) dot ;;
    dot-perf) shift; dot_perf "$@" ;;
    deadline) shift; deadline "$@" ;;
    *) echo "usage: $0 check | autotune [rounds] | coherent | lrz [iterations] | dot | dot-perf [rounds] | deadline [rounds]" >&2; exit 2 ;;
esac
