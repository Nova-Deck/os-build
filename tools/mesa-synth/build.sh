#!/usr/bin/env bash
# Cross-build tools/mesa-synth/mesasynth for aarch64 in the novadeck-build container.
#
#   tools/mesa-synth/build.sh        -> work/mesa-synth/mesasynth
#
# Same arrangement as tools/hdr-test: the container has the aarch64 cross gcc but no Vulkan, EGL
# or GLES headers, so they come from the Mesa source tree an overlay build leaves under work/.
# libvulkan, libEGL and libGLESv2 are dlopen()ed, so nothing beyond libc/libm is linked.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# MESA_INCLUDE=<repo-relative dir> overrides, e.g. while `make overlay` has the tree torn down.
HDRS=${MESA_INCLUDE:-$(cd "$ROOT" && ls -d work/overlay-build/aarch64/mesa/src/mesa-*/include 2>/dev/null | sort -V | tail -1 || true)}
[ -n "$HDRS" ] && [ -f "$ROOT/$HDRS/vulkan/vulkan_core.h" ] || {
    echo "build.sh: no Mesa headers under work/overlay-build -- run make overlay first" >&2
    exit 1
}
mkdir -p "$ROOT/work/mesa-synth"
docker run --rm -v "$ROOT:/src" -w /src novadeck-build -c \
    "aarch64-linux-gnu-gcc -O2 -std=gnu11 -Wall -Wextra -Werror -Wno-missing-field-initializers \
        -I '$HDRS' -o work/mesa-synth/mesasynth tools/mesa-synth/*.c -ldl -lm -pthread"
cp "$ROOT"/tools/mesa-synth/{run,pin-gpu,freeze-session,gpu-busy,mode-env}.sh "$ROOT/work/mesa-synth/"
echo "built work/mesa-synth/mesasynth (headers: $HDRS)"
