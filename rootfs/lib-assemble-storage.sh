#!/usr/bin/env bash
# novadeck read-only root assembler — stages `first-boot-storage`, `fex-guest-payload`,
# `android-guest-payload` and `android-shared-payload`.
#
# SOURCED by rootfs/assemble-rootfs.sh, never executed. Split out of it for issue #43; the code
# and its rationale are unchanged (tests/test-mkroot.sh reads the `# STAGE <name>` banners out of
# this file set, and asserts the roster it was audited against).
#
# Carries the grow-home.sh heredoc verbatim -- do not re-indent it.
#
# Reads the assembler's globals rather than taking arguments -- $stage (the staged tree), $ROOT
# (repo root), $OUT (build outputs). Turning ~20 implicit globals into positional parameters is
# where a verbatim move stops being verbatim, so it is deliberately not done.

# STAGE first-boot-storage — the deck user's growable home. SteamOS sizes /home to the disk at
# install time; we dd a fixed image to a card, so we grow on first boot instead. Three pieces:
#  - /etc/fstab mounts the dedicated home partition (/dev/novadeck/novadeck-home, ext4) at /home.
#    nofail so a card without that partition (the old 2-partition test image) still boots.
#  - novadeck-grow-home: a oneshot that extends the home partition (systemd-repart) + its ext4
#    (resize2fs from e2fsprogs, in the base) to fill the device on first boot, before /home mounts.
#  - the deck user (uid 1000) is baked into the base /etc (customize-base.sh); the seeder above
#    materializes + chowns /home/deck on first boot. Steam (self-update + games) lives on /home.
#  The shared ESP is also fstab-mounted here, at /esp (Phase 5). It is the partition's only mount
#  definition: GPT bit 63 (partition-table.txt) keeps gpt-auto from auto-mounting it at /efi.
echo "  injecting first-boot storage: /home mount + grow (deck user baked in base)"
mkdir -p "$stage/etc"
#
# BOTH ROWS NAME /dev/novadeck/<GPT name>, NOT PARTLABEL=/LABEL=. Every novadeck medium carries the
# same eight GPT names, so with a card inserted in a device installed to internal storage a label
# names whichever disk udev enumerated first — and udev publishes ONE symlink per duplicate name, so
# the loser gets none at all. /dev/novadeck/* is the same set of links scoped to the disk we booted
# from (usr/lib/udev/rules.d/69-novadeck-bootdisk.rules + usr/lib/novadeck/on-boot-disk), which is
# the only disk either of these mounts can correctly mean. It matters most for the ESP: stage 2
# INCREMENTS boot-attempts on the booted disk's ESP, and mark-good clears it through this mount — on
# the wrong ESP the counter climbs every boot until steamcl's failsafe fires, and the other
# install's A.conf is stamped over. Both confs are named A.conf, so nothing downstream can notice.
if ! grep -q '/dev/novadeck/NOVADECK-ESP' "$stage/etc/fstab" 2>/dev/null; then
  printf '%s\n' \
    '# novadeck shared ESP — SteamOS/conf + steamcl (stage 1). Mounted here at /esp; GPT bit 63' \
    '# keeps gpt-auto away so the initramfs can mount the slot efi partition at /efi instead.' \
    '/dev/novadeck/NOVADECK-ESP  /esp  vfat  defaults,nofail,noatime  0 2' \
    >>"$stage/etc/fstab"
fi
if ! grep -q '/dev/novadeck/novadeck-home' "$stage/etc/fstab" 2>/dev/null; then
  printf '%s\n' \
    '# novadeck shared data partition — the deck user home + Steam library live here.' \
    '# novadeck-grow-home.service grows BOTH the partition (systemd-repart) and the ext4 (resize2fs)' \
    '# before this mounts. x-systemd.growfs stays only as a belt-and-suspenders fallback (a no-op' \
    '# once grow-home has already sized the fs to the partition).' \
    '# lazytime: a timestamp update must not make write() wait on a journal commit. Steam writes' \
    '# game recordings from its capture threads, so such a wait stalls the recording.' \
    '/dev/novadeck/novadeck-home  /home  ext4  defaults,lazytime,nofail,x-systemd.growfs  0 2' \
    >>"$stage/etc/fstab"
fi

# STAGE fex-guest-payload — the FEX guest rootfs + our x86 Turnip payload, surfaced as ONE merged tree.
#
# Valve publishes FEX as a Steam Play compat tool (app 3127680). On its public branch the tool
# ships the emulator and thunks only — its rootfs depot is empty — and it expects the OS to
# provide the x86 guest at a fixed path, /usr/share/guestos/fex-mesa. Our pinned ArchLinux.ero
# satisfies that contract in full (both arches carry a complete Mesa, dri/, gbm/, gconv/,
# both interoperable linkers, ld.so.cache, ldconfig, merged-/usr) — see .claude/plans/. The tool
# PROBES that fixed path for /graphics_provider.json, which the guest ships at its root, and the
# same path is what the tool hands FEX as `RootFS`.
#
# TWO mounts, since the mesa-x86 payload landed. The guest's own libvulkan_freedreno.so (both
# arches) is a mesa git snapshot owned by NO guest package — whatever the FEX rootfs pipeline
# happened to build — and under our THUNKLESS system-FEX config it is the driver that actually
# renders every native x86 Linux title. So the pinned image loop-mounts read-only as a LOWER
# layer at /run/novadeck/guestos-lower, and an overlayfs lays the payload staged below (the
# Turnip built by packages/mesa-x86 from the host mesa's exact source pin + patch list) over it
# at /usr/share/guestos/fex-mesa. The guest tree every consumer sees carries OUR driver; the
# pinned artifact itself stays byte-identical to its pin.
#
# BOTH x86 consumers read the merged mountpoint: the compat tool probes it, and rootfs/overlay's
# Config.json points the system FEX's `RootFS` at the same path — one tree for every x86
# consumer, and FEXServer no longer erofsfuse-mounts the image per-user. (Mechanism adopted from
# a peer distro's guestos mount for the same guest image; see the commit that added it.)
#
# systemd itself creates missing mountpoints under /run, and x-systemd.requires-mounts-for on
# the overlay row orders it after the lower mount — no unit, no tmpfiles.
#
# nofail on both, deliberately: this feeds native x86 Linux games only. A missing or corrupt
# guest must cost x86 Linux titles, never a boot. That makes every failure here a quiet one --
# hence the gates below, and tests/test-graphics-provider.sh for the parts visible in
# committed files.
#
# x-systemd.before=local-fs.target ON BOTH ROWS, and it is not decoration: `nofail` does TWO
# things, and the second one is a shutdown bug. Besides demoting local-fs.target's dependency
# from Requires= to Wants= (which is what we want), it also DROPS the unit's
# Before=local-fs.target ordering. Without that ordering these two mounts are torn down in the
# FIRST shutdown wave, concurrently with the session that is still using them, instead of after
# local-fs.target stops like every other filesystem on the box.
#
# MEASURED on HW (dev card, three consecutive reboots, 2026-08-27), each one identical:
#
#   [44.716] Unmounting /usr/share/guestos/fex-mesa...     <- session still up
#   [44.755] umount: /usr/share/guestos/fex-mesa: target is busy.
#   [44.759] Failed unmounting /usr/share/guestos/fex-mesa.
#   [44.844] Unmounting /run/novadeck/guestos-lower...     <- overlay STILL MOUNTED
#   [44.877] Unmounted /run/novadeck/guestos-lower.        <- and it SUCCEEDS
#   [44.941] session-1.scope: Deactivated successfully.    <- the holder, 185ms too late
#
# The busy was Decky's PluginLoader, back when it ran as an x86 binary under system FEX: its guest
# libs were mapped out of the merged tree and it held the overlay until the session scope died.
# The loader is native now, but any x86 process alive at shutdown does the same. The
# real damage is the line after it -- a FAILED stop job is still a COMPLETED job, so the ordering
# between the two mounts is satisfied and systemd pulls the erofs lower out from under a live
# overlay. The superblock survives (the overlay pins it), so this has cost us nothing visible
# yet, but "lowerdir is a detached mount" is not a state to leave a shutdown in.
#
# Restoring the ordering moves both unmounts into the late wave, next to /tmp and the offload
# binds, by which time the session scope is long gone. It does NOT re-arm the boot hazard nofail
# exists to prevent: Wants= is untouched, so a missing or corrupt guest still cannot fail the
# boot, and neither row can hang local-fs.target waiting -- both mount a file that is already on
# the mounted root (no device probe, no network), and the overlay Requires= the lower via
# requires-mounts-for, so a missing guest fails both rows immediately instead of stalling.
#
# THE GATE IS NOT OPTIONAL, and its exit code is not the signal. `dump.erofs --path` returns 0 for
# a path that does not exist (it only prints "read inode failed" to stderr), so the check has to be
# on the CONTENT: pipe the file out and parse it. A rootfs bump to an image without a manifest
# would otherwise be discovered by a user, at x86 game launch, as a game that does not start.
echo "  injecting FEX guest graphics-provider mount (/usr/share/guestos/fex-mesa)"
guest_ero="$stage/usr/share/fex-emu/RootFS/ArchLinux.ero"
[ -f "$guest_ero" ] || { echo "ERROR: FEX guest rootfs missing at ${guest_ero#"$stage"}" >&2; exit 1; }

# A LISTING'S LENGTH IS NOT ITS COMPLETENESS, and both gates below read listings off this image.
# `[ -n "$guest_libs" ]` proves only that the read returned SOMETHING, and a short read of a 2 GB
# image returns a non-empty PREFIX: the libraries before the truncation point resolve, the ones
# after it do not, and the NEEDED gate then reports the first casualty as a missing dependency.
#
# MEASURED 2026-08-22: two release builds in a row failed with "libvulkan_freedreno.so NEEDs
# libdrm.so.2", both immediately after work/base's ArchLinux.ero had been rewritten by the dev ->
# release base switch -- while that same libdrm.so.2 was demonstrably present in the source AND in
# a hand-made copy of the staged image, listed with the same command. The third build passed with
# nothing changed. An hour went into hunting a dependency break that did not exist, and the error
# message pointed at mesa the whole time.
#
# So establish that the staged image IS the source image before trusting anything read out of it.
# Size is the entire check: cp either brought all 2 GB across or it did not, and a mismatch is a
# short copy rather than anything about drivers -- which is what the message has to say, because
# the failure it replaces was convincing and wrong.
src_ero="$BASE/usr/share/fex-emu/RootFS/ArchLinux.ero"
if [ -f "$src_ero" ]; then
  staged_bytes="$(stat -c %s "$guest_ero")"
  src_bytes="$(stat -c %s "$src_ero")"
  [ "$staged_bytes" = "$src_bytes" ] || {
    echo "ERROR: the staged FEX guest is $staged_bytes bytes against $src_bytes at the source --" >&2
    echo "       a short copy, NOT a dependency problem. Do not go looking at mesa." >&2
    exit 1; }
fi
dump.erofs --cat --path=/graphics_provider.json "$guest_ero" 2>/dev/null | python3 -c '
import json, sys
try:
    manifest = json.load(sys.stdin)["graphics_provider_v0"]
except (ValueError, KeyError, TypeError) as exc:
    sys.exit(f"the pinned FEX guest ships no usable /graphics_provider.json ({exc}) -- "
             "the FEX compat tool probes that path and would find nothing")
# Both arches or 32-bit titles break silently; the schema allows a list or an object.
arches = manifest.get("architectures", {})
for arch in ("x86_64-linux-gnu", "i386-linux-gnu"):
    if arch not in arches:
        sys.exit(f"the guest manifest does not declare {arch}")
' || { echo "ERROR: FEX guest graphics-provider manifest check failed (see above)" >&2; exit 1; }

# The x86 mesa payload (make mesa-x86): Turnip plus the freedreno/zink GL stack. REQUIRED, not
# best-effort: the Makefile orders the build so it always exists here, and a partial payload
# shadowing half the driver pair (or half a GL stack whose pieces link each other's version) is
# the exact quiet failure this stage exists to prevent.
payload="$ROOT/work/mesa-x86/out"
payload_dest="usr/share/novadeck/guestos-x86-mesa"
echo "  staging FEX guest x86 mesa payload: Turnip + GL (/$payload_dest)"
for f in usr/lib/libvulkan_freedreno.so usr/lib32/libvulkan_freedreno.so \
         usr/share/vulkan/icd.d/freedreno_icd.x86_64.json \
         usr/share/vulkan/icd.d/freedreno_icd.i686.json \
         usr/lib/libxcb-keysyms.so.1 usr/lib32/libxcb-keysyms.so.1 \
         usr/lib/libVkLayer_MESA_vram_report_limit.so usr/lib/libVkLayer_MESA_vram_report_limit.i686.so \
         usr/share/vulkan/implicit_layer.d/VkLayer_MESA_vram_report_limit.json \
         usr/share/vulkan/implicit_layer.d/VkLayer_MESA_vram_report_limit.i686.json \
         usr/lib/libVkLayer_novadeck_game_priority.so usr/lib/libVkLayer_novadeck_game_priority.i686.so \
         usr/share/vulkan/implicit_layer.d/VkLayer_novadeck_game_priority.x86_64.json \
         usr/share/vulkan/implicit_layer.d/VkLayer_novadeck_game_priority.i686.json \
         usr/lib/libGLX_mesa.so.0 usr/lib/libEGL_mesa.so.0 usr/lib/libgbm.so.1 \
         usr/lib/dri/msm_dri.so usr/lib/gbm/dri_gbm.so \
         usr/lib32/libGLX_mesa.so.0 usr/lib32/libEGL_mesa.so.0 usr/lib32/libgbm.so.1 \
         usr/lib32/dri/msm_dri.so usr/lib32/gbm/dri_gbm.so \
         usr/share/glvnd/egl_vendor.d/50_mesa.json; do
  [ -s "$payload/$f" ] || { echo "ERROR: mesa-x86 payload incomplete: missing $f (make mesa-x86)" >&2; exit 1; }
done
mkdir -p "$stage/$payload_dest"
cp -a "$payload/usr" "$stage/$payload_dest/"
# The payload's own layer manifests must keep a manifest-relative library_path, for the same
# silent-drop reason as the lsfg-vk manifests below.
for m in "$stage/$payload_dest"/usr/share/vulkan/implicit_layer.d/VkLayer_MESA_vram_report_limit*.json \
         "$stage/$payload_dest"/usr/share/vulkan/implicit_layer.d/VkLayer_novadeck_game_priority*.json; do
  grep -q '"library_path": "\.\./\.\./\.\./lib/' "$m" \
    || { echo "ERROR: ${m#"$stage"} lost its manifest-relative library_path" >&2; exit 1; }
done
# Our turnip drirc (heap_memory_percent) for the x86 Turnip too: it reads the guest's drirc.d.
install -Dm0644 "$ROOT/rootfs/overlay/usr/share/drirc.d/01-novadeck-turnip.conf" \
  "$stage/$payload_dest/usr/share/drirc.d/01-novadeck-turnip.conf"

# The lsfg-vk frame-generation Vulkan layer (make lsfg-vk), into the SAME payload so it rides the
# same overlay and the same NEEDED gate below. REQUIRED for the same reason the Turnip is: half a
# layer pair is worse than none, and the Makefile orders the fetch so this always exists here.
#
# It is INERT unless three things line up: the user owns Lossless Scaling, has switched it to the
# `lsfg-vk` Steam beta branch (the only place the v2 shader DLL is published), and has enabled
# frame generation for a specific game. It is an implicit layer, so it would otherwise load into
# every x86 Vulkan app on the device -- DISABLE_LSFGVK=1 in the session env is what keeps it off,
# and the per-game env tombstone is what lifts it. See packages/lsfg-vk/payload.pin.
lsfg_payload="$ROOT/work/lsfg-vk-x86/out"
echo "  staging FEX guest lsfg-vk frame-generation layer (/$payload_dest)"
for f in usr/lib/liblsfg-vk-layer.so usr/lib/liblsfg-vk-layer.x86.so usr/bin/lsfg-vk-cli \
         usr/share/vulkan/implicit_layer.d/VkLayer_LSFGVK_frame_generation.json \
         usr/share/vulkan/implicit_layer.d/VkLayer_LSFGVK_frame_generation.x86.json; do
  [ -s "$lsfg_payload/$f" ] \
    || { echo "ERROR: lsfg-vk payload incomplete: missing $f (make lsfg-vk)" >&2; exit 1; }
done
cp -a "$lsfg_payload/usr" "$stage/$payload_dest/"

# Re-assert the manifest-relative library_path on the STAGED copy, not just where fetch.sh checked
# it. An absolute path here resolves against the container's /usr under Valve's /run/gfx republish
# and the Vulkan loader drops the layer with NO error -- the same silent-drop class the mesa ICDs
# are rewritten for above, and a silent drop is indistinguishable from "frame generation is off".
for m in "$stage/$payload_dest"/usr/share/vulkan/implicit_layer.d/VkLayer_LSFGVK_*.json; do
  grep -q '"library_path": "\.\./\.\./\.\./lib/' "$m" \
    || { echo "ERROR: ${m#"$stage"} lost its manifest-relative library_path between fetch and stage" >&2; exit 1; }
done

# No two layers may share a name. In a container running native x86 games the host's manifests and
# these land in one folder, and the Vulkan loader keeps one of several layers with the same name:
# whichever it read first, even one it then cannot load. Which one that is depends on folder order.
# Seen on the Pocket ACE 2026-11-24: the x86_64 vram-report-limit layer was dropped for the aarch64
# one after two unrelated manifests were added.
check_layer_names() {  # <implicit_layer.d>...
  python3 - "$@" <<'PYNAMES'
import json, pathlib, sys
seen = {}
for folder in map(pathlib.Path, sys.argv[1:]):
    manifests = sorted(folder.glob("*.json"))
    if not manifests:
        sys.exit(f"ERROR: {folder}: no layer manifests to check")
    for path in manifests:
        name = json.loads(path.read_text())["layer"]["name"]
        if name in seen:
            sys.exit(f"ERROR: {path} and {seen[name]} are both named {name}; the Vulkan loader keeps only one")
        seen[name] = path
PYNAMES
}
check_layer_names "$stage/usr/share/vulkan/implicit_layer.d" "$stage/$payload_dest/usr/share/vulkan/implicit_layer.d"

# NEEDED-closure gate: every DT_NEEDED of every payload .so must resolve inside the merged guest
# (the guest's own libdir, or the payload itself, which overlays it). An ICD with an unresolvable
# dep is dropped SILENTLY by pressure-vessel's dlopen inspection and dies quietly under system
# FEX, so this is the same class of check as the manifest gate above — a build-time answer to a
# question that otherwise reaches a player first. readelf is arch-agnostic, so the aarch64 build
# container reads these x86 ELFs fine.
# `2>/dev/null` USED TO BE ON THE dump.erofs BELOW, and it hid the only evidence that mattered.
# When the listing comes back short, every NEEDED after the cut looks unresolvable and the gate
# blames the first one -- a message naming mesa for a fault that has nothing to do with it. Keep
# the tool's own complaint and print it with the refusal, along with how much of a listing we
# actually got, so the next reader can tell "the guest does not ship this" from "the read failed".
# ASK ABOUT ONE FILE AT A TIME. This used to list the whole directory once and grep the result,
# and that instrument is not reliable here: release builds failed intermittently -- five runs went
# fail, fail, pass, fail, pass with nothing changed -- each time naming a DIFFERENT library the
# guest demonstrably ships (libdrm.so.2 on three runs, libX11-xcb.so.1 on another). The listing was
# not short when it happened: 2067 entries off the full-size image, dump.erofs silent. So the fault
# was in matching against a 2000-entry blob, not in the read, and the error it produced sent the
# reader to mesa for a fault that had nothing to do with mesa.
#
# A per-path query has no such failure mode and is exact: present prints the entry, absent prints
# nothing (and "read inode failed" on stderr, which is why the EXIT CODE is not the signal here --
# same reason as the manifest gate above). Forty-odd invocations at build time is a fair price for
# a gate that means what it says.
guest_has() {  # <libdir> <soname> -> 0 if the pinned guest ships it
  [ -n "$(dump.erofs --ls --path="/$1/$2" "$guest_ero" 2>/dev/null)" ]
}
for libdir in usr/lib usr/lib32; do
  # The instrument itself is checked once per libdir, against a file every guest must have: if this
  # cannot find libc, the query is broken and every answer below is worthless.
  guest_has "$libdir" libc.so.6 \
    || { echo "ERROR: cannot read /$libdir/libc.so.6 out of the pinned FEX guest -- the guest image or dump.erofs is unusable, and no dependency verdict below can be trusted" >&2; exit 1; }
  # dri/ and gbm/ too: since the payload carries GL, msm_dri.so and dri_gbm.so are what the guest
  # loaders actually dlopen, and their libgallium NEEDED is the dep most likely to go astray.
  for so in "$stage/$payload_dest/$libdir"/*.so* "$stage/$payload_dest/$libdir"/dri/*.so \
            "$stage/$payload_dest/$libdir"/gbm/*.so; do
    [ -e "$so" ] || continue   # a libdir with no .so at all must not match the glob literally
    # THE LIBDIR TO COMPARE AGAINST IS CHOSEN BY ELF CLASS, NOT BY DIRECTORY, and that is not
    # pedantry: since lsfg-vk, usr/lib holds a 32-bit ELF on purpose. Upstream's Vulkan layer
    # manifests carry a manifest-relative library_path (`../../../lib/liblsfg-vk-layer.x86.so`),
    # which is exactly what makes them resolve under both our overlay and Valve's /run/gfx
    # republish -- so the i686 layer has to sit in usr/lib beside the 64-bit one, and the licence
    # (CC-BY-NC-ND) says we do not rewrite their manifest to move it. Judging that file against
    # the guest's 64-bit /usr/lib would still PASS, because the sonames it needs (libstdc++.so.6,
    # libm, libgcc_s, libc) exist in both libdirs -- so the gate would be right by luck and would
    # stay right by luck until the day some payload needed a soname present in only one arch.
    case "$(readelf -h "$so" | sed -n 's/.*Class:[[:space:]]*ELF\(32\|64\).*/\1/p')" in
      32) needdir=usr/lib32 ;;
      64) needdir=usr/lib   ;;
      *)  echo "ERROR: ${so#"$stage"}: cannot read ELF class -- not an ELF, or readelf failed" >&2; exit 1 ;;
    esac
    for need in $(readelf -d "$so" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'); do
      if ! guest_has "$needdir" "$need" \
         && [ ! -e "$stage/$payload_dest/$needdir/$need" ] \
         && [ ! -e "$stage/$payload_dest/$libdir/$need" ]; then
        echo "ERROR: ${so#"$stage"} NEEDs $need, which neither the guest /$needdir nor the payload provides" >&2
        exit 1
      fi
    done
  done
done

# Only our drivers in the guest's driver folders. Before every native x86 Linux game, pressure-vessel
# resolves each DRI driver and Vulkan ICD the guest lists, through the x86 ld.so under FEX. The guest
# lists 66 DRI names and 9 Vulkan drivers per arch, and almost none can load on these SoCs. Measured
# on the Pocket FIT (2026-11-24, Parking Garage Rally Circuit, warm, 5+5 launches): the window 0.7 s
# sooner, and every filtered launch faster than every unfiltered one. A slower SoC has more to gain.
#
# The payload keeps msm (the kernel driver's name picks it), kgsl, libdril (what the others link to)
# and zink (a per-title opt-in); the rest of Mesa's names are display-only kmsro ones. Then each folder
# is marked OPAQUE, so overlayfs hides the guest's own entries behind ours. Hidden with them: the
# guest's software fallbacks (lavapipe, swrast).
#
# user.overlay.opaque + the overlay row's `userxattr`, not trusted.overlay.opaque: the build container
# has no CAP_SYS_ADMIN and cannot set trusted.*. If the marker or the option is lost, the mount
# still works and the guest's folders are simply back.
hide_guest_drivers() {  # <payload root>
  local root="$1" keep="kgsl_dri.so libdril_dri.so msm_dri.so zink_dri.so" libdir name entry
  for libdir in lib lib32; do
    for name in $keep; do
      [ -e "$root/usr/$libdir/dri/$name" ] \
        || { echo "ERROR: x86 payload has no usr/$libdir/dri/$name, and the guest's copy is about to be hidden" >&2; return 1; }
    done
    for entry in "$root/usr/$libdir"/dri/*; do
      case " $keep " in *" ${entry##*/} "*) ;; *) rm -f "$entry" ;; esac
    done
  done
  python3 - "$root/usr/lib/dri" "$root/usr/lib32/dri" "$root/usr/share/vulkan/icd.d" <<'PYOPAQUE'
import os, sys
for d in sys.argv[1:]:
    os.setxattr(d, "user.overlay.opaque", b"y")
    if os.getxattr(d, "user.overlay.opaque") != b"y":
        sys.exit(f"ERROR: {d}: user.overlay.opaque did not stick")
PYOPAQUE
}
echo "  hiding the FEX guest's unusable drivers behind ours"
hide_guest_drivers "$stage/$payload_dest"

mkdir -p "$stage/usr/share/guestos/fex-mesa"
if ! grep -q '/usr/share/guestos/fex-mesa' "$stage/etc/fstab" 2>/dev/null; then
  printf '%s\n' \
    '# FEX x86 guest: the pinned guest image, loop-mounted as the LOWER layer of the merged' \
    '# guest tree below. nofail: a missing or corrupt guest must never hold up a boot.' \
    '/usr/share/fex-emu/RootFS/ArchLinux.ero  /run/novadeck/guestos-lower  erofs  loop,ro,nofail,noatime,x-systemd.before=local-fs.target  0 0' \
    '# The merged FEX guest, for BOTH x86 consumers: Valve'"'"'s FEX compat tool (Steam app' \
    '# 3127680) probes this path for graphics_provider.json, and the system FEX Config.json' \
    '# points RootFS here. Our x86 Turnip payload overlays the guest'"'"'s stock driver.' \
    'overlay  /usr/share/guestos/fex-mesa  overlay  ro,nofail,userxattr,lowerdir=/usr/share/novadeck/guestos-x86-mesa:/run/novadeck/guestos-lower,x-systemd.requires-mounts-for=/run/novadeck/guestos-lower,x-systemd.before=local-fs.target  0 0' \
    >>"$stage/etc/fstab"
fi

# STAGE android-guest-payload — the ANDROID guest's slot in the same /usr/share/guestos namespace,
# for Valve's Lepton compat tool (Steam app 3029110).
#
# NOT a mount and deliberately not an fstab row, unlike fex-mesa above: there is no image to
# mount here, because Lepton ships the Android rootfs itself (its images/rootfs, ~4200 files).
# What this path is for is the DISTRO's contribution INTO that guest — liblepton/mounting.sh
# walks it with `find . -type f` and bind-mounts every file at its matching absolute path in the
# container, so a file at vendor/lib64/egl/libEGL_mesa.so here lands at
# /vendor/lib64/egl/libEGL_mesa.so inside Android.
#
# The DIRECTORY must exist even when it has nothing in it. mounting.sh does `pushd "${OVERLAY}"`
# under `set -e`, so an ABSENT directory kills the launch outright, before any container is built
# — measured on a Pocket ACE 2026-08-22 (issue #58):
#
#     liblepton/mounting.sh: line 79: pushd: /usr/share/guestos/android: No such file or directory
#
# WHAT IT CARRIES: the Android/bionic Mesa build from packages/mesa-android — Turnip plus the
# EGL/GLES trio and the gallium/gbm libraries around them. liblepton/properties.sh defaults the
# guest to `ro.hardware.egl=mesa` + `ro.hardware.vulkan=freedreno` +
# `mesa.loader.driver.override=zink`, which makes Android's loader open
# /vendor/lib64/egl/libEGL_mesa.so and /vendor/lib64/hw/vulkan.freedreno.so by those exact
# FILENAMES. Lepton's own image ships only the *_swiftshader.so trio, so with this slot empty
# libEGL aborted — `couldn't find an OpenGL ES implementation` — taking surfaceflinger and the
# composer HAL with it (issue #58, measured on a Pocket S2 2026-08-23). On `lepton start dev`
# that was fatal and the guest never finished booting; a Steam launch reached `Boot complete!`
# anyway because init restarts the crashed services, so there the abort cost rendering rather
# than the boot. Either way it is why an Android title started and immediately went dark.
#
# Our aarch64 Turnip from packages/mesa is glibc-linked and could never load in a bionic process,
# which is why this is its own NDK cross-build rather than a copy of the host driver — off the
# same source pin and patch list, so the three drivers cannot drift. See packages/mesa-android.
#
# IT ALSO CARRIES ONE INIT SCRIPT, from rootfs/overlay rather than the mesa build:
# vendor/etc/init/novadeck-gfx.rc, which takes the guest off Lepton's forced
# `mesa.loader.driver.override=zink` and onto freedreno. Zink itself runs (Turnip is built with
# -Dandroid-strict=false), but its frames flash black bars on our host stack -- with Valve's own
# guest Mesa too. The file documents the measurement.
#
# NOT owed, though an earlier revision of this comment claimed otherwise: gralloc (Lepton already
# ships gralloc.minigbm_msm.so and the matching mapper@4.0 impl) and adbd (it runs on its own and
# listens on tcp:5555 once the kernel carries binder). /vendor/bin/restore_vulkan_layers.sh is
# NOT owed either — that one was listed here in error: the guest already runs it, which is where
# the benign `find: '/vendor/enabled_vulkan_layers/'` in the logcat comes from (mounting.sh
# creates that directory only when a vulkan layer is enabled, and none is by default).
#
# `LEPTON_FORCE_SOFTWARE=true` still selects the shipped SwiftShader and bypasses everything
# staged here — which is how the rest of the stack (binder, system_server, boot_completed, adbd,
# the pasta forward) was confirmed healthy while this slot was empty, and remains the control to
# fall back to when separating a driver fault from anything else.
#
# REQUIRED, not best-effort, for the same reason as the mesa-x86 payload above: the Makefile
# orders the build so it always exists here, and a HALF-staged driver set is the exact quiet
# failure this stage exists to prevent — Android's loader gives no useful diagnostic for a
# missing library, and the abort takes the process that would have logged it.
android_payload="$ROOT/work/mesa-android/out"
android_slot="usr/share/guestos/android"
echo "  staging Android guest Mesa payload (/$android_slot)"
for f in vendor/lib64/hw/vulkan.freedreno.so \
         vendor/lib64/egl/libEGL_mesa.so \
         vendor/lib64/egl/libGLESv2_mesa.so \
         vendor/lib64/egl/libGLESv1_CM_mesa.so \
         vendor/lib64/libgallium_dri.so \
         vendor/lib64/libgbm_mesa.so \
         vendor/lib64/dri_gbm.so; do
  [ -s "$android_payload/$f" ] || { echo "ERROR: mesa-android payload incomplete: missing $f (make mesa-android)" >&2; exit 1; }
done
# THE SLOT HAS TWO SOURCES, and they MERGE here. rootfs/overlay (injected far above, ~line 205)
# already placed vendor/etc/init/novadeck-gfx.rc in this tree; `cp -a .../vendor` onto an existing
# vendor/ merges into it rather than nesting. That ordering is load-bearing and invisible: reorder
# these two stages, or switch this to an `rm -rf` + copy, and the .rc disappears from the image
# with no error -- and the guest goes back to zink and its black bars. Hence the gate below.
mkdir -p "$stage/$android_slot"
cp -a "$android_payload/vendor" "$stage/$android_slot/"

# The driver-selection init script must have survived the merge; see the file itself for the
# measurement.
android_rc="$stage/$android_slot/vendor/etc/init/novadeck-gfx.rc"
[ -s "$android_rc" ] || { echo "ERROR: ${android_rc#"$stage"} is missing -- rootfs/overlay's copy was clobbered by the payload merge, and the guest will run on zink" >&2; exit 1; }
grep -q 'mesa.loader.driver.override msm' "$android_rc" \
  || { echo "ERROR: ${android_rc#"$stage"} no longer sets the mesa driver override -- Lepton forces zink, whose frames flash black bars on our host stack" >&2; exit 1; }
# Same merge, same gate: the guest's atrace HAL .rc, replaced by one with no service (see the file).
atrace_rc="$stage/$android_slot/vendor/etc/init/android.hardware.atrace@1.0-service.rc"
[ -f "$atrace_rc" ] && ! grep -q '^service ' "$atrace_rc" \
  || { echo "ERROR: ${atrace_rc#"$stage"} is missing or defines a service -- the guest's atrace HAL would abort every 5 s and flood its log" >&2; exit 1; }
# THE FOSSILIZE LAYER, and the host-side manifest that makes it findable. Both are REQUIRED
# for any Android title to launch at all — this is not a rendering nicety.
#
# Lepton enables the fossilize shader-cache layer on every launch with no guard and no opt-out
# (liblepton/vulkan_layers.sh:181; the RPO and FDM layers immediately above it ARE env-gated), and
# runs under `set -euo pipefail`. `find_vulkan_layer` looks only in the slot dir below, so an absent
# layer is a fatal launch failure ~5s in, with nothing in the session log — Lepton logs to
# ~/.local/share/lepton/logs/lepton-steamlaunch-<appid>.log. Measured on a Pocket ACE 2026-08-29,
# Lepton v2.8.9 (issue #58). The layer is upstream Fossilize built for bionic
# (packages/fossilize-android); a hand-written no-op stub stood in until its device-extension
# passthrough was found broken -- see that package's README.
fossilize_payload="$ROOT/work/fossilize-android/out"
fossilize_so="$fossilize_payload/vendor/vulkan_layers/libVkLayer_fossilize.so"
[ -s "$fossilize_so" ] \
  || { echo "ERROR: fossilize payload missing: ${fossilize_so#"$ROOT"/} (make fossilize-android)" >&2; exit 1; }
echo "  staging the fossilize vulkan layer (/$android_slot/vendor/vulkan_layers)"
install -Dm0644 "$fossilize_so" "$stage/$android_slot/vendor/vulkan_layers/libVkLayer_fossilize.so"

# THE MANIFEST IS THE OTHER HALF, and it is the half that is easy to forget: Lepton maps the .so's
# basename to the layer ID it writes into the guest's settings with
#   find /usr/share/vulkan -name '*.json' | xargs jq -r '… select(.library_path | endswith($NAME)) | .name'
# and get_vulkan_layer_id requires EXACTLY ONE match — zero or two both return 1, the same fatal
# path as a missing .so. (`jq` itself is in PKGS for exactly this; without it the pipeline is empty
# and every lookup fails identically.)
#
# NOT in implicit_layer.d/ or explicit_layer.d/. Those are the directories the HOST's vulkan loader
# scans, and this manifest points at an Android/bionic .so the host must never try to load. Lepton's
# find is recursive over /usr/share/vulkan, so a sibling directory satisfies it while staying
# invisible to the host loader. Changing this path to a *_layer.d/ name would make every host vulkan
# app try to load a bionic library.
install -Dm0644 "$ROOT/packages/fossilize-android/layer.json" \
                "$stage/usr/share/vulkan/novadeck-guest-layer.d/novadeck-fossilize.json"

# The manifest's library_path must name the file we just staged, or the ID lookup finds nothing and
# the launch dies exactly as if the layer were absent. Two files, one path, drifting independently.
grep -q '/usr/share/guestos/android/vendor/vulkan_layers/libVkLayer_fossilize.so' \
     "$stage/usr/share/vulkan/novadeck-guest-layer.d/novadeck-fossilize.json" \
  || { echo "ERROR: the staged vulkan layer manifest does not point at the staged layer" >&2; exit 1; }

# Take the freeform windowing feature away from the guest. Lepton's images/rootfs declares
# android.software.freeform_window_management unconditionally, and NOTHING in the guest gates it on
# persist.waydroid.multi_windows the way stock waydroid does. With the feature declared but
# multi_windows unset, the two halves disagree: the composer runs single-window -- one wl_surface
# carrying the whole Android display -- while Android still opens the title into a FREEFORM window.
# The guest then presents a small floating window, title bar and all, sitting on the launcher
# wallpaper. Measured on a Pocket ACE 2026-08-24: task mode=freeform, bounds 824x464 inside a
# 2560x1440 display, with the launcher fullscreen behind it.
#
# There is no runtime lever. ActivityTaskManagerService ORs the PackageManager feature with
# development_enable_freeform_windows_support, so clearing the setting is a no-op while the feature
# is declared; and `am start --windowingMode 1` does not stick, because TaskLaunchParamsModifier
# puts the task straight back into freeform (measured -- the relaunched task came back mode=freeform).
# Removing the DECLARATION is the only thing that works, and Lepton's overlay is a per-file bind
# mount that can replace a file but never delete one -- hence an empty <permissions/> shadowing
# Valve's copy at the same path, rather than an absence.
#
# NOT gated on NOVADECK_DEV: this is a fix every image wants, not an instrument.
install -Dm0644 "$ROOT/rootfs/guestos/android.software.freeform_window_management.xml" \
                "$stage/$android_slot/system/etc/permissions/android.software.freeform_window_management.xml"

# A SECOND init script, DEV CARDS ONLY: a logcat capture that writes inside the guest to /data,
# whose overlay upperdir lives on the host and so outlives the container. Every host-side capture
# of this guest has been an `adb logcat` racing Lepton's teardown, and the race is unwinnable --
# each one ends exactly at app start, which is why "the title starts and immediately exits" is
# still unmeasured (issue #58). See the file for the rest of the reasoning.
#
# It is staged from rootfs/guestos/ rather than rootfs/overlay/ SPECIFICALLY so that this gate can
# exist. rootfs/overlay is copied into every image unconditionally, so a debugging instrument placed
# there ships to users -- and this one writes continuously, to an SD card, for the life of every
# Android title. tests/test-android-guestos.sh asserts the gate is still here.
if [ "${NOVADECK_DEV:-}" = "1" ]; then
  echo "  [TEST] staging the Android guest logcat capture (dev cards only)"
  install -Dm0644 "$ROOT/rootfs/guestos/novadeck-logcat.rc" \
                  "$stage/$android_slot/vendor/etc/init/novadeck-logcat.rc"
  # 0755: the .rc runs it as `sh <script>`, but a capture instrument that silently does nothing
  # because it lost its exec bit is the exact failure this whole slot keeps producing.
  install -Dm0755 "$ROOT/rootfs/guestos/novadeck-logcat.sh" \
                  "$stage/$android_slot/vendor/bin/novadeck-logcat.sh"
fi

# The payload is handed back to the build USER by its container (so the host can cache it), and
# that uid means nothing inside the image. Modes are already 0644/0755 from `install`, so this is
# ownership only — but a read-only root whose files claim to belong to uid 1000 is a lie that
# costs someone an afternoon later.
chown -R 0:0 "$stage/$android_slot"

# STAGE android-shared-payload — Google Play and the framework fix for the SHARED Android container
# (/usr/bin/novadeck-android, novadeck-android.service). NOT the guestos slot above, which Lepton
# bind-mounts into EVERY Android launch: these ride in only through NOVADECK_ANDROID_OVERLAY, which
# only that one container sets, so Valve's own Android titles keep the stock image.
#
#   /usr/share/novadeck-android/sdk<N>/       packages/android-gapps (Play Store, Play services, the
#                                             Services Framework, their permission/sysconfig files,
#                                             a touch keyboard) + rootfs/android-shared (the Steam pad
#                                             key layout). <N> is the guest SDK that set was built
#                                             for; novadeck-android mounts it only into a guest of
#                                             that SDK and says so otherwise.
#   /usr/lib/novadeck/android-framework/      packages/lepton-framework: the tools novadeck-android
#                                             builds the framework fix with, on the device, for
#                                             whatever Lepton image Steam installed (smali/baksmali
#                                             as dex for the guest's ART, and the three scripts).
#
# REQUIRED, like the payloads above: the Makefile orders both fetches before this runs, and a Play
# Store title that opens onto a guest with no Play in it would be the quiet failure.
shared_root="usr/share/novadeck-android"
# One set per guest SDK: payload.pin (Android 11) -> out/, payload-sdk34.pin (Android 14) -> out-sdk34/.
for gapps in payload.pin:out payload-sdk34.pin:out-sdk34; do
  gapps_pin="$ROOT/packages/android-gapps/${gapps%%:*}"
  gapps_payload="$ROOT/work/android-gapps/${gapps#*:}"
  gapps_sdk="$(sed -n 's/^sdk:[[:space:]]*//p' "$gapps_pin" | head -1)"
  [[ "$gapps_sdk" =~ ^[0-9]+$ ]] \
    || { echo "ERROR: packages/android-gapps/${gapps%%:*} has no numeric sdk:" >&2; exit 1; }
  for f in system/product/priv-app/Phonesky/Phonesky.apk \
           system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk \
           system/system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk \
           system/product/app/SimpleKeyboard/SimpleKeyboard.apk; do
    [ -s "$gapps_payload/$f" ] \
      || { echo "ERROR: android-gapps payload incomplete: missing ${gapps#*:}/$f (make android-gapps)" >&2; exit 1; }
  done
  echo "  staging Google Play for the shared Android container (/$shared_root/sdk$gapps_sdk)"
  mkdir -p "$stage/$shared_root/sdk$gapps_sdk"
  cp -a "$gapps_payload/system" "$stage/$shared_root/sdk$gapps_sdk/"
  cp -a "$ROOT/rootfs/android-shared/." "$stage/$shared_root/sdk$gapps_sdk/"
done
fw_tools="usr/lib/novadeck/android-framework"
for f in smali.dex.jar baksmali.dex.jar api; do
  [ -s "$ROOT/work/lepton-framework/out/$f" ] \
    || { echo "ERROR: lepton-framework payload incomplete: missing $f (make lepton-framework)" >&2; exit 1; }
done
echo "  staging the on-device framework-fix tools (/$fw_tools)"
mkdir -p "$stage/$fw_tools"
cp "$ROOT"/work/lepton-framework/out/{smali.dex.jar,baksmali.dex.jar,api} \
   "$ROOT"/packages/lepton-framework/{restore-services.py,repack-jar.py,compile-odex.sh,patch-inputreader.py} \
   "$stage/$fw_tools/"
chown -R 0:0 "$stage/$fw_tools"
chmod 0755 "$stage/$fw_tools"
chmod 0644 "$stage/$fw_tools"/*
# Lepton bind-mounts these files one by one into the guest, where the host uid means nothing; the
# fetches ran as the build user.
chown -R 0:0 "$stage/$shared_root"
find "$stage/$shared_root" -type d -exec chmod 0755 {} +
find "$stage/$shared_root" -type f -exec chmod 0644 {} +

# Grow the home PARTITION to fill the device with systemd-repart (declarative, online — it issues
# a BLKPG resize so it works while the disk is in use, and relocates the GPT backup header for us).
# The stock systemd-repart.service is initrd-only (no [Install], Before=initrd-root-fs.target) and
# our initramfs carries no systemd to run it, so ship our own unit running the same tool early in
# real-root boot, before /home mounts. repart matches our partition by its discoverable "Linux
# /home" GUID (typecode 8302 in image/partition-table.txt), so it can never touch the root
# partition. That same GUID would make systemd's gpt-auto generator synthesize a competing
# home.mount, so the partition also carries GPT bit 63 ("no-auto") — /etc/fstab below is the one
# and only definition of home.mount.
#
# The ext4 grow used to ride SOLELY on x-systemd.growfs (mount-time). That RACED home.mount: on HW
# the mount+growfs ran before repart's enlargement was visible, so the fs was sized to the flashed
# ~1G while the partition became 8.7G — /home then filled instantly and the Steam seed died with
# ENOSPC (SteamUI never started). Fix: novadeck-grow-home now runs a wrapper that does repart THEN
# resize2fs, ordered Before=home.mount so the fs grow is a race-free OFFLINE resize (partition
# already enlarged, /home not yet mounted). Idempotent — resize2fs is a no-op once the fs fills the
# partition, so it is safe to run every boot; x-systemd.growfs remains only as a fallback.
install -d -m0755 "$stage/usr/lib/repart.d"
cat >"$stage/usr/lib/repart.d/50-novadeck-home.conf" <<'REPART'
[Partition]
# Match the existing /home partition (Linux /home GUID) and grow it to claim free space at the end
# of the disk. No SizeMinBytes/SizeMaxBytes -> repart expands it to take everything available.
Type=home
REPART

install -d -m0755 "$stage/usr/lib/novadeck"
cat >"$stage/usr/lib/novadeck/grow-home.sh" <<'GROW'
#!/bin/sh
# novadeck first-boot grow: enlarge the /home partition to fill the device, THEN grow its ext4.
# Runs from novadeck-grow-home.service, ordered Before=home.mount, so the fs grow is a race-free
# offline resize2fs (partition already enlarged, /home not yet mounted) rather than the mount-time
# x-systemd.growfs that lost a race to home.mount and left the ext4 at the flashed ~1G. Idempotent.
set -eu

# /dev/novadeck/, NOT /dev/disk/by-label/: this script resolves the partition and then hands its
# PARENT DISK to systemd-repart, which writes the GPT. With two novadeck media attached, by-label
# names an arbitrary one, so the by-label version of this line could grow the internal install's
# home partition — and rewrite the internal disk's GPT — while booted off a card. The scoped link
# only ever names a partition on the disk we booted from (69-novadeck-bootdisk.rules).
HOME_DEV=/dev/novadeck/novadeck-home

# Wait for udev to publish the home partition's symlink. Even ordered After systemd-udev-trigger,
# the probe that creates the symlink is async, so settle the queue and then poll briefly. A card
# without a home partition (nofail / old 2-partition test image) never shows it, so time out after
# ~10s and no-op (x-systemd.growfs covers any fs at mount) rather than hang boot.
udevadm settle --timeout=30 2>/dev/null || true
i=0
while [ ! -b "$HOME_DEV" ] && [ "$i" -lt 50 ]; do
  sleep 0.2
  i=$((i + 1))
done
if [ ! -b "$HOME_DEV" ]; then
  echo "[novadeck-grow-home] no ${HOME_DEV} after settle — nothing to grow (x-systemd.growfs covers any fs)"
  exit 0
fi
HOME_PART=$(readlink -f "$HOME_DEV")

# 1. Grow the partition to fill the disk (systemd-repart, declarative via /usr/lib/repart.d). Pass the
#    parent DISK EXPLICITLY: with no device argument, repart auto-detects the disk from the ROOT fs,
#    which fails on our btrfs root (mounted as the pseudo-device /dev/root — no initramfs) with
#    "Cannot determine correct backing block device". That was the flaky red boot error ("Failed to
#    start ... grow of /home"); deriving the disk from the home partition sidesteps root entirely.
#    Non-fatal: log and press on to resize2fs rather than throwing a boot error if it ever fails.
DISK=$(lsblk -no pkname "$HOME_PART" 2>/dev/null | head -n1)
if [ -n "${DISK:-}" ] && [ -b "/dev/${DISK}" ]; then
  systemd-repart --dry-run=no "/dev/${DISK}" \
    || echo "[novadeck-grow-home] systemd-repart on /dev/${DISK} failed (non-fatal; resize2fs still runs)" >&2
else
  echo "[novadeck-grow-home] could not resolve parent disk of ${HOME_PART} — skipping partition grow" >&2
fi

# Let udev settle so the enlarged partition's size is current before resize2fs.
udevadm settle 2>/dev/null || true

# 2. Grow the ext4 to fill the (now enlarged) partition. No-op once it already fills it; non-fatal so
#    a not-cleanly-unmounted fs can't block boot (x-systemd.growfs is the fallback).
resize2fs "$HOME_PART" || echo "[novadeck-grow-home] resize2fs skipped/failed (non-fatal)" >&2
GROW
chmod 0755 "$stage/usr/lib/novadeck/grow-home.sh"

install -d -m0755 "$stage/usr/lib/systemd/system"
cat >"$stage/usr/lib/systemd/system/novadeck-grow-home.service" <<'UNIT'
[Unit]
Description=novadeck first-boot grow of /home to fill the storage device (systemd-repart + resize2fs)
Documentation=man:systemd-repart(8)
DefaultDependencies=no
ConditionDirectoryNotEmpty=/usr/lib/repart.d
# After systemd-udev-trigger (block coldplug), else the home partition's by-label symlink isn't
# published yet when we run and the grow no-ops (HW: grow-home ran 1s before "Found device" and
# bailed). Before home.mount (not just local-fs-pre.target): the ext4 resize must complete while
# /home is still unmounted, else it races the mount-time x-systemd.growfs (see grow-home.sh).
After=systemd-udevd.service systemd-udev-trigger.service
Before=home.mount local-fs-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
# Wrapper: systemd-repart (grow partition) THEN resize2fs (grow ext4). 76/77 tolerance is inside it.
ExecStart=/usr/lib/novadeck/grow-home.sh

[Install]
WantedBy=sysinit.target
UNIT

# Enable on release: higher-priority preset (60 < 99 stock "disable *") + a build-time symlink
# fallback. The unit runs early (Before=local-fs-pre.target), pulled in via sysinit.target.
install -d -m0755 "$stage/usr/lib/systemd/system-preset"
echo "enable novadeck-grow-home.service" \
  >"$stage/usr/lib/systemd/system-preset/60-novadeck-storage.preset"
install -d -m0755 "$stage/etc/systemd/system/sysinit.target.wants"
ln -sf /usr/lib/systemd/system/novadeck-grow-home.service \
       "$stage/etc/systemd/system/sysinit.target.wants/novadeck-grow-home.service"

# Mask the stock systemd-repart.service. It's static but WantedBy=sysinit.target, so it also auto-runs
# in real-root boot and FAILS the same way our old unit did: with no device argument it can't resolve
# the btrfs /dev/root backing disk ("Cannot determine correct backing block device"), throwing a red
# "Failed to start Repartition Root Disk" every boot. novadeck-grow-home replaces it (explicit disk +
# resize2fs), so silence the duplicate. It STAYS masked now that the initramfs exists: the stock unit
# is initrd-only, and our initramfs is a plain shell script with no systemd in it to run the unit.
ln -sf /dev/null "$stage/etc/systemd/system/systemd-repart.service"
