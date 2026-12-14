#!/usr/bin/env bash
# Offline tests: the installer's yes/no guards survive `set -o pipefail`.
#
#   tests/test-pipefail-guards.sh        # host, no sgdisk/sfdisk needed
#
# WHY THIS EXISTS. On 2026-12-13 a Thor Lite install died mid-carve with "no readable
# partition-table label", after userdata was shrunk and five of our eight partitions existed. The
# table was fine. The guard was `printf '%s\n' "$dump" | grep -q '^label:'`: bash line-buffers
# printf, grep -q exits after line 1, printf's next write takes SIGPIPE (141), and pipefail makes
# the pipeline fail although grep said yes. It is a race, roughly one call in a thousand, and the
# carve makes dozens of such calls.
#
# The race is made DETERMINISTIC here by feeding a dump larger than a pipe buffer (64 KiB): printf
# then blocks on a full pipe that grep -q has already left, so the old code fails every time.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIBGPT="$ROOT/image/lib-gpt.sh"

PASS=0; FAIL=0; CASE=""
ok()  { PASS=$((PASS+1)); printf '  ok   %s -- %s\n' "$CASE" "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s -- %s\n' "$CASE" "$1"; }

[ -r "$LIBGPT" ] || { echo "missing input: $LIBGPT" >&2; exit 1; }

# A dump in `sfdisk --dump` shape, with ROWS partitions after the header. Partition 1 can carry
# the all-zero type GUID, so a grep for residue matches early and exits with the rest unread.
ROWS=1200   # ~190 bytes a row: ~225 KiB, well past a 64 KiB pipe buffer
DUMP="$(mktemp)"; trap 'rm -f "$DUMP" "$DUMP.dead"' EXIT
make_dump() {  # <first-row-type> > file
  printf 'label: gpt\nlabel-id: DC392FC2-6D4C-327A-D11B-AE82118373D1\ndevice: /dev/sda\nunit: sectors\n'
  printf 'first-lba: 6\nlast-lba: 999999999\nsector-size: 4096\n\n'
  local i type
  for i in $(seq 1 "$ROWS"); do
    type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
    [ "$i" = 1 ] && type="$1"
    printf '/dev/sda%d : start=%12d, size=%12d, type=%s, uuid=6B656F76-1058-D7CA-8E6D-5487B59703FE, name="part%d"\n' \
      "$i" $(( i * 1000 )) 1000 "$type" "$i"
  done
}
make_dump 0FC63DAF-8483-4772-8E79-3D69D8477DE4 > "$DUMP"
make_dump 00000000-0000-0000-0000-000000000000 > "$DUMP.dead"

# Run one lib-gpt.sh function the way the installer does -- `bash -euo pipefail`, sfdisk answering
# with the given dump -- and print what it printed plus its exit status.
run_lib() {  # <dump-file> <function> -> stdout of the function, then "rc=<n>"
  bash -euo pipefail -c '
    sfdisk() { cat "$DUMPFILE"; }
    . "$LIBGPT"
    "$FN" /dev/sda
  ' 2>&1 && echo "rc=0" || echo "rc=$?"
}
export LIBGPT

# --- 1. a readable table is never refused as unreadable -------------------------------------------
CASE="gpt_live_indices on a large table"
out="$(DUMPFILE="$DUMP" FN=gpt_live_indices run_lib)"
if printf '%s\n' "$out" | grep -qx 'rc=0' && ! grep -q 'no readable partition-table label' <<<"$out"; then
  ok "returns under pipefail instead of dying"
else
  bad "refused a readable table: $(grep -v '^[0-9]*$' <<<"$out" | head -3)"
fi
n="$(grep -cx '[0-9][0-9]*' <<<"$out")"
[ "$n" = "$ROWS" ] && ok "all $ROWS live indices reported" || bad "reported $n live indices, expected $ROWS"

# --- 2. residue is found even when grep stops at the first row -------------------------------------
CASE="gpt_has_dead_entries on a large table"
out="$(DUMPFILE="$DUMP.dead" FN=gpt_has_dead_entries run_lib)"
grep -qx 'rc=0' <<<"$out" && ok "a dead entry in row 1 is reported" \
  || bad "missed the dead entry under pipefail ($out)"
out="$(DUMPFILE="$DUMP" FN=gpt_has_dead_entries run_lib)"
grep -qx 'rc=0' <<<"$out" && bad "reported residue on a clean table" \
  || ok "a clean table reports none"

# --- 3. no installer script pipes printf/echo into an early-exit grep ------------------------------
# Every shell script in installer/ (the medium's own scripts AND the build-time generators that
# run under pipefail, gen-grub-cfg.sh and mkroot.sh among them), plus the image/*.sh that
# lib-assemble-boot.sh installs into /usr/lib/novadeck/install/. Continuation lines are joined first
# so a `\`-split pipe is still seen, which is also why a hit is reported by its text: line numbers
# in the joined stream are not the file's.
# Deliberately narrow: printf/echo DIRECTLY into grep -q/-m, the shape that failed. A buffered
# writer in between (`printf | awk | grep -qx`) writes once at exit and cannot race.
CASE="no printf|grep -q in installer code"
files=()
for f in "$ROOT"/installer/*; do
  case "$f" in *.py) continue ;; esac
  [ -f "$f" ] && head -1 "$f" | grep -q '^#!.*sh' && files+=("$f")
done
while read -r rel; do files+=("$ROOT/$rel"); done < <(
  sed -n 's|.*"\$ROOT/\(image/[^"]*\.sh\)".*/usr/lib/novadeck/install/.*|\1|p' "$ROOT/rootfs/lib-assemble-boot.sh")
[ "${#files[@]}" -gt 5 ] || bad "found only ${#files[@]} files to scan -- the file lists moved"
hits=""
for f in "${files[@]}"; do
  h="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$f" \
        | grep -E '(^|[;&|(]|[[:space:]])(printf|echo)[[:space:]][^|]*\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*[qm]' \
        | grep -v '|| *true' || true)"
  [ -z "$h" ] || hits="$hits${f#"$ROOT"/}: $h"$'\n'
done
[ -z "$hits" ] && ok "${#files[@]} files scanned, none pipe printf/echo into grep -q/-m" \
  || bad "use a here-string (grep -q PATTERN <<<\"\$var\") instead:"$'\n'"$hits"

printf '\ntest-pipefail-guards.sh: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
