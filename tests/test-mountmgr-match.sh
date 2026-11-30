#!/usr/bin/env bash
# Offline check for the mountmgr match-rule audit module (packages/novadeck-mountmgr-match).
#
#   tests/test-mountmgr-match.sh
#
# WHAT IT PROVES. The module is built from the package's own patch and loaded with LD_AUDIT into a
# process that does what Wine's mountmgr.so does: dlopen a libdbus at RTLD_NOW, resolve
# dbus_bus_add_match / dbus_bus_remove_match through dlsym(handle, ...), and subscribe with the
# wide PropertiesChanged rule. The stand-in libdbus prints every rule it is handed, so the output
# shows exactly what would reach the bus:
#   - mountmgr.so's wide rule arrives narrowed to UDisks2, on add AND remove (a remove that named
#     the wide rule after an add that sent the narrow one would leave the match installed);
#   - any other rule from mountmgr.so arrives untouched (the module retires itself once Wine
#     narrows the rule);
#   - an identical library under any other name is not touched (only mountmgr.so's bindings are
#     reported to the module);
#   - without LD_AUDIT nothing changes;
#   - a dlsym hook preloaded the way Steam's overlay is (it fetches the real dlsym with
#     dlvsym(RTLD_NEXT, "dlsym")) still gets the REAL dlsym. glibc reports that lookup to the
#     module too, and the first build handed the hook the module's wrapper instead: every
#     RTLD_DEFAULT lookup through the overlay then ran from the audit namespace and came back NULL,
#     Wine's ntdll missed its preloader's wine_main_preload_info, and every Proton game died at
#     startup ("failed to map the shared user data: c0000018", Pocket FIT, 2026-11-29).
# Plus the wiring: novadeck-steam names the path the PKGBUILD installs, and the base installs it.
#
# NOT covered: pressure-vessel carrying LD_AUDIT into the container, and the real mountmgr. Those
# need a device (busctl monitor while a game runs). The fixtures are compiled with the host cc;
# they never ship, the package is built in the overlay container.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT/packages/novadeck-mountmgr-match"
PATCH="$PKG/patches/0001-add-the-mountmgr-match-audit-module.patch"
STEAM="$ROOT/rootfs/overlay/usr/bin/novadeck-steam"
BASE="$ROOT/rootfs/customize-base.sh"

fails=0
pass() { echo "PASS $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

command -v cc >/dev/null || { echo "test-mountmgr-match: no cc on PATH; cannot build the fixtures" >&2; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/src"
patch -s -p1 -d "$TMP/src" <"$PATCH" || { echo "test-mountmgr-match: the package patch does not apply" >&2; exit 1; }

WIDE="type='signal',interface='org.freedesktop.DBus.Properties'"
NARROW="$WIDE,sender='org.freedesktop.UDisks2',path_namespace='/org/freedesktop/UDisks2'"
OTHER="type='signal',interface='org.freedesktop.DBus.ObjectManager',path='/org/freedesktop/UDisks2'"

cat >"$TMP/fakedbus.c" <<'EOF'
#include <stdio.h>
void dbus_bus_add_match(void *c, const char *rule, void *e) { (void)c; (void)e; printf("add %s\n", rule); }
void dbus_bus_remove_match(void *c, const char *rule, void *e) { (void)c; (void)e; printf("remove %s\n", rule); }
EOF

cat >"$TMP/mountmgr.c" <<EOF
#include <dlfcn.h>
#include <stdio.h>
typedef void (*match_fn)(void *, const char *, void *);
void run(const char *tag)
{
  void *h = dlopen("libdbus-1.so.3", RTLD_NOW);
  match_fn add, rm;
  if (!h) { printf("%s: dlopen failed\n", tag); return; }
  add = (match_fn)dlsym(h, "dbus_bus_add_match");
  rm = (match_fn)dlsym(h, "dbus_bus_remove_match");
  printf("[%s]\n", tag);
  fflush(stdout);
  add(0, "$WIDE", 0);
  add(0, "$OTHER", 0);
  rm(0, "$WIDE", 0);
  fflush(stdout);
}
EOF

cat >"$TMP/host.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv)
{
  for (int i = 1; i < argc; i++) {
    void *h = dlopen(argv[i], RTLD_NOW);
    void (*run)(const char *);
    if (!h) { printf("dlopen %s: %s\n", argv[i], dlerror()); return 1; }
    run = (void (*)(const char *))dlsym(h, "run");
    run(argv[i]);
  }
  return 0;
}
EOF

cc -O2 -Wall -Wextra -Werror -shared -fPIC -fvisibility=hidden \
    -o "$TMP/libmatch.so" "$TMP/src/mountmgr_match.c" || { bad "the module builds warning-free"; exit 1; }
pass "the module builds warning-free"
cc -shared -fPIC -Wl,-soname,libdbus-1.so.3 -o "$TMP/libdbus-1.so.3" "$TMP/fakedbus.c" &&
  mkdir -p "$TMP/a" "$TMP/b" &&
  cc -shared -fPIC -o "$TMP/a/mountmgr.so" "$TMP/mountmgr.c" &&
  cc -shared -fPIC -o "$TMP/b/winebus.so" "$TMP/mountmgr.c" &&
  cc -o "$TMP/host" "$TMP/host.c" || { echo "test-mountmgr-match: fixtures failed to build" >&2; exit 1; }

expect() {  # expect <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else bad "$1"; printf '      got:  %s\n      want: %s\n' "$2" "$3"; fi
}

audited=$(LD_LIBRARY_PATH="$TMP" LD_AUDIT="$TMP/libmatch.so" "$TMP/host" "$TMP/a/mountmgr.so" "$TMP/b/winebus.so" 2>"$TMP/stderr")
plain=$(LD_LIBRARY_PATH="$TMP" "$TMP/host" "$TMP/a/mountmgr.so" 2>/dev/null)

section() { printf '%s\n' "$audited" | sed -n "/^\[.*$1\]\$/,/^\[/p" | grep -v '^\['; }
mm=$(section mountmgr.so)
other=$(section winebus.so)

expect "mountmgr's wide rule is narrowed on add" "$(printf '%s\n' "$mm" | sed -n 1p)" "add $NARROW"
expect "any other mountmgr rule passes untouched" "$(printf '%s\n' "$mm" | sed -n 2p)" "add $OTHER"
expect "the remove names the same narrowed rule" "$(printf '%s\n' "$mm" | sed -n 3p)" "remove $NARROW"
expect "another library's identical rule is left alone" "$(printf '%s\n' "$other" | sed -n 1p)" "add $WIDE"
expect "without LD_AUDIT nothing changes" "$(printf '%s\n' "$plain" | sed -n 2p)" "add $WIDE"
expect "the narrowing is announced once per process" "$(grep -c 'narrowed to UDisks2' "$TMP/stderr")" "1"

# --------------------------------------------- a preloaded dlsym hook keeps the real dlsym ---
# The overlay's shape: a preloaded library that exports dlsym and forwards to the real one, fetched
# with dlvsym(RTLD_NEXT). Wine's shape: the executable exports wine_main_preload_info and a
# dlopen()ed library (ntdll.so) finds it with dlsym(RTLD_DEFAULT, ...).
cat >"$TMP/hook.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
void *dlsym(void *handle, const char *name)
{
  static void *(*real)(void *, const char *);
  if (!real) real = (void *(*)(void *, const char *))dlvsym(RTLD_NEXT, "dlsym", "GLIBC_2.34");
  return real(handle, name);
}
EOF
cat >"$TMP/wineexe.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
__attribute__((visibility("default"))) const void *wine_main_preload_info = (void *)0x1234;
int main(int argc, char **argv)
{
  void *h = dlopen(argv[1], RTLD_NOW);
  void *(*probe)(void) = h ? (void *(*)(void))dlsym(h, "probe") : 0;
  printf("%s\n", probe && probe() == (void *)&wine_main_preload_info ? "found" : "missing");
  return 0;
}
EOF
cat >"$TMP/ntdll.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
void *probe(void) { return dlsym(RTLD_DEFAULT, "wine_main_preload_info"); }
EOF
cc -shared -fPIC -o "$TMP/hook.so" "$TMP/hook.c" &&
  cc -rdynamic -o "$TMP/wineexe" "$TMP/wineexe.c" &&
  cc -shared -fPIC -o "$TMP/ntdll.so" "$TMP/ntdll.c" || { echo "test-mountmgr-match: hook fixtures failed to build" >&2; exit 1; }
expect "RTLD_DEFAULT through a preloaded dlsym hook still resolves" \
  "$(LD_PRELOAD="$TMP/hook.so" LD_AUDIT="$TMP/libmatch.so" "$TMP/wineexe" "$TMP/ntdll.so" 2>&1)" "found"

# ------------------------------------------------------------------------------------ wiring ---
installed=$(sed -n 's/.*install -Dm755 \([^ ]*\.so\) -t "${pkgdir}\(\/[^"]*\)".*/\2\/\1/p' "$PKG/PKGBUILD")
named=$(sed -n 's/^ *echo LD_AUDIT=\(.*\)$/\1/p' "$STEAM")
expect "novadeck-steam names the module the package installs" "$named" "$installed"
grep -q '^PKGS=(.* novadeck-mountmgr-match ' "$BASE" && pass "the base installs the package" \
  || bad "the base installs the package"

echo
echo "test-mountmgr-match: $([ "$fails" -eq 0 ] && echo "all checks passed" || echo "$fails failed")"
exit $((fails > 0))
