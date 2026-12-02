#!/usr/bin/env bash
# Offline checks for packages/build-overlay.sh's scheduler: builds side by side (--jobs), in
# `needs:` order, and a failed build that stops only what needs it.
#
#   tests/test-overlay-scheduler.sh
#
# WHY THIS FILE EXISTS. The overlay builds several packages at once, longest first. Two things
# make that more than a sort: a package installs what it `needs:` from the repo, so it must not
# start before those have BUILT; and a failed build lets the others finish and keep their stamps,
# but must keep the repo unindexed and must not start anything that needs it. A real run takes
# hours under qemu, so a scheduler bug would surface hours in. Here the real script runs in a
# throwaway tree against a fake `docker` that "builds" in a fraction of a second and logs when
# each build starts and ends.
#
# Bash and python3 only; nothing is fetched or built.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok()  { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$1"; then ok "$2"; else bad "$2"; fi; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# A fake docker. `run` with -e PKG=<name> is a package build: it sleeps FAKE_SLEEP_<name> (dashes
# as underscores), fails when <name> is in FAKE_FAIL, and otherwise drops one artifact into
# /stage/<name>/out and the repo, as the real container does. Every build logs `start`/`end` lines
# with a monotonic counter to $EVENTS, and the NEED_FILES it was given. `run` without PKG is the
# index (it writes the db) or the ccache handback. Anything else (`rm -f`) does nothing.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = run ] || exit 0
shift
pkg="" stage="" repo="" need=""
while [ $# -gt 0 ]; do
  case "$1" in
    -e) case "$2" in PKG=*) pkg="${2#PKG=}" ;; NEED_FILES=*) need="${2#NEED_FILES=}" ;; esac; shift 2 ;;
    -v) case "$2" in *:/stage) stage="${2%:/stage}" ;; *:/repo) repo="${2%:/repo}" ;; esac; shift 2 ;;
    --name|--platform) shift 2 ;;
    *) shift ;;
  esac
done
tick() { flock "$EVENTS.lock" bash -c 'n=$(( $(cat "$1.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$1.n"; echo "$n $2" >> "$1"' _ "$EVENTS" "$1"; }
if [ -z "$pkg" ]; then
  [ -z "$repo" ] || : > "$repo/novadeck.db.tar.zst"
  exit 0
fi
tick "start $pkg need=[$need]"
var="FAKE_SLEEP_${pkg//-/_}"
sleep "${!var:-0.2}"
case " ${FAKE_FAIL:-} " in *" $pkg "*) tick "end $pkg FAILED"; exit 3 ;; esac
mkdir -p "$stage/$pkg/out"
: > "$stage/$pkg/out/$pkg-1-1.1-aarch64.pkg.tar.zst"
cp "$stage/$pkg/out/$pkg-1-1.1-aarch64.pkg.tar.zst" "$repo/"
tick "end $pkg"
EOF
chmod +x "$TMP/bin/docker"

# A tree with the real builder, hash and PKGBUILD editor, a stub lib-pins.sh, and five packages:
#   alpha            no needs
#   beta   needs alpha
#   gamma            no needs (FAKE_FAIL makes it fail)
#   delta  needs gamma
#   eps              no needs
new_tree() {
  local t="$1" p
  mkdir -p "$t/packages" "$t/build"
  cp "$ROOT/packages/build-overlay.sh" "$ROOT/packages/inputhash.sh" "$ROOT/packages/overlay-pkgbuild.py" "$t/packages/"
  cat > "$t/build/lib-pins.sh" <<'EOF'
pins_builder_sha() { printf '%064d\n' 0; }
pins_builder_ref() { printf 'novadeck/builder:test\n'; }
pins_builder_ensure() { :; }
EOF
  for p in alpha beta gamma delta eps; do
    mkdir -p "$t/packages/$p"
    printf 'pkgname=%s\npkgver=1\npkgrel=1\narch=(aarch64)\nsource=()\nsha256sums=()\nprepare() { cd "$srcdir"; }\npackage() { :; }\n' \
      "$p" > "$t/packages/$p/PKGBUILD"
    printf 'name: %s\npkgbuild_local: PKGBUILD\npkgrel_suffix: 1\n' "$p" > "$t/packages/$p/source.pin"
  done
  echo 'needs: alpha' >> "$t/packages/beta/source.pin"
  echo 'needs: gamma' >> "$t/packages/delta/source.pin"
}

# run <tree> <log> [args...]: the real script, no ccache, fake docker first on PATH.
run() {
  local t="$1" log="$2"; shift 2
  EVENTS="$t/events" PATH="$TMP/bin:$PATH" NOVADECK_CCACHE=0 CI= \
    bash "$t/packages/build-overlay.sh" "$@" > "$log" 2>&1
}
# True when no build starts before the previous one has ended.
sequential() { awk '$2 == "start" { if (open) exit 1; open = 1 } $2 == "end" { open = 0 }' "$1/events"; }
# Event number of a line, or 0.
at() { awk -v w="$2" '{ $1 = $1 } substr($0, index($0, " ") + 1) ~ "^" w { print $1; exit }' "$1/events" | grep . || echo 0; }

echo "== side by side, every build succeeds (--jobs 2)"
T="$TMP/ok"; new_tree "$T"
FAKE_SLEEP_alpha=1 run "$T" "$TMP/ok.log" --jobs 2; rc=$?
check '[ "$rc" -eq 0 ]' "the run succeeds"
check '[ "$(grep -c "^[0-9]* end" "$T/events")" -eq 5 ]' "all five packages built"
check '[ "$(at "$T" "start beta")" -gt "$(at "$T" "end alpha")" ]' "beta starts only after alpha, which it needs, has built"
check 'grep -q "start beta need=\[alpha-1-1.1-aarch64.pkg.tar.zst\]" "$T/events"' "beta's container is handed alpha's artifact"
check '[ "$(at "$T" "start alpha")" -lt "$(at "$T" "end eps")" ] && [ "$(at "$T" "start eps")" -lt "$(at "$T" "end alpha")" ]' \
  "two independent builds overlap"
check '[ -f "$T/work/repo/aarch64/.stamps/alpha.secs" ] && [ -f "$T/work/repo/aarch64/.stamps/alpha.hash" ]' \
  "a good build writes its .hash and its .secs"
check '[ -f "$T/work/repo/aarch64/novadeck.db.tar.zst" ]' "the repo is indexed"
check '[ -f "$T/work/overlay-build/aarch64/.logs/beta.log" ]' "each build keeps a log"

echo "== a failed build (--jobs 2)"
T="$TMP/fail"; new_tree "$T"
FAKE_FAIL=gamma run "$T" "$TMP/fail.log" --jobs 2; rc=$?
check '[ "$rc" -ne 0 ]' "the run fails"
check '! grep -q "start delta" "$T/events"' "delta, which needs gamma, is never started"
check 'grep -q "delta: NOT BUILT, it needs gamma" "$TMP/fail.log"' "and the log says why"
check '[ "$(grep -c "^[0-9]* end [a-z]*$" "$T/events")" -eq 3 ]' "alpha, beta and eps still build"
check '[ -f "$T/work/repo/aarch64/.stamps/eps.hash" ] && [ ! -f "$T/work/repo/aarch64/.stamps/gamma.hash" ]' \
  "the good builds keep their stamps, the failed one gets none"
check '[ ! -f "$T/work/repo/aarch64/novadeck.db.tar.zst" ]' "the repo is not indexed"
check 'grep -q "\[gamma\] " "$TMP/fail.log"' "the failed build's last lines are printed"

echo "== one at a time, with a need recorded as the longest build (--jobs 1)"
T="$TMP/one"; new_tree "$T"
mkdir -p "$T/work/repo/aarch64/.stamps"; echo 99999 > "$T/work/repo/aarch64/.stamps/beta.secs"
run "$T" "$TMP/one.log" --jobs 1; rc=$?
check '[ "$rc" -eq 0 ]' "the run succeeds"
check '[ "$(at "$T" "start beta")" -gt "$(at "$T" "end alpha")" ]' "beta still waits for alpha, though it sorts first"
check 'sequential "$T"' "no two builds overlap"
check 'grep -q "makepkg\|=== build alpha" "$TMP/one.log"' "the build's output streams to the run's own log"

echo "== --jobs is validated"
T="$TMP/bad"; new_tree "$T"
run "$T" "$TMP/bad.log" --jobs 0; rc=$?
check '[ "$rc" -eq 2 ]' "--jobs 0 is refused"

echo
echo "test-overlay-scheduler: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
