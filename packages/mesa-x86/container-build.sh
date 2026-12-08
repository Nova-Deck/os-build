#!/usr/bin/env bash
# mesa-x86 container half — runs INSIDE the pinned x86 Arch image (see build.sh / builder.pin).
# Expects: SNAPSHOT (Arch Archive date, e.g. 2026/08/11), PATCHES (mesa patch list, may be
# empty), GPU_PRIORITY_PATCHES (the game-priority layer's, its whole source), HOST_UID/HOST_GID (for
# output ownership), the repo mounted at /repo.
set -euxo pipefail

: "${SNAPSHOT:?}" "${HOST_UID:?}" "${HOST_GID:?}"
OUT=/repo/work/mesa-x86/out

# HAND THE OUTPUT TREE BACK TO THE BUILD USER ON *ANY* EXIT, not just success. The gates below run
# AFTER `install`, so a gate that fires leaves a populated, root-owned out/ behind -- and the host
# half's `rm -rf "$WORKDIR/out"` on the next run then dies with "Permission denied" on every file,
# turning one honest gate failure into a build that cannot be retried without a container to clean
# up after it. Measured 2026-08-23, on the first failure this gate ever caught.
trap 'chown -R "$HOST_UID:$HOST_GID" /repo/work/mesa-x86 2>/dev/null || true' EXIT

# Pin the whole container to the guest rootfs snapshot: the driver must not reference glibc
# symbols newer than the rootfs ships, and every build dep must come from the rootfs's own
# package generation. multilib supplies the lib32-* halves for the i686 build.
echo "Server=https://archive.archlinux.org/repos/${SNAPSHOT}/\$repo/os/\$arch" >/etc/pacman.d/mirrorlist
printf '[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' >>/etc/pacman.conf
pacman -Syyuu --noconfirm
pacman -S --noconfirm --needed \
  meson ninja python-mako python-yaml python-packaging python-ply \
  bison flex cmake glslang vulkan-headers \
  libdrm libxcb libx11 libxshmfence libxrandr xcb-util-keysyms wayland wayland-protocols \
  libglvnd libxext libxfixes libxxf86vm expat zstd zlib \
  lib32-glibc lib32-gcc-libs lib32-libdrm lib32-libxcb lib32-libx11 \
  lib32-libxshmfence lib32-libxrandr lib32-xcb-util-keysyms \
  lib32-wayland lib32-zlib lib32-expat lib32-zstd \
  lib32-libglvnd lib32-libxext lib32-libxfixes lib32-libxxf86vm

# The mesa source is whatever the HOST mesa builds, fetched through the one helper every mesa
# build shares: it reads the URL + sha256 out of packages/mesa/PKGBUILD, tries upstream, falls
# back to the verified mirror, and refuses anything that does not match the pinned hash. One
# source of truth; a host mesa bump is a guest mesa bump with nothing else to edit.
/repo/packages/mesa/fetch-source.sh /tmp
SOURCE_TARBALL="$(bash -c 'source /repo/packages/mesa/PKGBUILD >/dev/null 2>&1; echo "${source[0]##*/}"')"
: "${SOURCE_TARBALL:?packages/mesa/PKGBUILD yielded no source url}"

cd /tmp
tar xf "$SOURCE_TARBALL"
cd "$(tar tf "$SOURCE_TARBALL" | head -1 | cut -d/ -f1)"

# Same patches, same order, as the host mesa build (declared in packages/mesa/source.pin).
for p in ${PATCHES:-}; do
  patch -p1 <"/repo/packages/mesa/patches/$p"
done

cat >/tmp/cross32 <<'EOF'
[binaries]
c = ['gcc', '-m32']
cpp = ['g++', '-m32']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[properties]
pkg_config_libdir = '/usr/lib32/pkgconfig:/usr/share/pkgconfig'

[host_machine]
system = 'linux'
cpu_family = 'x86'
cpu = 'i686'
endian = 'little'
EOF

# Turnip AND the GL stack. The guest image's own GL is Arch's x86 mesa of the snapshot date, which
# trails ours and so can reject a GPU our host mesa knows: on the A830 its freedreno refused the
# chip id (`fd_pipe_new2: unsupported GPU id 0x0 / chip id 0xe844050001`) and every x86 GL title
# fell back to zink. So the payload carries freedreno GL from the host mesa's own source pin, with
# zink beside it as the host build has it. GL ships as a whole stack, not just a driver: the
# guest's libGLX_mesa / libEGL_mesa / libgbm link the libgallium of THEIR version, so a lone
# libgallium-<ours> would never load. -Dglvnd: the guest's libGL/libEGL are glvnd dispatchers that
# pick up the *_mesa vendor libraries by name. -march=x86-64 baseline like the rootfs userspace --
# FEX emulates AVX in slower 128-bit halves, so a wider baseline would pessimize.
# -Dgles1=enabled: since Mesa 1224ff36188 ("mesa: don't advertise APIs that are not built"), a build
# without GLES1 puts no EGL_OPENGL_ES_BIT on any config. EGL's default EGL_RENDERABLE_TYPE is
# EGL_OPENGL_ES_BIT, so eglChooseConfig with an empty attribute list then matches nothing. Return to
# Monkey Island does exactly that before it makes a GL 3.2 core context: with no config its OpenGL
# renderer fails and it falls back to Vulkan, which draws black on Turnip.
common=(
  --buildtype release --prefix /usr
  -Db_ndebug=true
  -Dgallium-drivers=freedreno,zink -Dvulkan-drivers=freedreno -Dfreedreno-kmds=msm
  -Dvulkan-layers=vram-report-limit
  -Dplatforms=x11,wayland -Dglx=dri -Degl=enabled -Dgbm=enabled -Dglvnd=enabled
  -Dopengl=true -Dgles1=enabled -Dgles2=enabled
  -Dgallium-va=disabled -Dgallium-rusticl=false -Dvideo-codecs=
  -Dllvm=disabled -Dallow-fallback-for=libdrm
)
CFLAGS='-march=x86-64' CXXFLAGS='-march=x86-64' \
  meson setup build-x86_64 --libdir lib "${common[@]}"
ninja -C build-x86_64
DESTDIR=/tmp/dest-x86_64 meson install -C build-x86_64 --no-rebuild
CFLAGS='-march=x86-64' CXXFLAGS='-march=x86-64' \
  meson setup build-i686 --libdir lib32 --cross-file /tmp/cross32 "${common[@]}"
ninja -C build-i686
DESTDIR=/tmp/dest-i686 meson install -C build-i686 --no-rebuild

install -Dm0644 build-x86_64/src/freedreno/vulkan/libvulkan_freedreno.so    "$OUT/usr/lib/libvulkan_freedreno.so"
install -Dm0644 build-x86_64/src/freedreno/vulkan/freedreno_icd.x86_64.json "$OUT/usr/share/vulkan/icd.d/freedreno_icd.x86_64.json"
install -Dm0644 build-i686/src/freedreno/vulkan/libvulkan_freedreno.so      "$OUT/usr/lib32/libvulkan_freedreno.so"
install -Dm0644 build-i686/src/freedreno/vulkan/freedreno_icd.i686.json     "$OUT/usr/share/vulkan/icd.d/freedreno_icd.i686.json"

# TEMPORARY WORKAROUND (2026-08-19) — revalidate at the next fex-rootfs bump. Mesa writes an
# ABSOLUTE library_path into the ICD, which is only correct when this tree is mounted at /. It
# is not: Valve's compat tool republishes it as the /run/gfx graphics-provider mount, where
# /usr/lib/... resolves to the CONTAINER's /usr instead of the provider copy. A bare filename
# makes the Vulkan loader resolve through the dlopen search path, which is correct on every
# mount point (and is how Valve's own runtime ICDs are shipped). The guest ld.so.cache lists
# both drivers, so the merged-mount consumers resolve it identically. If a future guest image
# ships relative-path ICDs of its own (or Valve's tooling starts rewriting them), drop this.
sed -i 's|"library_path": "/usr/lib/libvulkan_freedreno.so"|"library_path": "libvulkan_freedreno.so"|' \
  "$OUT/usr/share/vulkan/icd.d/freedreno_icd.x86_64.json"
sed -i 's|"library_path": "/usr/lib32/libvulkan_freedreno.so"|"library_path": "libvulkan_freedreno.so"|' \
  "$OUT/usr/share/vulkan/icd.d/freedreno_icd.i686.json"
for icd in "$OUT"/usr/share/vulkan/icd.d/freedreno_icd.*.json; do
  grep -q '"library_path": "libvulkan_freedreno.so"' "$icd" \
    || { echo "ERROR: mesa-x86: $icd still carries an absolute library_path (mesa changed its ICD format?)" >&2; exit 1; }
done

# The vram-report-limit layer, both arches, as IMPLICIT layers gated on ENABLE_MESA_VRAM_REPORT_LIMIT
# (the host mesa recipe does the same; novadeck-steam turns it on in the games' gfx.txt). Shaped
# like the lsfg-vk payload layer: both .so files in usr/lib under distinct names, one manifest
# each, library_path relative to the manifest -- an absolute path resolves against the container's
# /usr under the compat tool's /run/gfx republish and the loader drops the layer silently. Each
# arch gets its own layer name: the host's manifest lands in the same folder, and the loader keeps
# one of several layers with the same name -- whichever it read first, even one it cannot load.
vram=src/vulkan/vram-report-limit-layer
install -Dm0644 "build-x86_64/$vram/libVkLayer_MESA_vram_report_limit.so" \
  "$OUT/usr/lib/libVkLayer_MESA_vram_report_limit.so"
install -Dm0644 "build-i686/$vram/libVkLayer_MESA_vram_report_limit.so" \
  "$OUT/usr/lib/libVkLayer_MESA_vram_report_limit.i686.so"
python3 - "build-x86_64/$vram/VkLayer_MESA_vram_report_limit.json" \
          "$OUT/usr/share/vulkan/implicit_layer.d" <<'EOF'
import json, os, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src) as f:
    m = json.load(f)
m["layer"]["enable_environment"] = {"ENABLE_MESA_VRAM_REPORT_LIMIT": "1"}
m["layer"]["disable_environment"] = {"DISABLE_MESA_VRAM_REPORT_LIMIT": "1"}
os.makedirs(dst, exist_ok=True)
base = m["layer"]["name"]
for name, lib, arch in (
        ("VkLayer_MESA_vram_report_limit.json", "libVkLayer_MESA_vram_report_limit.so", "x86_64"),
        ("VkLayer_MESA_vram_report_limit.i686.json", "libVkLayer_MESA_vram_report_limit.i686.so", "i686")):
    m["layer"]["name"] = f"{base}_{arch}"
    m["layer"]["library_path"] = "../../../lib/" + lib
    with open(os.path.join(dst, name), "w") as f:
        json.dump(m, f, indent=3)
        f.write("\n")
EOF

# The game-priority layer, both arches, from the host package's own patches: native x86 games load
# the guest's x86 Vulkan loader, which cannot use the aarch64 build. Same file layout as the layer
# above. novadeck-steam enables it for games through gfx.txt.
gp=/tmp/game-priority
mkdir -p "$gp"
for p in ${GPU_PRIORITY_PATCHES:?}; do
  patch -d "$gp" -p1 <"/repo/packages/novadeck-gpu-priority/patches/$p"
done
gplib=libVkLayer_novadeck_game_priority
gpflags=(-O2 -march=x86-64 -Wall -Werror -shared -fPIC -fvisibility=hidden
         -Wl,-z,relro,-z,now,-z,defs)
mkdir -p "$OUT/usr/lib"
gcc "${gpflags[@]}"      -o "$OUT/usr/lib/$gplib.so"      "$gp/game_priority.c" -lpthread
gcc -m32 "${gpflags[@]}" -o "$OUT/usr/lib/$gplib.i686.so" "$gp/game_priority.c" -lpthread
chmod 0644 "$OUT/usr/lib/$gplib.so" "$OUT/usr/lib/$gplib.i686.so"
python3 /repo/packages/mesa-x86/game-priority-manifests.py \
  "$gp/VkLayer_novadeck_game_priority.json" "$OUT/usr/share/vulkan/implicit_layer.d"
# Only the two entry points the manifest names may be exported. An exported vk* name is preemptible,
# and a native game that links libvulkan then binds it to the loader's own (packages/novadeck-gpu-
# priority says how that hangs).
for so in "$OUT/usr/lib/$gplib.so:64" "$OUT/usr/lib/$gplib.i686.so:32"; do
  readelf -h "${so%:*}" | grep -q "Class: *ELF${so##*:}\$" \
    || { echo "ERROR: mesa-x86: ${so%:*} is not ELF${so##*:}" >&2; exit 1; }
  exports="$(nm -D --defined-only "${so%:*}" | awk '{print $NF}' | sort | xargs)"
  [ "$exports" = "novadeck_game_priority_GetDeviceProcAddr novadeck_game_priority_GetInstanceProcAddr" ] \
    || { echo "ERROR: mesa-x86: ${so%:*} exports: $exports" >&2; exit 1; }
done

# The GL runtime, both arches, taken whole from `meson install` so symlink chains and the dri/
# hardlinks to libdril_dri.so survive (cp -a keeps both). The overlay lays these over the guest's
# files of the same names; in dri/ and icd.d the assembler keeps only the drivers these SoCs load
# and hides the guest's own entries (hide_guest_drivers in rootfs/lib-assemble-storage.sh).
# Headers, pkg-config files and the static/dev symlinks are left out: nothing builds in the guest.
for arch in x86_64:lib i686:lib32; do
  dest=/tmp/dest-${arch%%:*} libdir=${arch##*:}
  mkdir -p "$OUT/usr/$libdir"
  cp -a "$dest/usr/$libdir"/libGLX_mesa.so.0* "$dest/usr/$libdir"/libEGL_mesa.so.0* \
        "$dest/usr/$libdir"/libgbm.so.1* "$dest/usr/$libdir"/libgallium-*.so \
        "$dest/usr/$libdir"/dri "$dest/usr/$libdir"/gbm "$OUT/usr/$libdir/"
done
install -Dm0644 /tmp/dest-x86_64/usr/share/glvnd/egl_vendor.d/50_mesa.json \
  "$OUT/usr/share/glvnd/egl_vendor.d/50_mesa.json"
install -Dm0644 /tmp/dest-x86_64/usr/share/drirc.d/00-mesa-defaults.conf \
  "$OUT/usr/share/drirc.d/00-mesa-defaults.conf"

# Gate: the GL stack must be able to drive the GPU this whole payload exists for. A libgallium
# without the msm loader entry, or without our chip table, renders through zink again -- which is
# the silent outcome this build replaced, and indistinguishable from success at build time.
for libdir in lib lib32; do
  [ -e "$OUT/usr/$libdir/dri/msm_dri.so" ] \
    || { echo "ERROR: mesa-x86: no $libdir/dri/msm_dri.so (freedreno GL not built?)" >&2; exit 1; }
  gallium="$(ls "$OUT/usr/$libdir"/libgallium-*.so)"
  grep -q -a 'Adreno (TM) 830v1' "$gallium" \
    || { echo "ERROR: mesa-x86: $gallium carries no A830 entry" >&2; exit 1; }
done

# The guest rootfs ships no xcb-keysyms (verified against the 2026-08-11 image), but a Turnip
# built here links it (mesa's x11 WSI). An ICD with an unresolvable NEEDED is dropped SILENTLY
# by pressure-vessel's dlopen inspection, so the dep rides along for both arches.
# assemble-rootfs.sh re-checks the full NEEDED closure against the real guest at image build.
install -Dm0644 /usr/lib/libxcb-keysyms.so.1   "$OUT/usr/lib/libxcb-keysyms.so.1"
install -Dm0644 /usr/lib32/libxcb-keysyms.so.1 "$OUT/usr/lib32/libxcb-keysyms.so.1"

# Gate: container glibc == rootfs glibc (the snapshot pin above), so a symbol-version ceiling
# above the container's own glibc could never load in the guest.
glibc_max="$(ldd --version | sed -n '1s/.* //p')"
for so in $(find "$OUT" -name '*.so*' -type f); do
  ceiling="$(readelf --dyn-syms -W "$so" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -uV | tail -1)"
  if [ "$(printf '%s\n%s\n' "$ceiling" "$glibc_max" | sort -V | tail -1)" != "$glibc_max" ]; then
    echo "ERROR: $so references GLIBC_$ceiling, newer than the rootfs glibc $glibc_max" >&2
    exit 1
  fi
done

