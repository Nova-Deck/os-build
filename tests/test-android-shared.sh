#!/usr/bin/env bash
# Offline checks for the SHARED Android container: Google Play, the framework fix, and the names
# that tie novadeck-android, its user unit and gamescope patch 0023 together.
#
# Most of what can go wrong here is a NAME drifting between files that never import each other:
#   rootfs/overlay/usr/bin/novadeck-android          the runtime (service body + Steam title commands)
#   rootfs/overlay/usr/lib/systemd/user/novadeck-android.service
#   packages/gamescope/patches/0023-*.patch          matches the unit name in the client's cgroup, and
#                                                    reads the root property novadeck-android sets
#   packages/lepton-framework/                       the tools novadeck-android builds the framework
#                                                    fix with, staged where it reads them
#   packages/android-gapps/payload.pin               the SDK the Play set is for
#   rootfs/lib-assemble-storage.sh                   stages both payloads OUTSIDE the guestos slot
# None of these fail at build time when they disagree. They fail on a device, silently: focus and
# touch go to the wrong window, or Play is simply absent from the guest.
#
# Runs on the host with no root, no device and no build.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$ROOT/rootfs/overlay/usr/bin/novadeck-android"
URLHELPER="$ROOT/rootfs/overlay/usr/bin/novadeck-steam-url"
UNIT="$ROOT/rootfs/overlay/usr/lib/systemd/user/novadeck-android.service"
SETUP_UNIT="$ROOT/rootfs/overlay/usr/lib/systemd/user/novadeck-android-setup.service"
SETUP_WANTS="$ROOT/rootfs/overlay/usr/lib/systemd/user/default.target.wants/novadeck-android-setup.service"
PATCH="$(compgen -G "$ROOT/packages/gamescope/patches/0023-*.patch" | head -n1)"
GS_PIN="$ROOT/packages/gamescope/source.pin"
GAPPS_PIN="$ROOT/packages/android-gapps/payload.pin"
FW_PIN="$ROOT/packages/lepton-framework/framework.pin"
FW_BUILD="$ROOT/packages/lepton-framework/build.sh"
COMPILE="$ROOT/packages/lepton-framework/compile-odex.sh"
RESTORE="$ROOT/packages/lepton-framework/restore-services.py"
REPACK="$ROOT/packages/lepton-framework/repack-jar.py"
INPUTFIX="$ROOT/packages/lepton-framework/patch-inputreader.py"
ASSEMBLE="$ROOT/rootfs/lib-assemble-storage.sh"
KEYLAYOUT="$ROOT/rootfs/android-shared/system/usr/keylayout/Vendor_28de_Product_11ff.kl"
MAKEFILE="$ROOT/Makefile"

PASS=0; FAIL=0
ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL + 1)); }

for f in "$RUNTIME" "$URLHELPER" "$UNIT" "$SETUP_UNIT" "$PATCH" "$GS_PIN" "$GAPPS_PIN" "$FW_PIN" \
         "$FW_BUILD" "$COMPILE" "$RESTORE" "$REPACK" "$INPUTFIX" "$ASSEMBLE" "$KEYLAYOUT" "$MAKEFILE"; do
    [[ -f $f ]] || { echo "missing input: ${f:-0023 patch}" >&2; exit 1; }
done

pin_field() { sed -n "s/^$2:[[:space:]]*//p" "$1" | head -1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

echo "names shared across files"

# 1. The unit name. gamescope flags the Android window by finding it in the client's cgroup path.
unit_name="$(basename "$UNIT")"
grep -q "^UNIT=$unit_name\$" "$RUNTIME" \
    && ok "novadeck-android drives $unit_name" \
    || bad "novadeck-android's UNIT= is not $unit_name"
grep -qF "\"$unit_name\"" "$PATCH" \
    && ok "gamescope 0023 looks for $unit_name in the cgroup" \
    || bad "gamescope 0023 does not match $unit_name -- the shared Android window would never be flagged"

# 2. The root property the runtime sets and gamescope reads.
atom="$(grep -o 'XInternAtom([^)]*"\([A-Z_]*\)"' "$PATCH" | grep -o '"NOVADECK_[A-Z_]*"' | tr -d '"' | head -n1)"
if [[ -n $atom ]] && grep -q -- "-set $atom " "$RUNTIME"; then
    ok "both sides use the $atom root property"
else
    bad "the root property differs between gamescope 0023 (${atom:-none}) and novadeck-android"
fi

# 3. 0023 is actually applied.
grep -qF "$(basename "$PATCH")" "$GS_PIN" \
    && ok "0023 is in gamescope's source.pin" \
    || bad "0023 is not in source.pin -- the runtime would set a property nothing reads"

# 4. The framework-fix tools: staged where the runtime reads them, and every file it reads is one
#    the assembler stages.
tools="$(sed -n 's/^fw_tools="\(.*\)"$/\1/p' "$ASSEMBLE")"
grep -q "^FW_TOOLS=/$tools\$" "$RUNTIME" \
    && ok "the runtime reads the framework tools where the assembler stages them (/$tools)" \
    || bad "novadeck-android's FW_TOOLS differs from the assembler's fw_tools (${tools:-none})"
missing=""
for f in $(grep -o '\${FW_TOOLS}/[A-Za-z0-9._-]*' "$RUNTIME" | sed 's|.*/||' | sort -u); do
    grep -q "$f" <(sed -n '/^fw_tools=/,/^chmod 0644/p' "$ASSEMBLE") || missing+=" $f"
done
[[ -z $missing ]] && ok "every framework tool the runtime uses is staged" \
    || bad "the runtime uses framework tools the assembler never stages:$missing"

# 5. The Lepton edits the runtime makes are all gated on its own variable, so a normal Steam launch
#    of an Android title runs Valve's code unchanged.
gated="$(awk '/^patch_lepton\(\)/,/^EOF$/' "$RUNTIME" | grep -c 'NOVADECK_ANDROID_\(OVERLAY\|PROPS\)')"
[[ $gated -ge 3 ]] \
    && ok "the Lepton edits that change a container are gated on NOVADECK_ANDROID_* ($gated)" \
    || bad "a Lepton edit is not gated on NOVADECK_ANDROID_* -- it would change Valve's own titles"

# The cgroup edit: an Android 11 guest stays in the service cgroup (--cgroups=disabled); any newer
# guest takes Lepton's own slice path, which podman refuses alongside --cgroups=disabled. A copy an
# older novadeck-android patched is upgraded in place, never given a second block.
H="$TMP/patchhome"; L="$H/.local/share/Steam/steamapps/common/Lepton"
mkdir -p "$L/liblepton"; : >"$L/lepton"; : >"$L/liblepton/liblepton.sh"; : >"$L/liblepton/properties.sh"
base='setup_podman_base() {
    # namespaces
    podman_cmdline --pid=private --ipc=private --uts=private
}'
cgroup_args() {  # SDK -> what the patched function hands podman, on one line
    ( SDK="$1"; podman_cmdline() { printf '%s ' "$@"; }; android_sdk_version() { echo "$SDK"; }
      NOVADECK_ANDROID_OVERLAY=x; source "$L/liblepton/mounting.sh"; setup_podman_base )
}
check_cgroup_edit() {  # LABEL
    HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null
    HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null      # twice: idempotent
    local blocks
    blocks="$(grep -c -- '--cgroups=disabled' "$L/liblepton/mounting.sh")"
    if [[ $blocks == 1 && "$(cgroup_args 30)" == "--cgroups=disabled --pid"* && "$(cgroup_args 34)" != *cgroups=disabled* ]]; then
        ok "$1: an SDK-30 guest gets --cgroups=disabled, an SDK-34 guest does not (one block)"
    else
        bad "$1: blocks=$blocks, SDK 30 -> '$(cgroup_args 30)', SDK 34 -> '$(cgroup_args 34)'"
    fi
}
printf '%s\n' "$base" >"$L/liblepton/mounting.sh"
check_cgroup_edit "a stock Lepton"
printf '%s\n' "$base" | sed 's|^    # namespaces$|    # novadeck-android: stay in the service cgroup\n    if [[ -n "${NOVADECK_ANDROID_OVERLAY:-}" ]]; then\n        podman_cmdline --cgroups=disabled\n    fi\n\n    # namespaces|' \
    >"$L/liblepton/mounting.sh"
grep -q 'stay in the service cgroup' "$L/liblepton/mounting.sh" || bad "could not build the old patched copy"
check_cgroup_edit "a copy patched by the previous novadeck-android"

# Lepton writes the device model into its runtime props on every start: the certified identity's
# model for the guest's SDK (NOVADECK_ANDROID_MODEL), not a hard-coded Pixel 5. A copy the previous
# novadeck-android patched is upgraded in place.
props_base='set_props() {
    props_echo "ro.product.model=Lepton"
    props_echo "ro.product.manufacturer=Valve"
}'
lepton_props() {  # MODEL -> the two props the patched set_props writes
    ( props_echo() { printf '%s;' "$1"; }; NOVADECK_ANDROID_PROPS=1 NOVADECK_ANDROID_MODEL="$1"
      source "$L/liblepton/properties.sh"; set_props )
}
printf '%s\n' "$props_base" >"$L/liblepton/properties.sh"; HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null
first="$(lepton_props 'Pixel 8')"
printf '%s\n' "$props_base" | sed 's|^    props_echo "ro.product.model=Lepton"$|    # novadeck-android: certified identity\n    if [[ -n "${NOVADECK_ANDROID_PROPS:-}" ]]; then\n        props_echo "ro.product.model=Pixel 5"\n        props_echo "ro.product.manufacturer=Google"\n    else\n&|; s|^    props_echo "ro.product.manufacturer=Valve"$|&\n    fi|' \
    >"$L/liblepton/properties.sh"
HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null
[[ $first == "ro.product.model=Pixel 8;ro.product.manufacturer=Google;" && "$(lepton_props 'Pixel 8')" == "$first" \
   && "$(grep -c 'novadeck-android: certified identity' "$L/liblepton/properties.sh")" == 1 ]] \
    && ok "Lepton's runtime model is the identity's (Pixel 8 on 14), on a stock and an already-patched copy" \
    || bad "Lepton runtime props: stock '$first', upgraded '$(lepton_props 'Pixel 8')'"
# DNS on an Android 14 guest: Lepton's generated ipconfig.txt also goes over the tethering module's
# copy (apexdata), which Lepton 14's bake ships stale; an SDK-30 guest's mounts are Valve's alone.
cat >>"$L/liblepton/mounting.sh" <<'MOUNTS'
setup_eth() {
    DATA_OVERLAY="$(data_mount_path)"
    mkdir -p "${DATA_OVERLAY}/misc/ethernet"
    touch "${DATA_OVERLAY}/misc/ethernet/ipconfig.txt"
    podman_mount_entry "$(prefix)/ipconfig.txt" "/data/misc/ethernet/ipconfig.txt" rw
}
MOUNTS
HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null
ETH=misc/apexdata/com.android.tethering/misc/ethernet/ipconfig.txt
eth_mounts() {  # SDK -> the /data targets setup_eth mounts
    ( SDK="$1"; podman_cmdline() { :; }; android_sdk_version() { echo "$SDK"; }
      podman_mount_entry() { printf '%s ' "$2"; }; prefix() { echo "$TMP/prefix"; }
      data_mount_path() { echo "$TMP/upper"; }; BAKED_SYSTEM_DATA_DIR="$TMP/bake"
      NOVADECK_ANDROID_OVERLAY=x; source "$L/liblepton/mounting.sh"; setup_eth )
}
rm -rf "$TMP/upper" "$TMP/bake"; mkdir -p "$TMP/bake/${ETH%/*}"; : >"$TMP/bake/$ETH"
m34="$(eth_mounts 34)"; m30="$(eth_mounts 30)"
[[ "$m34" == "/data/misc/ethernet/ipconfig.txt /data/$ETH " && "$m30" == "/data/misc/ethernet/ipconfig.txt " ]] \
    && ok "an SDK-34 guest gets the generated ipconfig.txt over the tethering module's copy too; SDK 30 does not" \
    || bad "ipconfig mounts: SDK 34 '$m34', SDK 30 '$m30'"
[[ ! -e "$TMP/upper/$ETH" ]] && ok "a target the bake already has is not created in the container's data" \
    || bad "the bake's ipconfig.txt was shadowed by a new one in the container's data"
rm -rf "$TMP/upper" "$TMP/bake"; eth_mounts 34 >/dev/null
[[ -f "$TMP/upper/$ETH" ]] && ok "a target neither layer has is created before the bind" \
    || bad "no target for the tethering ipconfig.txt bind"
# Lepton tool v3.2.3 mounts the tethering copy itself. A second bind of the same destination makes
# podman refuse the container ("duplicate mount destination"), so ours steps aside -- on a stock
# copy, and on one an earlier novadeck-android already edited before Steam's update landed.
valve_eth='    podman_mount_entry "$(prefix)/ipconfig.txt" "/data/misc/apexdata/com.android.tethering/misc/ethernet/ipconfig.txt" rw'
legacy_eth='    podman_mount_entry "$(prefix)/ipconfig.txt" "/data/misc/ethernet/ipconfig.txt" rw'
check_eth_once() {  # LABEL
    HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null
    HOME="$H" bash "$RUNTIME" patch-lepton 2>/dev/null      # twice: idempotent
    local m34; m34="$(eth_mounts 34)"
    [[ "$m34" == "/data/misc/ethernet/ipconfig.txt /data/$ETH " ]] && ! grep -q 'NOVADECK_ETH' "$L/liblepton/mounting.sh" \
        && ok "$1: the tethering copy is mounted once, by Lepton itself" \
        || bad "$1: SDK-34 mounts '$m34'"
}
add_valve_eth() {  # after the LAST line of the legacy mount's block, as v3.2.3 has it
    python3 - "$L/liblepton/mounting.sh" "$legacy_eth" "$valve_eth" <<'PY'
import sys
p, legacy, valve = sys.argv[1:]
lines = open(p).read().split("\n")
i = lines.index(legacy) + 1
if i < len(lines) and "novadeck-android: Android 14 reads" in lines[i]:
    i = lines.index("    fi", i) + 1                 # past our block, where Steam's copy would have it
lines.insert(i, valve)
open(p, "w").write("\n".join(lines))
PY
}
# A stock v3.2.3: the legacy mount followed by Valve's own tethering mount.
sed -i '/novadeck-android: Android 14 reads the Ethernet/,/^    fi$/d' "$L/liblepton/mounting.sh"
add_valve_eth; check_eth_once "a stock v3.2.3 Lepton"
# A copy the committed runtime edited (our block present), then given Valve's line.
sed -i "\|$(printf '%s' "$valve_eth" | sed 's/[][\.*^$|]/\\&/g')|d" "$L/liblepton/mounting.sh"
git -C "$ROOT" show HEAD:rootfs/overlay/usr/bin/novadeck-android >"$TMP/runtime.head"
HOME="$H" bash "$TMP/runtime.head" patch-lepton 2>/dev/null
grep -q 'NOVADECK_ETH' "$L/liblepton/mounting.sh" || bad "could not build the copy the committed runtime edited"
add_valve_eth; check_eth_once "a v3.2.3 Lepton our earlier edit already reached"

echo
echo "user units"

grep -q '^ExecStart=/usr/bin/novadeck-android daemon$' "$UNIT" \
    && ok "the service runs the daemon" || bad "novadeck-android.service does not run 'novadeck-android daemon'"
grep -q '^KillMode=mixed$' "$UNIT" \
    && ok "KillMode=mixed, so Lepton stops its own container" \
    || bad "KillMode is not mixed -- systemd would kill podman under Lepton's feet"
# The guest inherits RLIMIT_NICE from this unit: at the default 0, binder cannot even reset a thread
# to nice 0 and the kernel logs "RLIMIT_NICE not set" for each try. -8 matches the games' ceiling.
LIMITS="$ROOT/rootfs/overlay/etc/security/limits.d/15-proton-nice.conf"
grep -q '^LimitNICE=-8$' "$UNIT" \
    && ok "LimitNICE=-8, so binder can set the guest's thread priorities" \
    || bad "novadeck-android.service has no LimitNICE=-8 -- the kernel log fills with 'binder: RLIMIT_NICE not set'"
grep -Eq '^\*[[:space:]]+hard[[:space:]]+nice[[:space:]]+-8$' "$LIMITS" \
    && ok "it matches the hard nice ceiling games get (15-proton-nice.conf)" \
    || bad "15-proton-nice.conf no longer grants -8 -- re-check LimitNICE in novadeck-android.service against it"
grep -q '^ConditionUser=deck$' "$UNIT" && grep -q '^ConditionUser=deck$' "$SETUP_UNIT" \
    && ok "both units run for deck only" || bad "a unit is missing ConditionUser=deck"
[[ -L $SETUP_WANTS && "$(readlink "$SETUP_WANTS")" == /usr/lib/systemd/user/novadeck-android-setup.service ]] \
    && ok "the Play Store title is added at login (default.target.wants)" \
    || bad "novadeck-android-setup.service is not wanted by default.target"
for f in "$RUNTIME" "$URLHELPER"; do
    [[ -x $f ]] && ok "$(basename "$f") is executable" || bad "$(basename "$f") is not executable"
done
bash -n "$RUNTIME" && ok "novadeck-android parses" || bad "novadeck-android has a syntax error"
sh -n "$URLHELPER" && ok "novadeck-steam-url parses" || bad "novadeck-steam-url has a syntax error"
grep -q -- '-ifrunning' "$URLHELPER" \
    && ok "novadeck-steam-url only forwards to a running client (-ifrunning)" \
    || bad "novadeck-steam-url could start a second Steam client"

echo
echo "the Play payload"

sdk="$(pin_field "$GAPPS_PIN" sdk)"
[[ $sdk =~ ^[0-9]+$ ]] && ok "payload.pin names its guest SDK ($sdk)" || bad "payload.pin has no numeric sdk:"
for k in mtg11_sha256 phonesky_sha256 keyboard_sha256; do
    [[ "$(pin_field "$GAPPS_PIN" "$k")" =~ ^[0-9a-f]{64}$ ]] \
        && ok "$k is a sha256" || bad "$k is not a 64-hex sha256"
done
# The Android 14 set (Lepton 14): every member verified, out of the same zip the SDK-30 Play Store
# comes from, and Play services at the SDK-30 set's path, so an 11 -> 14 move keeps its code path.
P34="$ROOT/packages/android-gapps/payload-sdk34.pin"
[[ "$(pin_field "$P34" sdk)" == 34 ]] && ok "payload-sdk34.pin is for SDK 34" || bad "payload-sdk34.pin: sdk is not 34"
rows="$(sed -n 's/^member:[[:space:]]*//p' "$P34")"
badrows="$(awk 'NF < 2 || NF > 3 || $2 !~ /^[0-9a-f]{64}$/' <<<"$rows")"
[[ -n $rows && -z $badrows ]] && ok "every SDK-34 member is pinned by sha256 ($(wc -l <<<"$rows") members)" \
    || bad "payload-sdk34.pin rows without a sha256: $badrows"
[[ "$(pin_field "$P34" zip_url)" == "$(pin_field "$GAPPS_PIN" mtg14_url)" ]] \
    && ok "both sets read the same MindTheGapps 14 zip" || bad "payload-sdk34.pin zip_url and payload.pin mtg14_url differ"
dests="$(awk '{print ($3 != "" ? $3 : $1)}' <<<"$rows")"
missing=""
for f in system/product/priv-app/Phonesky/Phonesky.apk \
         system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk \
         system/system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk; do
    grep -qx "$f" <<<"$dests" || missing+=" $f"
done
[[ -z $missing ]] && ok "the SDK-34 set lands at the SDK-30 set's paths (Play services keeps its code path)" \
    || bad "the SDK-34 set misses:$missing"
grep -qF 'payload.pin:out payload-sdk34.pin:out-sdk34' "$ASSEMBLE" \
    && ok "the assembler stages both sets, each under its own sdk<N>" || bad "the assembler does not stage the SDK-34 set"
grep -qF '"$PIN" "$PIN34"' "$ROOT/packages/android-gapps/build.sh" && grep -qF 'payload-sdk34.pin' "$MAKEFILE" \
    && ok "an edit to payload-sdk34.pin rebuilds the payload" || bad "payload-sdk34.pin is not an input of the payload build"
# Each certified identity is a build of the SAME Android release as the guest it goes into.
ids="$(awk '/^identity\(\) \{/,/^\}/' "$RUNTIME")"
grep -qE '^ +30\) echo "google/[a-z]+/[a-z]+:11/' <<<"$ids" && grep -qE '^ +34\) echo "google/[a-z]+/[a-z]+:14/' <<<"$ids" \
    && ok "the certified identities are Android 11's for SDK 30 and Android 14's for SDK 34" \
    || bad "an identity names another Android release than its SDK's"
# Staged where only the shared container sees it -- never into the guestos slot.
grep -q '^shared_root="usr/share/novadeck-android"$' "$ASSEMBLE" \
    && ok "Play is staged under /usr/share/novadeck-android" || bad "the shared payload root moved"
if grep -rqsl 'Phonesky\|GmsCore\|GoogleServicesFramework' "$ROOT/rootfs/guestos" "$ROOT/rootfs/overlay/usr/share/guestos"; then
    bad "a Google component is in the guestos slot -- it would ride into Valve's own Android titles"
else
    ok "nothing Google-owned is in the guestos slot"
fi
grep -qF 'OVERLAY_ROOT="${NOVADECK_ANDROID_OVERLAY_ROOT:-/usr/share/novadeck-android}"' "$RUNTIME" \
    && ok "the runtime reads the same root the assembler writes" \
    || bad "novadeck-android's OVERLAY_ROOT differs from the assembler's shared_root"
grep -q 'ANDROID_GAPPS_STAMP) \$(LEPTON_FW_STAMP)' "$MAKEFILE" \
    && ok "both fetches are prerequisites of the rootfs" \
    || bad "the rootfs does not depend on the android-gapps / lepton-framework stamps"
grep -q '^key 304 *BUTTON_A$' "$KEYLAYOUT" && grep -q '^axis 0x02 LTRIGGER$' "$KEYLAYOUT" \
    && ok "the Steam pad layout maps the triggers as triggers" \
    || bad "the Steam pad key layout lost its Xbox 360 mapping"

echo
echo "the framework fix"

for k in r8 smali baksmali; do
    [[ "$(pin_field "$FW_PIN" "${k}_url")" == https://* && "$(pin_field "$FW_PIN" "${k}_sha256")" =~ ^[0-9a-f]{64}$ ]] \
        && ok "framework.pin pins $k by url + sha256" || bad "framework.pin: $k is not pinned by url + sha256"
done
# The runtime builds only for a guest SDK restore-services.py has a service list for, and the
# tools' dex is built (min-api, build.sh's api) to run on every one of them.
grep -qF '" $(framework_sdks) " == *" $(guest_sdk) "*' "$RUNTIME" \
    && grep -qF 'restore-services.py" --sdks' "$RUNTIME" && grep -qF '>"$OUT/api"' "$FW_BUILD" \
    && ok "the runtime builds the fix only for an SDK restore-services.py covers" \
    || bad "the runtime's SDK gate does not ask restore-services.py --sdks"
# The runtime's completeness check counts compile-odex.sh's outputs, plus services.jar itself.
outs="$(grep -oE -- '--(oat-file|output-vdex|app-image-file)=' "$COMPILE" | wc -l)"
want="$(grep -oE '\[\[ "\$n" -eq [0-9]+ \]\]' "$RUNTIME" | grep -oE '[0-9]+')"
[[ -n $want && $want -eq $((outs + 1)) ]] \
    && ok "the runtime expects compile-odex.sh's $outs outputs + services.jar ($want files)" \
    || bad "the runtime expects ${want:-?} files, compile-odex.sh writes $outs + services.jar"
fw_sdks="$(python3 "$RESTORE" --sdks)"; min_api="$(pin_field "$FW_PIN" api)"; missing=""
for v in $(pin_field "$GAPPS_PIN" sdk) $(pin_field "$ROOT/packages/android-gapps/payload-sdk34.pin" sdk); do
    [[ " $fw_sdks " == *" $v "* && "$min_api" -le "$v" ]] || missing+=" $v"
done
[[ -z $missing ]] \
    && ok "every Play payload's SDK has a service list and runs the tools (min-api $min_api; $fw_sdks)" \
    || bad "Play payload SDK(s) without a framework fix:$missing"

# ART_ENV must EXPORT every variable dalvikvm64 needs: a bare newline inside it once ended the
# export after ANDROID_ART_ROOT, and ART died with no boot class path (seen on a device).
art_env="$(awk '/^ART_ENV=\x27/{f=1} f{print} f&&/\x27$/{exit}' "$RUNTIME" | sed "1s/^ART_ENV='//; \$s/'\$//")"
# env by absolute path: ART_ENV exports the guest's PATH, which has no env on the host.
exported="$(sh -c "${art_env} $(command -v env)" 2>/dev/null)"
missing=""
# DEX2OATBOOTCLASSPATH too: Android 14's ART aborts without it ("BOOTCLASSPATH and
# DEX2OATBOOTCLASSPATH must not be empty", in GetDefaultBootImageLocation), Android 11's did not.
for v in ANDROID_ROOT ANDROID_DATA ANDROID_ART_ROOT ANDROID_I18N_ROOT ANDROID_TZDATA_ROOT BOOTCLASSPATH DEX2OATBOOTCLASSPATH; do
    grep -q "^$v=" <<<"$exported" || missing+=" $v"
done
[[ -n $art_env && -z $missing ]] && ok "ART_ENV exports everything the guest's ART needs" \
    || bad "ART_ENV does not export:${missing:- (could not extract ART_ENV)}"

# The build steps stop at the first failure. They run as their own process because bash ignores
# errexit under an `if`; here the very first step (reading the staged api file) fails on the host,
# so nothing after it may run.
steps_out="$(HOME="$TMP/home" bash "$RUNTIME" framework-steps "$TMP/w" "$TMP/o" 2>&1)"; steps_rc=$?
if [[ $steps_rc -ne 0 && $steps_out != *"== baksmali"* ]]; then
    ok "framework-steps stops at its first failure"
else
    bad "framework-steps ran on past a failure (rc=$steps_rc)"
fi
grep -qF '"${BASH_SOURCE[0]}" framework-steps' "$RUNTIME" \
    && ok "build_framework runs the steps as their own process (errexit holds)" \
    || bad "build_framework runs the steps in-process, where errexit is ignored under its if"

# The per-image state is keyed on the version AND the guest SDK: Lepton's Android 11 and Android 14
# images are both called v3.0.3, and the 11 image's framework fix must never reach the 14 guest.
H="$TMP/keyhome"; LD="$H/.local/share/Steam/steamapps/common/Lepton"; S="$H/.local/share/novadeck-android"
mkdir -p "$LD/images/rootfs/system" "$LD/images/rootfs/vendor" "$S/framework/lepton-v3.0.3/system" "$S/props-v3.0.3"
echo v3.0.3 >"$LD/images/version.txt"
echo 'ro.build.version.sdk=30' >"$LD/images/rootfs/system/build.prop"
echo 'ro.product.vendor.model=lepton' >"$LD/images/rootfs/vendor/build.prop"
echo built-before >"$S/framework/lepton-v3.0.3/system/marker"
dirs="$(HOME="$H" bash "$RUNTIME" overlay-dirs 2>/dev/null)"
[[ -f "$S/framework/lepton-v3.0.3-sdk30/system/marker" && ! -e "$S/framework/lepton-v3.0.3" ]] \
    && ok "an existing un-keyed framework fix is kept, renamed to its SDK (30), not rebuilt" \
    || bad "the existing framework fix was not renamed to lepton-v3.0.3-sdk30"
[[ " $dirs " == *" $S/framework/lepton-v3.0.3-sdk30 "* && " $dirs " == *" $S/props-v3.0.3-sdk30 "* ]] \
    && ok "an SDK-30 guest mounts the SDK-30 fix and props" || bad "SDK-30 overlays: $dirs"
[[ ! -e "$S/props-v3.0.3" ]] && ok "the un-keyed props are dropped (regenerated under the new name)" \
    || bad "the un-keyed props-v3.0.3 is still there"
echo 'ro.build.version.sdk=34' >"$LD/images/rootfs/system/build.prop"   # same v3.0.3, now Android 14
dirs="$(HOME="$H" bash "$RUNTIME" overlay-dirs 2>/dev/null)"
[[ " $dirs " != *"sdk30"* ]] \
    && ok "an SDK-34 guest named v3.0.3 gets neither the SDK-30 fix nor the SDK-30 props" \
    || bad "the SDK-34 guest was handed SDK-30 state: $dirs"
# The density is every guest's; each guest gets the certified identity of its own Android: the
# Pixel 5's Android 11 build, the Pixel 8's Android 14 one (AP2A.240805.005, Lepton 14's release).
P30="$S/props-v3.0.3-sdk30"; P34="$S/props-v3.0.3-sdk34"
[[ " $dirs " == *" $P34 "* && "$(grep -c '^ro\.sf\.lcd_density=320$' "$P34/vendor/build.prop" 2>/dev/null)" == 1 ]] \
    && ok "an SDK-34 guest gets the 320 dpi density" || bad "SDK-34 density: dirs=$dirs"
grep -qx 'ro.build.fingerprint=google/shiba/shiba:14/AP2A.240805.005/12025142:user/release-keys' "$P34/system/build.prop" \
    && grep -qx 'ro.product.vendor.model=Pixel 8' "$P34/vendor/build.prop" \
    && ! grep -q 'Pixel 5\|redfin' "$P34/system/build.prop" "$P34/vendor/build.prop" \
    && ok "an SDK-34 guest presents the Pixel 8's Android 14 build, not the Pixel 5's" \
    || bad "SDK-34 identity: $(grep -h 'fingerprint\|model' "$P34/system/build.prop" "$P34/vendor/build.prop" 2>&1 | paste -sd' ')"
grep -q '^ro\.product\.vendor\.model=Pixel 5$' "$P30/vendor/build.prop" \
    && [[ "$(grep -c '^ro\.sf\.lcd_density=320$' "$P30/vendor/build.prop")" == 1 ]] \
    && ok "an SDK-30 guest keeps both the identity and the density" || bad "the SDK-30 props lost the identity or the density"
# The Android 11 set is byte-for-byte what the committed runtime generates, so a container that
# checked in as that Pixel 5 sees no change (only .rev, the regeneration marker, moves).
HB="$TMP/byte"; LB="$HB/.local/share/Steam/steamapps/common/Lepton/images"
mkdir -p "$LB/rootfs/system/product" "$LB/rootfs/vendor"; echo v3.0.3 >"$LB/version.txt"
printf '%s\n' 'ro.build.version.sdk=30' 'ro.build.fingerprint=Valve/lepton/lepton:11/RQ3A/eng:userdebug/test-keys' \
    'ro.build.tags=test-keys' 'ro.product.system.brand=Valve' 'ro.product.system.model=Lepton' \
    'ro.build.version.incremental=eng.1' 'ro.build.description=lepton-userdebug' 'ro.build.version.security_patch=2021-01-01' \
    >"$LB/rootfs/system/build.prop"
printf '%s\n' 'ro.product.product.name=lepton' >"$LB/rootfs/system/product/build.prop"
printf '%s\n' 'ro.product.vendor.manufacturer=Valve' 'ro.product.vendor.device=lepton' >"$LB/rootfs/vendor/build.prop"
git -C "$ROOT" show HEAD:rootfs/overlay/usr/bin/novadeck-android >"$TMP/runtime.head"
HOME="$HB" bash "$TMP/runtime.head" overlay-dirs >/dev/null 2>&1; mv "$HB/.local/share/novadeck-android" "$TMP/byte.head"
HOME="$HB" bash "$RUNTIME" overlay-dirs >/dev/null 2>&1
diff -r -x .rev "$TMP/byte.head/props-v3.0.3-sdk30" "$HB/.local/share/novadeck-android/props-v3.0.3-sdk30" >/dev/null \
    && ok "the Android 11 identity is byte-for-byte the committed one" \
    || bad "the SDK-30 props changed: $(diff -r -x .rev "$TMP/byte.head/props-v3.0.3-sdk30" "$HB/.local/share/novadeck-android/props-v3.0.3-sdk30" | head -4 | paste -sd' ')"
rm -rf "$P34"; echo 'ro.sf.lcd_density=180' >>"$LD/images/rootfs/vendor/build.prop"   # an image that sets its own
HOME="$H" bash "$RUNTIME" overlay-dirs >/dev/null 2>&1
[[ "$(grep -c '^ro\.sf\.lcd_density=' "$P34/vendor/build.prop")" == 1 ]] && grep -qx 'ro.sf.lcd_density=320' "$P34/vendor/build.prop" \
    && ok "an image's own density line is replaced, not followed (the first ro. value wins)" \
    || bad "density lines: $(grep '^ro\.sf\.lcd_density=' "$P34/vendor/build.prop" | paste -sd' ')"
sed -i '/^ro\.sf\.lcd_density=/d' "$LD/images/rootfs/vendor/build.prop"
rm -rf "$S/framework"; mkdir -p "$S/framework"; echo log >"$S/framework/lepton-v3.0.3.failed"
HOME="$H" bash "$RUNTIME" overlay-dirs >/dev/null 2>&1
[[ -f "$S/framework/lepton-v3.0.3-sdk30.failed" && ! -e "$S/framework/lepton-v3.0.3.failed" ]] \
    && ok "an un-keyed failed build stays failed, under its SDK-30 name" \
    || bad "lepton-v3.0.3.failed was not renamed to lepton-v3.0.3-sdk30.failed"

echo
echo "which Lepton"
# Lepton (3029110, Android 11) and Lepton 14 (5181730, Android 14) are separate Steam apps. Lepton 14
# is picked only with a Play payload for its SDK in this build -- that first start is what moves the
# container to it -- and a container that booted on 14 never goes back: 11 cannot read its /data.
H="$TMP/pickhome"; C="$H/.local/share/Steam/steamapps/common"; S="$H/.local/share/novadeck-android"
P="$TMP/payload"
fake_lepton() {  # DIR SDK
    mkdir -p "$1/images/rootfs/system"; printf '#!/bin/sh\n' >"$1/lepton"; chmod +x "$1/lepton"
    echo v3.0.3 >"$1/images/version.txt"; echo "ro.build.version.sdk=$2" >"$1/images/rootfs/system/build.prop"
}
pick() { HOME="$H" NOVADECK_ANDROID_OVERLAY_ROOT="$P" bash "$RUNTIME" which-lepton 2>/dev/null; }
fake_lepton "$C/Lepton" 30; mkdir -p "$P/sdk30"
[[ "$(pick)" == "3029110 $C/Lepton" ]] && ok "Lepton alone: Lepton (3029110)" || bad "Lepton alone picked: $(pick)"
fake_lepton "$C/Lepton 14" 34
[[ "$(pick)" == "3029110 $C/Lepton" ]] \
    && ok "Lepton 14 installed but no SDK-34 Play in this build: still Lepton (3029110)" \
    || bad "no SDK-34 payload, yet picked: $(pick)"
mkdir -p "$P/sdk34"
[[ "$(pick)" == "5181730 $C/Lepton 14" ]] \
    && ok "Lepton 14 installed and SDK-34 Play in this build: Lepton 14 (5181730)" \
    || bad "with an SDK-34 payload picked: $(pick)"
rm -rf "$P/sdk34" "$C/Lepton 14"; mkdir -p "$S"; echo 34 >"$S/data-sdk"
[[ "$(pick)" == "5181730 $C/Lepton 14" ]] \
    && ok "a container that booted on Android 14 stays on Lepton 14, even uninstalled or without its payload" \
    || bad "a 14 container was moved back: $(pick)"
rm -rf "$C"; echo 30 >"$S/data-sdk"
[[ "$(pick)" == "3029110 $C/Lepton" ]] && ok "nothing installed and no SDK-34 Play in this build: Lepton (3029110) is the one to install" \
    || bad "nothing installed picked: $(pick)"
# With SDK-34 Play in the build, Lepton 14 is the one to use whether or not Steam has it yet --
# ensure_lepton installs it, for a container moving from Lepton (data-sdk 30) and a new one alike.
mkdir -p "$P/sdk34"; fake_lepton "$C/Lepton" 30
[[ "$(pick)" == "5181730 $C/Lepton 14" ]] \
    && ok "an Android 11 container with SDK-34 Play in the build moves to Lepton 14, not yet installed" \
    || bad "not-installed Lepton 14 with an SDK-34 payload picked: $(pick)"
rm -rf "$C" "$S/data-sdk"
[[ "$(pick)" == "5181730 $C/Lepton 14" ]] && ok "a new container with SDK-34 Play in the build starts on Lepton 14" \
    || bad "a new container picked: $(pick)"
rm -rf "$P/sdk34"; echo 30 >"$S/data-sdk"
# An existing container never recorded: only Lepton (Android 11) could have booted it.
rm -f "$S/data-sdk"; mkdir -p "$S/data/baked/data_overlay/system"
[[ "$(HOME="$H" bash "$RUNTIME" data-sdk 2>/dev/null)" == 30 ]] \
    && ok "a container from before data-sdk counts as booted on Android 11" || bad "unrecorded data-sdk: '$(HOME="$H" bash "$RUNTIME" data-sdk 2>/dev/null)'"
rm -rf "$S/data"
[[ -z "$(HOME="$H" bash "$RUNTIME" data-sdk 2>/dev/null)" ]] \
    && ok "an empty container has booted on nothing yet" || bad "an empty container reports an SDK"
# The move, run for real on a fake tree: Lepton 11 (with its bake) and Lepton 14 installed, a Play
# payload for 14. The old bake comes in, the container's own files stay, and nothing else is written:
# no backup (a move works or it does not; a backup the user cannot bring back is only space).
H="$TMP/mighome"; C="$H/.local/share/Steam/steamapps/common"; S="$H/.local/share/novadeck-android"
fake_lepton "$C/Lepton" 30; fake_lepton "$C/Lepton 14" 34; mkdir -p "$P/sdk34" "$C/Lepton/sysbake/system/users"
echo old11 >"$C/Lepton/sysbake/system/users/userlist.xml"
mkdir -p "$S/data/baked/data_overlay/system/users" "$S/data/baked/app_workdir/work" "$S/data/external"
echo mine >"$S/data/baked/data_overlay/system/users/0.xml"; chmod 000 "$S/data/baked/app_workdir/work"
out="$(HOME="$H" NOVADECK_ANDROID_OVERLAY_ROOT="$P" \
    NOVADECK_ANDROID_FLATTEN="$ROOT/rootfs/overlay/usr/lib/novadeck/android-flatten-data" \
    bash "$RUNTIME" migrate-data 2>&1)"; rc=$?
[[ $rc == 0 && "$(cat "$S/data/baked/data_overlay/system/users/userlist.xml" 2>/dev/null)" == old11 \
   && "$(cat "$S/data/baked/data_overlay/system/users/0.xml")" == mine ]] \
    && ok "a move brings the old bake's userlist.xml in and keeps the container's 0.xml" \
    || bad "migrate-data rc=$rc: $out"
[[ -z "$(find "$S" -maxdepth 1 -newer "$C/Lepton/sysbake/system/users/userlist.xml" ! -name data ! -path "$S")" ]] \
    && ok "a move writes nothing beside the container's data (no backup)" \
    || bad "migrate-data wrote: $(find "$S" -maxdepth 1 -newer "$C/Lepton/sysbake/system/users/userlist.xml" ! -name data ! -path "$S")"
chmod -R u+rwX "$S"; rm -rf "$H" "$P/sdk34"
grep -qE 'backup|rollback|migrate\.failed' <(grep -v '^#' "$RUNTIME") \
    && bad "the runtime still carries a backup, rollback or migrate.failed" \
    || ok "no backup, rollback or migrate.failed left in the runtime"
grep -qF 'echo "$sdk" >"${SYS}/data-sdk"' "$RUNTIME" \
    && ok "a finished boot records the SDK the shared /data now belongs to" \
    || bad "nothing records which SDK the shared /data booted on"

# A container owns its baked /data. Steam updates Lepton 14 IN PLACE, bake included: every file the
# container never modified (user 0's synthetic password blob among them) would become the new
# build's, the container's keystore no longer unwraps it, user 0 stays locked and no app resolves
# (HW, Pocket FIT, v3.0.3 -> v3.1.5). So every start copies the installed bake into the container's
# layer first -- what the container has always wins -- with the bake's xattrs, which Steam's depot
# does not carry and Lepton restores from sysbake.xattrs only later.
H="$TMP/ownhome"; P="$TMP/ownpayload"; S="$H/.local/share/novadeck-android"
B="$H/.local/share/Steam/steamapps/common/Lepton 14"; U="$S/data/baked/data_overlay"
mkdir -p "$B/sysbake/system_de/0/spblob" "$B/sysbake/user_de/0" "$B/images/rootfs/system" "$P/sdk34"
echo 'ro.build.version.sdk=34' >"$B/images/rootfs/system/build.prop"; echo v3.0.3 >"$B/images/version.txt"
echo bake-a >"$B/sysbake/system_de/0/spblob/0000.spblob"
printf '%s\n' '# file: sysbake/user_de/0' 'user.serial="0"' '' >"$B/sysbake.xattrs"
own() { HOME="$H" NOVADECK_ANDROID_OVERLAY_ROOT="$P" NOVADECK_ANDROID_FLATTEN="$FLAT_TOOL" \
            bash "$RUNTIME" own-bake 2>&1; }
FLAT_TOOL="$ROOT/rootfs/overlay/usr/lib/novadeck/android-flatten-data"
out="$(own)"; rc=$?
[[ $rc == 0 && "$(cat "$U/system_de/0/spblob/0000.spblob" 2>/dev/null)" == bake-a && "$(cat "$S/data-sdk" 2>/dev/null)" == 34 ]] \
    && ok "a new container takes the whole bake into its own layer, and is recorded as Android 14's at once" \
    || bad "new container: rc=$rc data-sdk=$(cat "$S/data-sdk" 2>&1) out=${out:0:160}"
[[ "$(python3 -c 'import os,sys; print(os.getxattr(sys.argv[1], "user.serial").decode())' "$U/user_de/0" 2>&1)" == 0 ]] \
    && ok "the copy carries the bake's xattrs (restored from sysbake.xattrs first)" \
    || bad "user_de/0 in the container has no user.serial"
echo bake-b >"$B/sysbake/system_de/0/spblob/0000.spblob"; echo new >"$B/sysbake/system_de/0/added"   # Steam updated it
out="$(own)"; rc=$?
[[ $rc == 0 && "$(cat "$U/system_de/0/spblob/0000.spblob")" == bake-a && "$(cat "$U/system_de/0/added" 2>/dev/null)" == new ]] \
    && ok "after an in-place bake update the container keeps its own blob; only new paths come in" \
    || bad "updated bake: rc=$rc spblob=$(cat "$U/system_de/0/spblob/0000.spblob") out=${out:0:160}"
daemon="$(awk '/^cmd_daemon\(\) \{/,/^\}/' "$RUNTIME")"
[[ "$(grep -n '^  own_bake' <<<"$daemon" | cut -d: -f1)" -gt "$(grep -n '^  migrate_data' <<<"$daemon" | cut -d: -f1)" \
   && "$(grep -n '^  own_bake' <<<"$daemon" | cut -d: -f1)" -lt "$(grep -n '^  start_android' <<<"$daemon" | head -1 | cut -d: -f1)" ]] \
    && ok "the daemon takes the bake after a move and before Android starts" \
    || bad "own_bake is not between migrate_data and start_android in cmd_daemon"
rm -rf "$H" "$P"

# Moving a container to a newer Android: the old Lepton's bake (the /data overlay's lower dir) is
# copied into the container's own layer first, so the new Android boots over the WHOLE old /data and
# runs its real upgrade -- with Lepton 14's bake as the lower dir instead, its users/userlist.xml (14's
# version) hid 11's, the user upgrade never ran and Play services crash-looped.
FLAT="$ROOT/rootfs/overlay/usr/lib/novadeck/android-flatten-data"
lo="$TMP/flat/lower"; up="$TMP/flat/upper"
mkdir -p "$lo/system/users" "$lo/misc/opq" "$lo/media" "$lo/new/sub" "$up/system/users" "$up/misc/opq" "$up/media"
echo old11 >"$lo/system/users/userlist.xml"; echo bake0 >"$lo/system/users/0.xml"; echo mine0 >"$up/system/users/0.xml"
echo gone >"$lo/system/deleted.txt"; mknod "$up/system/deleted.txt" c 0 0
echo hidden >"$lo/misc/opq/x"; python3 -c "import os,sys; os.setxattr(sys.argv[1], 'user.overlay.opaque', b'y')" "$up/misc/opq"
echo deep >"$lo/new/sub/f"; chmod 0751 "$lo/new"; ln -s ../system "$lo/new/link"
echo m >"$lo/media/m"; chmod 0550 "$up/media"
python3 -c "import os,sys; os.setxattr(sys.argv[1], 'user.lepton', b'kept')" "$lo/system/users/userlist.xml"
python3 "$FLAT" "$lo" "$up" && cp -a "$up" "$TMP/flat/once" && python3 "$FLAT" "$lo" "$up"
[[ "$(cat "$up/system/users/userlist.xml")" == old11 && "$(cat "$up/system/users/0.xml")" == mine0 ]] \
    && ok "flatten: the old bake's files come in, the container's own are never overwritten" \
    || bad "flatten: userlist.xml='$(cat "$up/system/users/userlist.xml" 2>&1)' 0.xml='$(cat "$up/system/users/0.xml")'"
[[ -c "$up/system/deleted.txt" && ! -e "$up/misc/opq/x" ]] \
    && ok "flatten: a whiteout stays deleted, an opaque directory gets nothing from below" \
    || bad "flatten brought back something the container had deleted or hidden"
[[ "$(cat "$up/new/sub/f")" == deep && "$(stat -c %a "$up/new")" == 751 && "$(readlink "$up/new/link")" == ../system ]] \
    && ok "flatten: missing directories come with their modes, symlinks as symlinks" \
    || bad "flatten: new/ mode $(stat -c %a "$up/new" 2>&1), link '$(readlink "$up/new/link")'"
[[ "$(cat "$up/media/m")" == m && "$(stat -c %a "$up/media")" == 550 ]] \
    && ok "flatten: a read-only directory of the container's gets the files, and keeps its mode" \
    || bad "flatten: media/m or media's mode (now $(stat -c %a "$up/media"))"
[[ "$(python3 -c "import os,sys; print(os.getxattr(sys.argv[1], 'user.lepton').decode())" "$up/system/users/userlist.xml" 2>&1)" == kept ]] \
    && ok "flatten: the bake's xattrs come with its files" || bad "flatten dropped the bake's xattrs"
diff -r --no-dereference "$TMP/flat/once" "$up" >/dev/null && ok "flatten: a second run changes nothing" \
    || bad "flatten is not idempotent"
chmod -R u+w "$TMP/flat"   # the read-only media/ above, so the EXIT trap can remove it

# restore-services.py inserts before the one anchor, exactly once, and a second run changes nothing.
cat >"$TMP/SystemServer.smali" <<'SMALI'
.method private startOtherServices()V
    const-string v0, "AppServiceManager"

    iget-object v0, v2, Lcom/android/server/SystemServer;->mSystemServiceManager:Lcom/android/server/SystemServiceManager;
.end method
SMALI
python3 "$RESTORE" "$TMP/SystemServer.smali" && cp "$TMP/SystemServer.smali" "$TMP/once.smali" \
    && python3 "$RESTORE" "$TMP/SystemServer.smali"
if cmp -s "$TMP/once.smali" "$TMP/SystemServer.smali" \
   && [[ "$(grep -c 'restored services' "$TMP/once.smali")" -eq 1 ]]; then
    ok "restore-services.py applies once and is idempotent"
else
    bad "restore-services.py is not idempotent"
fi
for svc in ClipboardService RestrictionsManagerService BiometricService AuthService \
           CrossProfileAppsService NsdService HardwarePropertiesManagerService; do
    grep -q "$svc" "$TMP/once.smali" && ok "restores $svc" || bad "no longer restores $svc"
done
# BiometricService must start before AuthService, which binds to it at start.
bio="$(grep -n 'biometrics/BiometricService;$' "$TMP/once.smali" | head -n1 | cut -d: -f1)"
auth="$(grep -n 'biometrics/AuthService;$' "$TMP/once.smali" | head -n1 | cut -d: -f1)"
[[ -n $bio && -n $auth && $bio -lt $auth ]] \
    && ok "BiometricService starts before AuthService" \
    || bad "AuthService starts before BiometricService -- it binds to it and fails"

# Android 14 (Lepton 14): its own list, `this` read from the anchor's next mSystemServiceManager load
# (v14 there), and nothing Android 14 already starts (BiometricService) or no longer has.
cat >"$TMP/ss34.smali" <<'SMALI'
.method public final startOtherServices(Lcom/android/server/utils/TimingsTraceAndSlog;)V
    const-string v0, "AppServiceManager"

    invoke-virtual {v13, v0}, Lcom/android/server/utils/TimingsTraceAndSlog;->traceBegin(Ljava/lang/String;)V

    iget-object v0, v14, Lcom/android/server/SystemServer;->mSystemServiceManager:Lcom/android/server/SystemServiceManager;
.end method
SMALI
python3 "$RESTORE" "$TMP/ss34.smali" 34
want=""; for svc in AuthService CrossProfileAppsService LocaleManagerService PeopleService; do
    grep -q "const-class v1, L.*/$svc;" "$TMP/ss34.smali" || want+=" $svc"
done
unwanted=""; for svc in BiometricService ClipboardService RestrictionsManagerService NsdService HardwarePropertiesManagerService; do
    grep -q "$svc" "$TMP/ss34.smali" && unwanted+=" $svc"
done
[[ -z $want && -z $unwanted ]] && ok "SDK 34 restores Auth, CrossProfileApps, LocaleManager and People only" \
    || bad "SDK 34: missing:${want:- none}; unwanted:${unwanted:- none}"
[[ "$(grep -c 'iget-object v0, v14, Lcom/android/server/SystemServer;->mSystemServiceManager' "$TMP/ss34.smali")" -eq 5 ]] \
    && ! grep -q 'iget-object v0, v2,' "$TMP/ss34.smali" \
    && ok "SDK 34 reads SystemServer through its own register (v14), not Android 11's v2" \
    || bad "SDK 34 used the wrong register for this"
# The host decides when the screen sleeps: Android's own timeout and screensaver would black the
# shared window out after a minute (Android 14's defaults; the guest runs on "battery"), and an app
# brought forward wakes Android first.
grep -qF "settings put system screen_off_timeout 2147483647; settings put secure screensaver_enabled 0" "$RUNTIME" \
    && grep -qF "settings put secure screensaver_activate_on_dock 0; settings put secure screensaver_activate_on_sleep 0" "$RUNTIME" \
    && ok "Android's display timeout and screensaver are off in the shared container" \
    || bad "the shared container keeps Android's display timeout or screensaver"
# Lepton streams the guest's whole logcat to its stdout, which is the unit's journal (15-64k lines
# a minute, HW Pocket FIT 2026-12-02). The runtime's own pattern must drop those lines -- coloured,
# plain and logcat's buffer banners -- and keep Lepton's messages and ours.
eval "$(grep -m1 '^GUEST_LOG_LINE=' "$RUNTIME")"
kept="$(printf '%s\n' $'\e[32m12-02 21:24:52.108  2764  4698 I NamespaceManager: Package x\e[0m' \
    '12-02 21:40:53.888 14876 17899 I Process : Sending signal. PID: 14876 SIG: 9' \
    $'\e[31m12-02 21:11:18.781   622   622 E AndroidRuntime: FATAL EXCEPTION: main\e[0m' \
    '--------- beginning of crash' '--------- switch to main' \
    'Boot complete!' 'novadeck-android: com.rovio.baba: in the "Google Play" collection' \
    'logcat: Unexpected EOF!' | grep -avE "$GUEST_LOG_LINE")"
[[ "$kept" == $'Boot complete!\nnovadeck-android: com.rovio.baba: in the "Google Play" collection\nlogcat: Unexpected EOF!' ]] \
    && ok "the guest's logcat stays out of the journal; Lepton's messages and ours pass" \
    || bad "the guest-log filter kept: ${kept//$'\n'/ | }"
grep -qF '"$LEPTON" waitforexitandrun > >(grep --line-buffered -avE "$GUEST_LOG_LINE" || true) &' "$RUNTIME" \
    && ok "Lepton's output goes through that filter, line-buffered" \
    || bad "Lepton's output reaches the journal unfiltered"
# Lepton 14's Android runs no USB service, and Settings' battery summary asks UsbManager for
# incompatible chargers: Settings crashed on opening (HW Pocket FIT 2026-12-02). The setting that
# skips that check must be applied at boot, since Lepton deletes the settings files on every stop.
awk '/^cmd_daemon\(\)/,/^}/' "$RUNTIME" | grep -qF "settings put secure incompatible_charger_warning_disabled 1" \
    && ok "Settings' incompatible-charger check (UsbManager, absent on Lepton 14) is off at every boot" \
    || bad "Settings crashes on Lepton 14: incompatible_charger_warning_disabled is not set at boot"
# Android 14 leaves /data/media at 0550, and Lepton relinks media/0 with an rm on every start: the
# owner's write bit is put back before each Lepton start (start_android runs twice when the
# framework fix is built), or every start after the first one on 14 fails.
sa="$(awk '/^start_android\(\) \{/,/^\}/' "$RUNTIME")"
chm="$(grep -n 'chmod u+w "${SYS}/data/baked/data_overlay/media"' <<<"$sa" | cut -d: -f1)"
lep="$(grep -n '"$LEPTON" waitforexitandrun' <<<"$sa" | cut -d: -f1)"
[[ -n $chm && -n $lep && $chm -lt $lep ]] \
    && ok "every Lepton start first gives /data/media its owner's write bit back (Android 14 leaves 0550)" \
    || bad "start_android runs Lepton on a /data/media Android 14 left read-only"
grep -qF 'input keyevent KEYCODE_WAKEUP; appops set $pkg REQUEST_INSTALL_PACKAGES allow; am start -n $comp' "$RUNTIME" \
    && ok "an app brought forward wakes Android first" || bad "cmd_run opens an app on a sleeping Android"
if python3 "$RESTORE" "$TMP/ss34.smali" 99 2>/dev/null; then bad "an SDK without a list was accepted"
else ok "an SDK with no service list is refused"; fi
# compile-odex.sh is Android 11's (ethernet-service.jar, the dalvik-cache apex jars); any other
# guest gets the patched jar alone, before it runs.
steps="$(awk '/^framework_steps\(\) \{/,/^\}/' "$RUNTIME")"
jar_only="$(awk '/if \[\[ "\$api" != 30 \]\]; then/,/return 0/' <<<"$steps")"
[[ -n $jar_only && $jar_only == *'install -Dm0644 "$work/services.jar" "$out/system/framework/services.jar"'* ]] \
    && [[ "$(grep -n 'api" != 30' <<<"$steps" | cut -d: -f1)" -lt "$(grep -n 'compile-odex.sh' <<<"$steps" | head -1 | cut -d: -f1)" ]] \
    && ok "a non-SDK-30 guest gets the patched services.jar alone, before compile-odex.sh" \
    || bad "the framework steps run Android 11's compile-odex.sh for every SDK"

# repack-jar.py keeps every entry STORED and 4-byte aligned (ART mmaps dex in place).
python3 - "$TMP" <<'PY'
import sys, zipfile
d = sys.argv[1]
with zipfile.ZipFile(f"{d}/in.jar", "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("a", b"x" * 3)
    z.writestr("classes.dex", b"dex\n035\0" + b"y" * 5)
    z.writestr("META-INF/MANIFEST.MF", b"Manifest-Version: 1.0\n")
open(f"{d}/new.dex", "wb").write(b"dex\n035\0" + b"z" * 11)
PY
if python3 "$REPACK" "$TMP/in.jar" "$TMP/out.jar" "classes.dex=$TMP/new.dex" >/dev/null \
   && python3 - "$TMP" <<'PY'
import sys, zipfile
d = sys.argv[1]
z = zipfile.ZipFile(f"{d}/out.jar")
assert z.read("classes.dex") == open(f"{d}/new.dex", "rb").read()
for i in z.infolist():
    assert i.compress_type == zipfile.ZIP_STORED
    assert (i.header_offset + 30 + len(i.filename.encode()) + len(i.extra)) % 4 == 0
PY
then
    ok "repack-jar.py replaces the dex and keeps entries stored and 4-byte aligned"
else
    bad "repack-jar.py output is not stored/aligned, or the dex was not replaced"
fi

echo
echo "gamepad axes on an Android 14 guest (patch-inputreader.py)"
# Lepton 14's EventHub gives every device its Wayland pipes' axis ranges; the one path that asks the
# kernel throws the answer away. The fixtures carry that path's real instruction words at their real
# addresses (Lepton 14 v3.0.3, build 25772118), and WANT is the replacement as GNU as assembled it --
# an oracle independent of the patcher's own encoder.
python3 - "$TMP/ir" <<'PY'
import os, struct, sys
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
NOP = 0xd503201f
FUNC, SIZE = 0x6e360, 868
SYM = b"_ZNK7android8EventHub19getAbsoluteAxisInfoEiiPNS_19RawAbsoluteAxisInfoE"
ORIG = [0x5288a009, 0x110102a8, 0x72b00309, 0xb94002c0, 0x2a090101, 0x910023e2, 0x94031f1e,
        0x34000780, 0x394082c8, 0x910086ca, 0xf9401ac9, 0xb94002d6, 0x7200011f, 0x9a890154,
        0x94031f12, 0xaa0003f7, 0xb9400006, 0xb0fffe61, 0x910fa021, 0xb0fffea2, 0x9102f042,
        0x528000a0, 0x2a1503e3, 0xaa1403e4, 0x2a1603e5, 0x94031eff, 0xb94002e8, 0x4b0803f5,
        0x17ffffbe]                                     # 0x6e570 .. 0x6e5e0
WANT = [0x35000160, 0x2941a7e8, 0x2942afea, 0xb9401fec, 0x6b09011f, 0x1a9f07ed, 0x3900028d,
        0x2900a688, 0x2901aa8b, 0xb900168c, 0x14000032, 0x94031f0e, 0xb9400008, 0x4b0803f5,
        0x17ffffc5] + [NOP] * 7                         # 0x6e58c .. 0x6e5e0
def elf(words, sym=SYM):
    text = bytearray(0x6e700)
    for a in range(FUNC, FUNC + SIZE, 4): struct.pack_into("<I", text, a, NOP)
    for a, w in words.items(): struct.pack_into("<I", text, a, w)
    dynstr = b"\0" + sym + b"\0"
    dynsym = bytes(24) + struct.pack("<IBBHQQ", 1, 0x12, 0, 1, FUNC, SIZE)
    stroff, symoff = len(text), len(text) + 0x100
    shoff = symoff + 0x100
    body = bytearray(shoff + 3 * 64)
    body[:len(text)] = text
    body[stroff:stroff + len(dynstr)] = dynstr
    body[symoff:symoff + len(dynsym)] = dynsym
    sh = [bytes(64),
          struct.pack("<IIQQQQIIQQ", 0, 3, 0, stroff, stroff, len(dynstr), 0, 0, 1, 0),
          struct.pack("<IIQQQQIIQQ", 0, 11, 2, symoff, symoff, len(dynsym), 1, 1, 8, 24)]
    body[shoff:] = b"".join(sh)
    eh = b"\x7fELF" + bytes([2, 1, 1]) + bytes(9)
    eh += struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, 64, shoff, 0, 64, 56, 1, 64, 3, 0)
    ph = struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, len(body), len(body), 0x1000)
    body[0:64] = eh; body[64:64 + 56] = ph
    return bytes(body)
def base():
    w = {0x6e3ac: 0xaa0303f4,                           # mov x20, x3 -- outAxisInfo kept in x20
         0x6e67c: 0x2a1f03f5, 0x6e680: 0x17ffff96}      # success: mov w21, wzr; b unlock
    for i, x in enumerate(ORIG): w[0x6e570 + 4 * i] = x
    return w
open(f"{out}/good.so", "wb").write(elf(base()))
fixed = base(); fixed[0x6e67c] = 0xb9000688              # success now stores the kernel's answer
open(f"{out}/changed.so", "wb").write(elf(fixed))
open(f"{out}/nosym.so", "wb").write(elf(base(), sym=b"_ZN7android5Other3fooEv"))
open(f"{out}/notelf.so", "wb").write(b"not an ELF at all")
with open(f"{out}/want", "w") as f:
    f.write(" ".join(f"{w:08x}" for w in WANT))
PY
words_at() {  # FILE ADDR COUNT -> hex words
    python3 -c 'import struct,sys; d=open(sys.argv[1],"rb").read(); a=int(sys.argv[2],16)
print(" ".join(f"{w:08x}" for w in struct.unpack_from("<%dI" % int(sys.argv[3]), d, a)))' "$@"
}
IR="$TMP/ir"
python3 "$INPUTFIX" "$IR/good.so" "$IR/good.out" >/dev/null; rc=$?
[[ $rc -eq 0 && "$(words_at "$IR/good.out" 0x6e58c 22)" == "$(cat "$IR/want")" ]] \
    && ok "the discarded ioctl result now reaches outAxisInfo (words as GNU as assembles them)" \
    || bad "patched words (rc=$rc): $(words_at "$IR/good.out" 0x6e58c 22 2>&1 | head -c 200)"
python3 - "$IR/good.so" "$IR/good.out" <<'PY' && ok "nothing outside the 22 rewritten words changes" \
    || bad "the patch touched bytes outside 0x6e58c..0x6e5e3"
import sys
a, b = (open(p, "rb").read() for p in sys.argv[1:])
assert len(a) == len(b)
assert [i for i in range(len(a)) if a[i] != b[i] and not 0x6e58c <= i < 0x6e5e4] == []
PY
python3 "$INPUTFIX" "$IR/good.out" "$IR/twice.out" >/dev/null; rc=$?
[[ $rc -eq 0 ]] && cmp -s "$IR/good.out" "$IR/twice.out" \
    && ok "an already-patched library is recognised and copied unchanged" \
    || bad "a second run (rc=$rc) did not reproduce the patched library"
python3 "$INPUTFIX" "$IR/changed.so" "$IR/changed.out" >/dev/null 2>&1; rc=$?
[[ $rc -eq 3 && ! -e "$IR/changed.out" ]] \
    && ok "code that no longer has the discard is left alone (exit 3, no output)" \
    || bad "a changed function was not refused: rc=$rc, output $( [[ -e $IR/changed.out ]] && echo written || echo absent)"
python3 "$INPUTFIX" "$IR/nosym.so" "$IR/nosym.out" >/dev/null 2>&1; rc1=$?
python3 "$INPUTFIX" "$IR/notelf.so" "$IR/notelf.out" >/dev/null 2>&1; rc2=$?
[[ $rc1 -eq 1 && $rc2 -eq 1 && ! -e "$IR/nosym.out" && ! -e "$IR/notelf.out" ]] \
    && ok "a library without the symbol, or not an aarch64 ELF, is an error with no output" \
    || bad "bad inputs: nosym rc=$rc1, not-ELF rc=$rc2"
# The runtime: the patched library rides in as an overlay for a newer guest only, regenerated when
# Lepton's library changes, and a library the patcher cannot fix is reported, not mounted.
H="$TMP/inhome"; LD="$H/.local/share/Steam/steamapps/common/Lepton"; S="$H/.local/share/novadeck-android"
mkdir -p "$LD/images/rootfs/system/lib64" "$LD/images/rootfs/vendor"; echo v3.0.3 >"$LD/images/version.txt"
echo 'ro.build.version.sdk=34' >"$LD/images/rootfs/system/build.prop"; : >"$LD/images/rootfs/vendor/build.prop"
cp "$IR/good.so" "$LD/images/rootfs/system/lib64/libinputreader.so"
dirs="$(HOME="$H" NOVADECK_ANDROID_INPUT_FIX="$INPUTFIX" bash "$RUNTIME" overlay-dirs 2>/dev/null)"
IN="$S/input-v3.0.3-sdk34"
[[ " $dirs " == *" $IN "* && "$(words_at "$IN/system/lib64/libinputreader.so" 0x6e58c 22 2>/dev/null)" == "$(cat "$IR/want")" ]] \
    && ok "an SDK-34 guest mounts the patched libinputreader.so" || bad "SDK-34 input overlay: dirs=$dirs"
[[ -z "$(find "$IN" -type f ! -path '*/system/lib64/libinputreader.so')" ]] \
    && ok "the input overlay holds the library alone (Lepton binds every file in it into the guest)" \
    || bad "stray files in the input overlay: $(find "$IN" -type f | paste -sd' ')"
rev_before="$(cat "$IN.rev" 2>/dev/null)"
cp "$INPUTFIX" "$TMP/patcher-v2.py"; echo '# a newer patcher' >>"$TMP/patcher-v2.py"
HOME="$H" NOVADECK_ANDROID_INPUT_FIX="$TMP/patcher-v2.py" bash "$RUNTIME" overlay-dirs >/dev/null 2>&1
[[ -n $rev_before && "$(cat "$IN.rev" 2>/dev/null)" != "$rev_before" && -f "$IN/system/lib64/libinputreader.so" ]] \
    && ok "a changed patcher rebuilds the overlay (its hash is in the stamp)" \
    || bad "the overlay was not rebuilt for a changed patcher"
cp "$IR/changed.so" "$LD/images/rootfs/system/lib64/libinputreader.so"
msg="$(HOME="$H" NOVADECK_ANDROID_INPUT_FIX="$INPUTFIX" bash "$RUNTIME" overlay-dirs 2>&1 >"$TMP/dirs")"
[[ " $(cat "$TMP/dirs") " != *" $IN "* && ! -e "$IN" && $msg == *"gamepad"* ]] \
    && ok "a changed library drops the old overlay and says the pads may not work" \
    || bad "changed library: dirs=$(cat "$TMP/dirs") msg=${msg:0:160}"
cp "$IR/good.so" "$LD/images/rootfs/system/lib64/libinputreader.so"
echo 'ro.build.version.sdk=30' >"$LD/images/rootfs/system/build.prop"; rm -rf "$S"
dirs="$(HOME="$H" NOVADECK_ANDROID_INPUT_FIX="$INPUTFIX" bash "$RUNTIME" overlay-dirs 2>/dev/null)"
[[ " $dirs " != *"input-"* ]] && ok "an SDK-30 guest keeps its own EventHub (no input overlay)" \
    || bad "the SDK-30 guest was given an input overlay: $dirs"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
