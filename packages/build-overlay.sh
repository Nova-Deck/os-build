#!/usr/bin/env bash
# novadeck overlay package builder — rebuild holo packages FROM SOURCE with novadeck patches.
#
# For every packages/<name>/source.pin: fetch the holo PKGBUILD (raw, at the pinned commit —
# anonymous read), drop our patches in, bump pkgrel so the build outranks the holo binary, and
# `makepkg` it inside the pinned base-devel image under arm64 qemu emulation. The built
# packages + a repo db land in work/repo/<arch>/, a local pacman repo that customize-base.sh
# prepends ahead of the holo repos so the patched build is what actually gets installed.
#
# INCREMENTAL: each package carries a content hash of ITS OWN inputs (source.pin + patches +
# local PKGBUILD) under work/repo/<arch>/.stamps/<name>.hash. A package is rebuilt only when
# that hash changes (or its built artifacts are missing) — so a one-line gamescope patch no
# longer drags mesa/sddm/… through a full emulated recompile. The repo db is re-indexed from
# whatever package artifacts are present. The Makefile still lists the union of all overlay
# inputs as $(OVERLAY_DB) prerequisites; that just re-triggers this (now cheap) script, which
# self-selects which packages actually need the slow build.
#
# That hash is computed by packages/inputhash.sh, NOT here, because it has a second job: it is
# also what rootfs/manifest.lock records for the `novadeck` rows (our builds are not
# bit-reproducible, so the lock pins the sources rather than the artifact bytes — see that script
# and rootfs/fetchlock.sh). Three readers, one formula.
#
# Host-side (drives docker, like customize-base.sh). Network required: the PKGBUILD comes from
# the GitLab raw endpoint and makepkg clones the actual sources from public GitHub/freedesktop.
# Reads build/builder.pin (via build/lib-pins.sh). Re-run is cheap to invoke but an emulated build itself is slow.
#
#   packages/build-overlay.sh [--only <name>]... [--no-index] [--prune-retired] [--jobs N]
#   packages/build-overlay.sh --verify-sources [--only <name>]...
#
# --only    build ONLY the named package(s), instead of every package whose inputs changed.
#           Repeatable. This is what lets the CI compile pass fan out one package per job
#           (.github/workflows/overlay.yml) — the builds were already independent, since each runs
#           in its own fresh container. Handy locally too, to re-run a single slow package without
#           re-examining the rest.
# --no-index  skip the closing repo-add. A single-package job holds only its own artifacts, and
#           the index is rebuilt from scratch over EVERYTHING present — indexing there would
#           produce a db describing a subset. Whoever assembles the full repo indexes it.
# --prune-retired  purge artifacts + stamps of packages no packages/*/source.pin names any more.
#           CI passes it over a cache-restored repo; see the purge loop below for why it is opt-in.
# --verify-sources  stage every selected package, whatever its stamp, and run `makepkg
#           --verifysource` on it: download every source and check it against the PKGBUILD's
#           checksums, building nothing. The repo, the stamps and the db are not touched. It
#           reports every package and fails if any did, so one stale hash does not hide the next.
#           Minutes, where finding the same thing by rebuilding would take hours.
# --jobs N  build up to N packages at once, each still in its own container, a package only after
#           everything it `needs:`. Default: auto locally (from cores and RAM, see "How many at
#           once" below), 1 on CI. NOVADECK_OVERLAY_JOBS sets the same. Every build logs to
#           work/overlay-build/<arch>/.logs/<name>.log; one at a time, it also streams as before.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

ONLY=()
DO_INDEX=1
PRUNE_RETIRED=0
VERIFY=0
JOBS="${NOVADECK_OVERLAY_JOBS:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --only) [ $# -ge 2 ] || { echo "--only needs a package name" >&2; exit 2; }; ONLY+=("$2"); shift 2 ;;
    --no-index) DO_INDEX=0; shift ;;
    --prune-retired) PRUNE_RETIRED=1; shift ;;
    --verify-sources) VERIFY=1; shift ;;
    --jobs) [ $# -ge 2 ] || { echo "--jobs needs a number" >&2; exit 2; }; JOBS="$2"; shift 2 ;;
    --jobs=*) JOBS="${1#--jobs=}"; shift ;;
    -h|--help) sed -n '2,48p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument '$1' (try --help)" >&2; exit 2 ;;
  esac
done

# Is this package in the caller's --only filter? No filter means everything, which is the
# default `make overlay` behaviour and has to stay byte-identical.
selected() {
  [ ${#ONLY[@]} -eq 0 ] && return 0
  local n; for n in "${ONLY[@]}"; do [ "$n" = "$1" ] && return 0; done
  return 1
}

# Overlay packages are ARCH-scoped, NOT SoC-scoped: a rebuilt holo package (e.g. gamescope) is a
# plain aarch64 binary every aarch64 SoC shares, so ONE build serves all devices — and the
# patches under packages/*/patches/ are generic too. ARCH matches the base-devel image platform;
# customize-base.sh reads this same work/repo/<arch>/ path no matter which SoC's base it builds.
ARCH="aarch64"
GL="https://gitlab.steamos.cloud"
REPO_DIR="$ROOT/work/repo/$ARCH"
STAMPS="$REPO_DIR/.stamps"
STAGE="$ROOT/work/overlay-build/$ARCH"
. "$ROOT/build/lib-pins.sh"

shopt -s nullglob
PINS=("$ROOT"/packages/*/source.pin)
if [ ${#PINS[@]} -eq 0 ]; then
  echo "[overlay] no packages/*/source.pin — nothing to build" >&2
  exit 0
fi

command -v docker >/dev/null 2>&1 || { echo "docker required for overlay build" >&2; exit 1; }
DEVEL_REF="$(pins_builder_ref)"

pin_field() { sed -n "s/^$2:[[:space:]]*//p" "$1" | head -1; }

# Persist the repo + per-package stamps across runs (incremental); only re-stage what we rebuild.
mkdir -p "$STAGE" "$REPO_DIR" "$STAMPS"

# --- overlay packages that build against OTHER overlay packages ----------------------------------
# `needs: <name>...` in a source.pin names overlay packages that must be INSTALLED before this one
# builds — makedepends (or global depends, which makepkg -s installs too) that the snapshot does not
# carry. boxtron needs dosbox-staging, which needs iir1, munt and asio; none is in the snapshot.
# Three consequences, all here:
#   ORDER    PINS is re-sorted so every package comes after what it needs (stable: otherwise
#            alphabetical, as before).
#   --only   a selection pulls in its needs, transitively — a CI job that builds boxtron alone has
#            no dosbox-staging to install otherwise. An up-to-date need is still skipped by its stamp.
#   INSTALL  the build container `pacman -U`s the needed artifacts (named by their stamps' .files)
#            after its -Sy, so makepkg -s finds them satisfied. No repo db is involved: the index is
#            rebuilt only at the end, and a --no-index job never has one.
declare -A PIN_OF NEEDS_OF
for pin in "${PINS[@]}"; do
  n="$(pin_field "$pin" name)"; : "${n:?$pin: missing name}"
  PIN_OF["$n"]="$pin"
  NEEDS_OF["$n"]="$(pin_field "$pin" needs)"
done
for n in "${!NEEDS_OF[@]}"; do
  for d in ${NEEDS_OF[$n]}; do
    [ -n "${PIN_OF[$d]:-}" ] || { echo "[overlay] $n: needs '$d', which no packages/*/source.pin names" >&2; exit 1; }
  done
done

# Depth-first topological order; a cycle is an error, not a hang.
declare -A VISIT=()
ORDERED=()
visit() {
  local n="$1" d
  case "${VISIT[$n]:-}" in
    done) return 0 ;;
    active) echo "[overlay] dependency cycle through '$n' (source.pin needs:)" >&2; exit 1 ;;
  esac
  VISIT["$n"]=active
  for d in ${NEEDS_OF[$n]}; do visit "$d"; done
  VISIT["$n"]=done
  ORDERED+=("${PIN_OF[$n]}")
}
for pin in "${PINS[@]}"; do visit "$(pin_field "$pin" name)"; done
PINS=("${ORDERED[@]}")

# Transitive needs of one package, deps first.
needs_closure() {
  local n="$1" d
  for d in ${NEEDS_OF[$n]}; do
    needs_closure "$d"
    printf '%s\n' "$d"
  done
}

if [ ${#ONLY[@]} -gt 0 ]; then
  for n in "${ONLY[@]}"; do
    [ -n "${PIN_OF[$n]:-}" ] || { echo "[overlay] --only $n: no packages/*/source.pin names it" >&2; exit 1; }
  done
  for n in "${ONLY[@]}"; do
    for d in $(needs_closure "$n"); do
      selected "$d" || { echo "[overlay] --only $n: also selecting '$d' (needs:)" >&2; ONLY+=("$d"); }
    done
  done
fi

# Compiler cache shared by every package build, the Arch way: the ccache package plus `ccache`
# in makepkg.conf's BUILDENV, which makes makepkg put /usr/lib/ccache/bin first on PATH so
# meson/cmake/autotools pick the wrappers up as cc/c++. Rust packages see no benefit (cargo does
# not go through cc for its own crates). Host-side and per-arch, beside the repo it feeds, so it
# outlives the throwaway containers; srcdir is /stage/<pkg>/src on every run, so paths line up.
# Not an input of inputhash.sh: the cache only decides how fast an object is produced, never
# what it is. NOVADECK_CCACHE=0 builds without it. OFF by default on CI (CI=true): a runner's
# cache dies with it, and carrying one in actions/cache would crowd the repo quota (see Makefile).
CCACHE_HOST="${NOVADECK_CCACHE_DIR:-$ROOT/work/ccache/overlay-$ARCH}"
if [ -n "${CI:-}" ]; then USE_CCACHE="${NOVADECK_CCACHE:-0}"; else USE_CCACHE="${NOVADECK_CCACHE:-1}"; fi
CCACHE_MOUNT=()
[ "$USE_CCACHE" = 0 ] || { mkdir -p "$CCACHE_HOST"; CCACHE_MOUNT=(-v "$CCACHE_HOST":/ccache); }

# --- decide which packages need a (re)build ------------------------------------------------
# A package is up-to-date when its stored input hash matches AND every artifact it last produced
# is still present in the repo. Otherwise it is staged (PKGBUILD fetched/patched) and queued.
declare -A HASH        # name -> content hash of this package's inputs (recorded after a good build)
BUILD_NAMES=()

for pin in "${PINS[@]}"; do
  pdir="$(dirname "$pin")"
  name="$(pin_field "$pin" name)"
  repo="$(pin_field "$pin" pkgbuild_repo)"
  path="$(pin_field "$pin" pkgbuild_path)"
  ref="$(pin_field "$pin" pkgbuild_ref)"
  local_pb="$(pin_field "$pin" pkgbuild_local)"
  suffix="$(pin_field "$pin" pkgrel_suffix)"
  patches="$(pin_field "$pin" patches)"
  : "${name:?$pin: missing name}"

  # Hash this package's committed inputs (source.pin + its patches + a local PKGBUILD), fail-fast
  # on a missing one. The pin carries pkgbuild_ref, so a bumped holo PKGBUILD or upstream source
  # pin flows into the hash; anything makepkg fetches is downstream of these inputs.
  #
  # Delegated to packages/inputhash.sh rather than computed here, because this value is no longer
  # only a local cache key: rootfs/genmanifest.sh writes the same digest into manifest.lock as the
  # `novadeck` rows' pin and rootfs/fetchlock.sh re-derives it, so all three have to agree byte for
  # byte. That script also documents why it is deliberately path-independent — the formula that
  # used to be inlined here was not, which was harmless for a per-machine stamp and would have
  # quietly broken the lock across machines.
  hash="$("$ROOT/packages/inputhash.sh" "$pdir")"
  HASH["$name"]="$hash"

  # Filter AFTER hashing, not before: the hash is cheap (three sha256sums over committed files)
  # and computing it for every package keeps this loop's accounting — and any message it prints —
  # the same whether or not a filter is in play.
  if ! selected "$name"; then
    echo "[overlay] $name: not selected (--only) — skip" >&2
    continue
  fi

  # WHY this package is being built, distinguished rather than lumped together. The three reasons
  # mean very different things, and in CI only ever ONE of them is true:
  #
  #   not built here yet   no stamp at all — a fresh runner or a clean clone. Nothing CHANGED;
  #                        there is simply no previous build to compare against. This is the
  #                        normal case for every CI build now that the overlay is compiled in-run.
  #   inputs changed       source.pin, a patch or the local PKGBUILD moved. The dev-box case.
  #   artifact missing     the stamp agrees, but a file it names is gone from the repo.
  #
  # These shared one message until 2026-08-04 ("inputs changed / artifacts missing"), which was
  # tolerable while a store-pulled repo made the up-to-date path the CI norm — and actively
  # confusing now that it is not. That exact string also used to be a FAILURE signal: the retired
  # overlay.yml `verify` job grepped for it to assert a pulled repo had compiled nothing. Reading
  # it as an alarm is a trained reflex worth disarming, since it is now the expected output.
  why=""
  if [ ! -f "$STAMPS/$name.hash" ] || [ ! -f "$STAMPS/$name.files" ]; then
    why="not built in this tree yet"
  elif [ "$(cat "$STAMPS/$name.hash")" != "$hash" ]; then
    why="inputs changed ($(cut -c1-12 "$STAMPS/$name.hash") -> ${hash:0:12})"
  else
    # The stamp agrees, so the only way to need a build is a file it names being absent. Name the
    # FIRST one: "something is missing" without saying what sends you reading ten filenames.
    # A blank line counts as missing — it did before this change too (the old one-liner's
    # `[ -n "$f" ] && … || fresh=0` treated it that way), and a stamp that cannot say what it
    # produced is not a stamp to trust.
    while read -r f; do
      [ -n "$f" ] || { why="stamp has a blank artifact line"; break; }
      [ -f "$REPO_DIR/$f" ] || { why="artifact missing: $f"; break; }
    done < "$STAMPS/$name.files"
  fi
  if [ "$VERIFY" -eq 1 ]; then
    echo "[overlay] $name: staging to verify its sources" >&2
  elif [ -z "$why" ]; then
    echo "[overlay] $name: up-to-date (${hash:0:12}) — skip" >&2
    continue
  else
    echo "[overlay] $name: $why — building" >&2
  fi

  # Stage: fetch (or copy) the PKGBUILD, drop patches in, edit the PKGBUILD. Fresh per-package
  # staging dir so a re-stage never mixes with a prior attempt.
  bd="$STAGE/$name"; rm -rf "$bd"; mkdir -p "$bd"
  if [ -n "$local_pb" ]; then
    # Local PKGBUILD: a novadeck-owned recipe checked in at packages/<name>/<pkgbuild_local>,
    # used when there is no suitable holo PKGBUILD to fetch (e.g. a version bump or a
    # driver-trimmed build the holo recipe doesn't cover). makepkg still pulls the upstream
    # source the PKGBUILD names (e.g. a release tarball) just the same.
    echo "[overlay] $name: local PKGBUILD ${local_pb}" >&2
    cp "$pdir/$local_pb" "$bd/PKGBUILD"
    # Its install scriptlets (PKGBUILD install=), which makepkg reads from beside the PKGBUILD.
    # Hashed by inputhash.sh.
    for f in "$pdir"/*.install; do
      [ -f "$f" ] && cp "$f" "$bd/"
    done
    # `local_sources:` — files the recipe's own source=() names (configs, its own patches), staged
    # beside it. Unlike `patches:` nothing applies them; the recipe does. Hashed by inputhash.sh.
    for f in $(pin_field "$pin" local_sources); do
      cp "$pdir/$f" "$bd/$f"
    done
  else
    : "${repo:?$pin: missing pkgbuild_repo}"
    : "${path:?$pin: missing pkgbuild_path}"; : "${ref:?$pin: missing pkgbuild_ref}"
    echo "[overlay] $name: fetch PKGBUILD ${repo}@${ref:0:12} ($path)" >&2
    curl -fsSL "$GL/$repo/-/raw/$ref/$path/PKGBUILD" -o "$bd/PKGBUILD"
  fi

  for p in $patches; do
    cp "$pdir/patches/$p" "$bd/$p"
  done

  # PRE-SEED an upstream source the package provides its own fetcher for. Convention, not
  # configuration: if packages/<name>/fetch-source.sh exists and is executable, run it with the
  # staging dir as its destination and let it put the tarball there before makepkg looks.
  #
  # WHY THIS EXISTS. makepkg has no mirror fallback -- one URL per source entry, and a dead host
  # is a dead build. But it does skip downloading a source file that is ALREADY in the build
  # directory, so a fetcher that drops the right filename there is all it takes. packages/mesa is
  # the one user today: its tarball comes from a single un-CDN'd freedesktop machine that was
  # unreachable for over half an hour on 2026-08-23, and the same helper serves mesa-x86 and
  # mesa-android so all three drivers fetch through one verified path.
  #
  # The helper checks the PKGBUILD's sha256 whichever host answered, and makepkg checks the same
  # sha256 again once the file is in place. The helper's own check is what serves mesa-x86 and
  # mesa-android, which are not built by makepkg.
  if [ -x "$pdir/fetch-source.sh" ]; then
    echo "[overlay] $name: pre-seeding source via fetch-source.sh" >&2
    "$pdir/fetch-source.sh" "$bd"
  fi

  # Edit the PKGBUILD: bump pkgrel, register our patches as local sources (so makepkg copies
  # them into $srcdir) with a SKIP in each checksum array, and apply them right after the first
  # `cd <dir>` in prepare(). packages/overlay-pkgbuild.py says why the SKIPs; the offline suite
  # tests/test-overlay-pkgbuild.sh covers it.
  # shellcheck disable=SC2086  # $patches is the pin's space-separated list, one word per patch
  python3 "$ROOT/packages/overlay-pkgbuild.py" "$bd/PKGBUILD" --suffix "$suffix" $patches
  BUILD_NAMES+=("$name")
done

# --verify-sources: one container for every staged package (nothing is installed, so nothing can
# leak from one package into the next), then stop before anything below touches the repo.
if [ "$VERIFY" -eq 1 ]; then
  [ ${#BUILD_NAMES[@]} -gt 0 ] || { echo "[overlay] --verify-sources: nothing selected" >&2; exit 1; }
  pins_builder_ensure >/dev/null
  echo "[overlay] verifying the sources of ${#BUILD_NAMES[@]} package(s)" >&2
  docker run --rm --platform linux/arm64 \
    -e HOSTUID="$(id -u)" -e HOSTGID="$(id -g)" -e PKGS="${BUILD_NAMES[*]}" \
    -v "$STAGE":/stage "$DEVEL_REF" \
    bash -uo pipefail -c '
      useradd -m builder 2>/dev/null || true
      pacman -Sy --needed --noconfirm git >/dev/null || exit 1
      failed=()
      for p in $PKGS; do
        chown -R builder "/stage/$p"
        echo "[overlay] === verify $p ===" >&2
        if ( cd "/stage/$p" && sudo -u builder \
               env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.version GIT_CONFIG_VALUE_0=HTTP/1.1 \
               makepkg --verifysource --skippgpcheck --noconfirm --noprogressbar ) >&2; then
          echo "[overlay] $p: sources verified" >&2
        else
          echo "[overlay] $p: SOURCE VERIFICATION FAILED" >&2
          failed+=("$p")
        fi
        chown -R "$HOSTUID:$HOSTGID" "/stage/$p"
      done
      [ ${#failed[@]} -eq 0 ] || { echo "[overlay] failed: ${failed[*]}" >&2; exit 1; }
      echo "[overlay] every source verified" >&2
    ' >&2
  exit $?
fi

# --prune-retired: stamps for a package that no longer HAS a source.pin — an overlay retired back
# to holo's build. Nothing above visits it, so its artifacts would stay in the repo and be
# re-indexed forever, and since [novadeck] sits AHEAD of the holo repos (customize-base.sh), that
# stale build would keep winning the install over the holo package it was retired in favour of.
# image.yml restores this repo from a cache whose fallback key can be an older package set, so CI
# passes this. Opt-in because on a dev box the stamps are shared by every BRANCH in the checkout:
# a package missing from this branch is usually just another branch's, and purging it would cost a
# rebuild on every branch hop. Purged entries force the re-index like a foreign-arch artifact.
# HASH is filled for EVERY pin before the --only filter, so it is the full current set even then.
retired=0
[ "$PRUNE_RETIRED" -eq 1 ] && for st in "$STAMPS"/*.hash; do
  name="$(basename "$st" .hash)"
  [ -n "${HASH[$name]:-}" ] && continue
  echo "[overlay] $name: no packages/*/source.pin names it any more — purging its artifacts" >&2
  if [ -f "$STAMPS/$name.files" ]; then
    while read -r old; do
      [ -n "$old" ] && rm -f "$REPO_DIR/$old"
    done < "$STAMPS/$name.files"
  fi
  rm -f "$STAMPS/$name.hash" "$STAMPS/$name.files" "$STAMPS/$name.secs"
  retired=$((retired + 1))
done

# Foreign-arch artifacts left in this arch-scoped repo by an older build (see the index step at
# the end of this file). They are not a package whose inputs changed, so nothing above selects
# them for rebuild — but leaving them indexed is exactly the bug, so their presence alone has to
# be enough to reach the re-index below.
stale_foreign=0
for f in "$REPO_DIR"/*.pkg.tar.zst; do
  case "$f" in
    *-"$ARCH".pkg.tar.zst|*-any.pkg.tar.zst) ;;
    *) stale_foreign=$((stale_foreign + 1)) ;;
  esac
done

# The db's presence is part of this condition, and it stays that way even though the case that
# forced it is gone. A repo pulled from the retired GHCR store arrived with every stamp fresh and
# NO db, because the index was rebuilt locally rather than shipped — a state this early exit never
# used to anticipate. Any other route to fresh-stamps-no-db (a deleted db, an interrupted index)
# lands in exactly the same trap, so the `-f` test earns its place on its own.
#
# Without the `-f` test, that state took this branch and the script exited 0 having built NOTHING
# and indexed nothing: it printed "all overlay packages up-to-date" and "repo: <dir>", which reads
# as a completely successful run. (The bare `[ -f ... ] && touch` was not itself fatal — `set -e`
# exempts a failing AND-OR list — it just quietly did nothing.) The damage landed later and
# elsewhere: make's $(OVERLAY_DB) target does not exist after a recipe that succeeded, so
# $(OVERLAY_STAMP)'s sha256sum fails, or customize-base.sh's "no usable overlay repo" check fires.
# Falling through to the index step instead is both the fix and exactly what a freshly pulled repo
# needs: one cheap container, no compiles.
if [ ${#BUILD_NAMES[@]} -eq 0 ] && [ "$stale_foreign" -eq 0 ] && [ "$retired" -eq 0 ] \
   && [ -f "$REPO_DIR/novadeck.db.tar.zst" ]; then
  echo "[overlay] all overlay packages up-to-date — nothing to rebuild" >&2
  # Bump the db mtime so make sees $(OVERLAY_DB) as satisfied against the touched inputs and
  # does not keep re-invoking this script every build.
  touch "$REPO_DIR/novadeck.db.tar.zst"
  echo "[overlay] repo: ${REPO_DIR#"$ROOT"/}" >&2
  exit 0
fi

# Build inside the pinned base-devel image: under arm64 qemu emulation on an x86 dev box, natively on
# an aarch64 host (the CI runners). makepkg refuses to run as root, so create an unprivileged builder with passwordless sudo (makepkg -s installs the
# makedepends via pacman).
#
# CHECKSUMS ARE ON, PGP IS OFF. Every source is checked against the PKGBUILD's checksum arrays: a
# release tarball upstream re-rolled, or a mirror serving something else, stops the build (#150).
# The patches build-overlay injects carry 'SKIP' (packages/overlay-pkgbuild.py); inputhash.sh has
# already hashed them. Never use --skipinteg to make room for a source: it turns EVERY checksum
# off, tarballs included, and tests/test-overlay-pkgbuild.sh fails on it. --skippgpcheck is
# needed because the builder's keyring is empty and makepkg fetches no keys, so any signed source
# would fail. Its content is pinned by checksum all the same (makepkg >= 6.1 hashes a git source's
# checked-out tree too), and a signature is checked by hand when a pin is bumped (mesa's .sig, see
# its PKGBUILD).
pins_builder_ensure >/dev/null

# ONE FRESH CONTAINER PER PACKAGE. An earlier design built every package in a single shared
# container (one `pacman -Sy`, then a loop over /stage/*/). That poisoned the LAST build, sddm:
# its Qt6 find_package failed with Qt6Quick -> Qt6QmlMeta -> Qt6QmlWorkerScript all NOT FOUND,
# even though sddm builds fine in isolation with the exact same cmake 4.1.2 + qt6 6.10 (proven:
# the standalone build-sddm-only.sh, and a clean-container configure probe). The makedepends
# installed for gamescope/gtk2/mesa left the container in a state that broke sddm's transitive
# Qt6 module resolution. Isolating each build removes that cross-contamination at the cost of a
# per-package dep re-sync (the emulated compile dwarfs it anyway).
if [ ${#BUILD_NAMES[@]} -eq 0 ]; then
  echo "[overlay] no package changed — re-indexing only ($stale_foreign foreign-arch artifact(s) to drop, $retired retired package(s) purged)" >&2
else
  case "$(uname -m)" in
    aarch64|arm64) how="native arm64" ;;
    *)             how="arm64 qemu — emulated, slow" ;;
  esac
  echo "[overlay] building ${#BUILD_NAMES[@]} changed package(s) in isolated containers ($how)" >&2
fi
# --- How many at once ----------------------------------------------------------------------------
# Each package still builds in its own fresh container (above), so several can run side by side.
# The one ordering they have is `needs:`: a package installs what it needs from /repo, so it starts
# only once those have built (the scheduler below waits for them, whatever --jobs says). What the
# containers share is handled here: /ccache is handed back to the host once, at the end, and /repo
# is never chowned to the builder (the host writes stamps under it while other builds run).
#
# Why it pays even though most builds already use every core (ninja, cargo, go): under qemu a build
# spends long stretches on ONE core, in configure scripts, pacman, makepkg's packaging and
# compression, and links. Another package's compile fills those. The cap is memory, not cores: an
# emulated compile is heavier than a native one. Auto takes one job per 4 cores and per 8 GB of
# installed RAM, whichever is lower, at most 4. Installed RAM, not MemTotal: the kernel reserves some
# at boot, so 32 GB reads as about 31 GiB, and dividing by 7.5 GiB absorbs that. CI stays at 1: a
# hosted runner has 4 cores and 16 GiB, and overlay.yml fans out by package (--only) anyway.
if [ -z "$JOBS" ] || [ "$JOBS" = auto ]; then
  if [ -n "${CI:-}" ]; then
    JOBS=1
  else
    cores="$(nproc 2>/dev/null || echo 1)"
    mem_jobs="$(awk '/^MemTotal:/ { print int($2 / (7.5 * 1048576)) }' /proc/meminfo 2>/dev/null || echo 0)"
    JOBS=$(( cores / 4 )); [ "${mem_jobs:-0}" -lt "$JOBS" ] && JOBS="${mem_jobs:-0}"
    [ "$JOBS" -gt 4 ] && JOBS=4
    [ "$JOBS" -lt 1 ] && JOBS=1
  fi
fi
case "$JOBS" in ''|*[!0-9]*|0) echo "--jobs / NOVADECK_OVERLAY_JOBS must be a positive number (got '$JOBS')" >&2; exit 2 ;; esac
if [ ${#BUILD_NAMES[@]} -gt 0 ] && [ "$JOBS" -gt "${#BUILD_NAMES[@]}" ]; then JOBS=${#BUILD_NAMES[@]}; fi
# `wait -n -p` (bash 5.1) is how the scheduler learns WHICH build finished.
if [ "${BASH_VERSINFO[0]}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]}" -lt 1 ]; }; then
  echo "[overlay] bash ${BASH_VERSION} is too old for build-overlay.sh (needs 5.1 for wait -n -p)" >&2
  exit 1
fi

# Threads for the builds that do NOT pick their own: plain make runs one job unless MAKEFLAGS says
# otherwise (the builder's makepkg.conf leaves it commented out), and so does `cmake --build` over a
# Makefile generator unless CMAKE_BUILD_PARALLEL_LEVEL does. ninja, cargo and go already use every
# core. Every core per build even when several run at once: make's -l (load limit) holds back new
# jobs while the machine is busy, so it fills idle cores without piling on. Not an input of
# inputhash.sh: it changes how fast a package builds, never what it is.
THREADS="${NOVADECK_OVERLAY_THREADS:-$(nproc 2>/dev/null || echo 1)}"
case "$THREADS" in ''|*[!0-9]*|0) echo "NOVADECK_OVERLAY_THREADS must be a positive number (got '$THREADS')" >&2; exit 2 ;; esac
[ ${#BUILD_NAMES[@]} -eq 0 ] \
  || echo "[overlay] up to $JOBS build(s) at once (--jobs / NOVADECK_OVERLAY_JOBS), make -j$THREADS each" >&2

# Longest first, so the long poles (mesa, fex-emu under qemu) start at once and the short ones pack
# around them instead of starting last and running alone. Each successful build records how long it
# took in .stamps/<name>.secs; a package never timed here falls back to a rough guess, which only
# decides the order of a first run.
est_secs() {
  if [ -f "$STAMPS/$1.secs" ]; then cat "$STAMPS/$1.secs"; return; fi
  case "$1" in
    mesa|fex-emu) echo 7200 ;;
    sunshine|gamescope|scx-scheds|moonlight-qt) echo 3600 ;;
    mangohud|sddm|lsfg-vk|dosbox-staging|inputplumber) echo 1800 ;;
    *) echo 600 ;;
  esac
}
if [ ${#BUILD_NAMES[@]} -gt 1 ]; then
  mapfile -t BUILD_NAMES < <(for n in "${BUILD_NAMES[@]}"; do printf '%s %s\n' "$(est_secs "$n")" "$n"; done \
                               | sort -k1,1nr -k2,2 | cut -d' ' -f2)
fi

LOGS="$STAGE/.logs"
mkdir -p "$LOGS"
# Container names, so an interrupted run can stop them: killing the `docker run` client leaves its
# container running (and a second run would then build into the same /stage beside it).
ctr_name() { printf 'novadeck-overlay-%s-%s' "$$" "$1"; }

# The ccache every build shares is handed back to the host ONCE, after the last build, not by each
# container on its way out: one that finished early would otherwise chown /ccache away from the
# builder of one still compiling. Runs on any exit, failed builds and Ctrl-C included.
handback_shared() {
  [ "$USE_CCACHE" != 0 ] || return 0
  docker run --rm --platform linux/arm64 -e HOSTUID="$(id -u)" -e HOSTGID="$(id -g)" \
    -v "$CCACHE_HOST":/ccache "$DEVEL_REF" bash -c 'chown -R "$HOSTUID:$HOSTGID" /ccache' >&2 || true
}

# One package: its own fresh container, then its stamps. Runs in the background (a subshell), so it
# touches nothing but its own files: /stage/<name>, its artifacts in /repo, .stamps/<name>.*.
build_one() {
  local name="$1" start=$SECONDS d f
  echo "[overlay] === build $name (isolated container) ===" >&2
  # The artifacts of everything it needs (see needs: above). Built earlier in this run (the
  # scheduler starts it only after they succeed) or still fresh from a previous one; either way the
  # stamp names them.
  local need_files=()
  for d in $(needs_closure "$name"); do
    [ -f "$STAMPS/$d.files" ] || { echo "[overlay] $name needs $d, which has no build in this tree" >&2; return 1; }
    while read -r f; do
      [ -n "$f" ] && need_files+=("$f")
    done < "$STAMPS/$d.files"
  done
  [ ${#need_files[@]} -eq 0 ] || echo "[overlay] $name: installing needed overlay artifacts: ${need_files[*]}" >&2
  docker run --rm --name "$(ctr_name "$name")" --platform linux/arm64 \
    -e HOSTUID="$(id -u)" -e HOSTGID="$(id -g)" -e PKG="$name" -e USE_CCACHE="$USE_CCACHE" \
    -e NEED_FILES="${need_files[*]}" -e THREADS="$THREADS" \
    -v "$STAGE":/stage -v "$REPO_DIR":/repo "${CCACHE_MOUNT[@]}" "$DEVEL_REF" \
    bash -euo pipefail -c '
      useradd -m builder 2>/dev/null || true
      # Hand /stage/<pkg> back to the host user on ANY exit: a failed build would otherwise leave it
      # owned by builder, and the next run could not remove it. /ccache is not in this list: the
      # host hands it back once, after every build is done (handback_shared).
      trap "chown -R \"\$HOSTUID:\$HOSTGID\" \"/stage/\$PKG\" 2>/dev/null || true" EXIT
      printf "builder ALL=(ALL) NOPASSWD: ALL\n" > /etc/sudoers.d/builder
      chmod 0440 /etc/sudoers.d/builder
      pacman -Sy --noconfirm
      if [ -n "$NEED_FILES" ]; then
        need_paths=()
        for f in $NEED_FILES; do need_paths+=("/repo/$f"); done
        pacman -U --noconfirm --needed "${need_paths[@]}"
      fi
      ccache_env=()
      if [ "$USE_CCACHE" != 0 ]; then
        pacman -S --needed --noconfirm ccache
        sed -i "s/^\(BUILDENV=.*\)!ccache/\1ccache/" /etc/makepkg.conf
        grep -q "^BUILDENV=.* ccache" /etc/makepkg.conf \
          || { echo "[overlay] could not enable ccache in makepkg.conf BUILDENV" >&2; exit 1; }
        chown -R builder /ccache
        ccache_env=(CCACHE_DIR=/ccache CCACHE_MAXSIZE=20G)
        # No --zero-stats: with builds side by side it would wipe another build`s numbers mid-run,
        # so the stats printed at the end are the cache`s running totals.
      fi
      # Parallel make (THREADS in the host script). A makepkg.conf.d drop-in rather than only the
      # environment: makepkg reads its config after the environment, so a MAKEFLAGS set there would
      # win. CMAKE_BUILD_PARALLEL_LEVEL is not a makepkg setting, so the environment carries it.
      mkdir -p /etc/makepkg.conf.d
      printf "MAKEFLAGS=\"-j%s -l%s\"\n" "$THREADS" "$THREADS" > /etc/makepkg.conf.d/zz-novadeck-jobs.conf
      # PKGDEST separates what makepkg PRODUCED from what it merely DOWNLOADED. Without it the
      # copy below is a glob over the build directory, which also matches source packages a
      # PKGBUILD fetches: packages/fex-emu assembles an Arch x86 sysroot in prepare() from pinned
      # archive.archlinux.org packages, so six x86_64 .pkg.tar.zst (glibc, gcc, libstdc++,
      # lib32-*, linux-api-headers) were being copied in and repo-add`ed as installable [novadeck]
      # packages. Inert while the root arrived pre-populated by `docker export` — those names were
      # already installed, so --needed skipped them — but a from-packages bootstrap (Phase 4c)
      # resolves them for real and picks the overlay glibc 2.43 over the snapshot`s 2.42.
      # Only /stage/<pkg> goes to the builder: makepkg never writes /repo (root copies into it
      # below), and chowning all of /repo here would race the host writing another package`s stamps
      # under /repo/.stamps while builds run side by side.
      mkdir -p "/stage/$PKG/out"
      chown -R builder "/stage/$PKG"
      echo "[overlay] makepkg in /stage/$PKG" >&2
      # Git sources clone over HTTP/1.1: this image`s git 2.53 sends its protocol-v2 POST over
      # HTTP/2 and GitHub answers 103 then 401 ("could not read Username") on every GitHub source.
      ( cd "/stage/$PKG" && sudo -u builder \
          env PKGDEST="/stage/$PKG/out" "${ccache_env[@]}" CMAKE_BUILD_PARALLEL_LEVEL="$THREADS" \
              GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.version GIT_CONFIG_VALUE_0=HTTP/1.1 \
          makepkg -sf --noconfirm --nocheck --skippgpcheck --noprogressbar )
      for f in "/stage/$PKG/out"/*.pkg.tar.zst; do
        cp "$f" /repo/
        chown "$HOSTUID:$HOSTGID" "/repo/${f##*/}"
      done
      if [ "$USE_CCACHE" != 0 ]; then
        sudo -u builder env "${ccache_env[@]}" ccache --show-stats >&2
      fi
    '

  # Record this package's artifacts and purge any it produced last time but no longer does
  # (e.g. a pkgver/pkgrel bump renamed the file) so stale versions never linger in the repo.
  # Only after a SUCCESSFUL build do we write the stamp — a failed build (set -e) leaves the
  # old hash so the next run retries.
  local produced=("$STAGE/$name"/out/*.pkg.tar.zst) new_basenames=() old keep b
  [ ${#produced[@]} -gt 0 ] || { echo "[overlay] $name: makepkg produced no package" >&2; return 1; }
  for f in "${produced[@]}"; do new_basenames+=("$(basename "$f")"); done
  if [ -f "$STAMPS/$name.files" ]; then
    while read -r old; do
      [ -n "$old" ] || continue
      keep=0; for b in "${new_basenames[@]}"; do [ "$b" = "$old" ] && keep=1 && break; done
      [ "$keep" = 0 ] && rm -f "${REPO_DIR:?}/${old:?}"
    done < "$STAMPS/$name.files"
  fi
  printf '%s\n' "${new_basenames[@]}" > "$STAMPS/$name.files"
  printf '%s\n' "${HASH[$name]}"      > "$STAMPS/$name.hash"
  printf '%s\n' "$(( SECONDS - start ))" > "$STAMPS/$name.secs"
}

# The scheduler. A package starts when a slot is free and every package it needs that this run
# builds has built; among those ready, longest first. Every build runs to the end even when another
# fails, and a good build keeps its stamp, so the next run redoes only what failed — except a package
# whose need failed, which is not started at all (it would install the stale artifact, or none).
# Any failure still fails the run before the index step. One at a time, a build's output streams as
# it always has; side by side it goes only to .logs/<name>.log (tail -f it to follow one), and a
# failed build's last lines are printed here. Either way the log is kept.
declare -A IN_RUN=() STATE=() RUNNING=()
for name in "${BUILD_NAMES[@]}"; do IN_RUN["$name"]=1; done
QUEUE=("${BUILD_NAMES[@]}")
FAILED=()
started_at=$SECONDS
fmt_secs() { printf '%dh%02dm' $(( $1 / 3600 )) $(( $1 % 3600 / 60 )); }

# Prints ready | wait | blocked:<need> for a queued package.
readiness() {
  local d
  for d in $(needs_closure "$1"); do
    [ -n "${IN_RUN[$d]:-}" ] || continue
    case "${STATE[$d]:-}" in
      built) ;;
      failed) echo "blocked:$d"; return ;;
      *) echo wait; return ;;
    esac
  done
  echo ready
}
reap_one() {
  local pid="" rc=0 name
  wait -n -p pid || rc=$?
  name="${RUNNING[$pid]}"; unset "RUNNING[$pid]"
  if [ "$rc" -eq 0 ]; then
    STATE["$name"]=built
    echo "[overlay] === $name: built in $(fmt_secs "$(cat "$STAMPS/$name.secs")") (${#RUNNING[@]} still running) ===" >&2
  else
    STATE["$name"]=failed; FAILED+=("$name")
    if [ "$JOBS" -eq 1 ]; then
      echo "[overlay] === $name: FAILED (exit $rc) ===" >&2
    else
      echo "[overlay] === $name: FAILED (exit $rc); last lines of ${LOGS#"$ROOT"/}/$name.log: ===" >&2
      tail -n 40 "$LOGS/$name.log" | sed "s/^/[$name] /" >&2
    fi
  fi
}
# Start the first ready package in QUEUE; drop any whose need failed. Returns 1 if none started.
start_next() {
  local i name r
  for i in "${!QUEUE[@]}"; do
    name="${QUEUE[$i]}"
    r="$(readiness "$name")"
    case "$r" in
      blocked:*)
        unset "QUEUE[$i]"; STATE["$name"]=failed; FAILED+=("$name")
        echo "[overlay] === $name: NOT BUILT, it needs ${r#blocked:}, which failed ===" >&2 ;;
      ready)
        unset "QUEUE[$i]"
        if [ "$JOBS" -eq 1 ]; then
          ( build_one "$name" 2>&1 | tee "$LOGS/$name.log" >&2 ) &
        else
          echo "[overlay] === start $name (est. $(fmt_secs "$(est_secs "$name")"), log: ${LOGS#"$ROOT"/}/$name.log) ===" >&2
          build_one "$name" > "$LOGS/$name.log" 2>&1 &
        fi
        RUNNING[$!]="$name"
        return 0 ;;
    esac
  done
  return 1
}
if [ ${#BUILD_NAMES[@]} -gt 0 ]; then
  trap handback_shared EXIT
  trap 'kill $(jobs -p) 2>/dev/null
        for n in "${RUNNING[@]}"; do docker rm -f "$(ctr_name "$n")" >/dev/null 2>&1 || true; done
        exit 130' INT TERM
fi
while [ ${#QUEUE[@]} -gt 0 ] || [ ${#RUNNING[@]} -gt 0 ]; do
  if [ ${#RUNNING[@]} -lt "$JOBS" ] && [ ${#QUEUE[@]} -gt 0 ] && start_next; then continue; fi
  # Nothing could start. With nothing running either, every queued package waits on one that never
  # will build; the topological check above makes that impossible, so say so rather than spin.
  if [ ${#RUNNING[@]} -eq 0 ]; then
    [ ${#QUEUE[@]} -eq 0 ] && break
    echo "[overlay] scheduler stuck: ${QUEUE[*]} wait on packages that are not building" >&2
    exit 1
  fi
  reap_one
done
if [ ${#BUILD_NAMES[@]} -gt 0 ]; then
  echo "[overlay] builds done in $(fmt_secs $(( SECONDS - started_at ))): $(( ${#BUILD_NAMES[@]} - ${#FAILED[@]} )) built, ${#FAILED[@]} failed" >&2
fi
if [ ${#FAILED[@]} -gt 0 ]; then
  echo "[overlay] FAILED: ${FAILED[*]}. Not indexing the repo; their old stamps stay, so the next run retries them" >&2
  exit 1
fi

# Re-index the repo db from ALL present artifacts (repo-add is an arm64 tool). Rebuild it from
# scratch each time so entries for purged/renamed packages never linger. Hand the artifacts back
# to the host build user so re-runs and make clean-overlay work WITHOUT root.
#
# This repo is ARCH-SCOPED (work/repo/$ARCH), so an artifact for another architecture in it is
# wrong by construction — index only $ARCH and `any`, and DELETE anything else rather than leave
# a file the db no longer mentions. That is a second line behind the PKGDEST fix above: PKGDEST
# stops foreign packages arriving, this clears the ones an older build already deposited (the
# fex-emu x86 sysroot) without waiting for a fex-emu rebuild to purge them by file manifest.
#
# --no-index exists BECAUSE this step is global. A per-package CI job holds only its own
# artifacts, so indexing there would write a db describing a subset — and the foreign-arch purge
# above would delete every OTHER package's artifacts as "not mine" if they ever shared a workspace.
# The job publishes its package and stops; the consumer that reassembles the full repo indexes it.
if [ "$DO_INDEX" -eq 0 ]; then
  echo "[overlay] --no-index: skipping the repo db (caller will index the assembled repo)" >&2
else
echo "[overlay] indexing repo db" >&2
docker run --rm --platform linux/arm64 \
  -e HOSTUID="$(id -u)" -e HOSTGID="$(id -g)" -e ARCH="$ARCH" \
  -v "$REPO_DIR":/repo "$DEVEL_REF" \
  bash -euo pipefail -c '
    cd /repo
    shopt -s nullglob
    for f in *.pkg.tar.zst; do
      case "$f" in
        *-"$ARCH".pkg.tar.zst|*-any.pkg.tar.zst) ;;
        *) echo "[overlay] dropping foreign-arch artifact from an $ARCH repo: $f" >&2; rm -f "$f" ;;
      esac
    done
    rm -f novadeck.db.tar.zst novadeck.db novadeck.files.tar.zst novadeck.files
    repo-add novadeck.db.tar.zst *.pkg.tar.zst
    chown -R "$HOSTUID:$HOSTGID" /repo
  ' >&2
fi

# NOTE: we do NOT advance work/repo/<arch>/.overlay.stamp here. The Makefile's $(OVERLAY_STAMP) rule
# owns it, keyed on the CONTENT hash of the re-indexed novadeck.db — so a real re-index (db content
# changed) advances the stamp and rebuilds the base within the SAME make run, while the db-mtime bump
# on a no-op run (above) does not cascade. Touching it here too was redundant AND could only advance
# it as a side effect the same make invocation never re-stat'd (the stale-mtime miss the rule fixes).
echo "[overlay] built repo: ${REPO_DIR#"$ROOT"/}" >&2
ls -1 "$REPO_DIR"/*.pkg.tar.zst >&2
