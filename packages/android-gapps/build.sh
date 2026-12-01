#!/usr/bin/env bash
# Fetch and verify the Google Play payloads for the shared Android container: payload.pin (Android
# 11, SDK 30) and payload-sdk34.pin (Android 14).
#
#   packages/android-gapps/build.sh     # host side, no container: downloads + sha256 + unzip
#
# Output is a guest-rootfs overlay tree, staged by rootfs/lib-assemble-storage.sh:
#
#   work/android-gapps/out/system/product/priv-app/{Phonesky,PrebuiltGmsCore}/...
#   work/android-gapps/out/system/system_ext/priv-app/GoogleServicesFramework/...
#   work/android-gapps/out/system/{product,system_ext}/etc/{permissions,sysconfig}/...
#   work/android-gapps/out/system/product/app/SimpleKeyboard/SimpleKeyboard.apk
#   work/android-gapps/out-sdk34/system/...   the same layout, for the SDK-34 guest
#
# SELF-CACHING, the same shape as the other payload packages: .inputs.sha256 records the digest of
# the committed inputs, and a matching marker with every artifact present is a no-op. Downloads are
# kept in work/android-gapps/cache so a changed member list does not re-fetch 200 MB.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PKGDIR="$ROOT/packages/android-gapps"
PIN="$PKGDIR/payload.pin"
PIN34="$PKGDIR/payload-sdk34.pin"
WORKDIR="$ROOT/work/android-gapps"
CACHE="$WORKDIR/cache"
OUT="$WORKDIR/out"
OUT34="$WORKDIR/out-sdk34"
MARKER="$WORKDIR/.inputs.sha256"

pin_field() { sed -n "s/^$2:[[:space:]]*//p" "$1" | head -1; }
pin_list()  { sed -n "s/^$2:[[:space:]]*//p" "$1"; }

MTG11_URL="$(pin_field "$PIN" mtg11_url)";         MTG11_SHA="$(pin_field "$PIN" mtg11_sha256)"
MTG14_URL="$(pin_field "$PIN" mtg14_url)"
PHONESKY="$(pin_field "$PIN" phonesky_member)";    PHONESKY_SHA="$(pin_field "$PIN" phonesky_sha256)"
KBD_URL="$(pin_field "$PIN" keyboard_url)";        KBD_SHA="$(pin_field "$PIN" keyboard_sha256)"
KBD_DEST="$(pin_field "$PIN" keyboard_dest)"
mapfile -t MTG11_MEMBERS < <(pin_list "$PIN" mtg11_member)
ZIP34_URL="$(pin_field "$PIN34" zip_url)"
mapfile -t MEMBERS34 < <(pin_list "$PIN34" member)   # ZIP_PATH SHA256 [DEST]
: "${MTG11_URL:?payload.pin: missing mtg11_url}"; : "${MTG11_SHA:?payload.pin: missing mtg11_sha256}"
: "${MTG14_URL:?payload.pin: missing mtg14_url}"
: "${PHONESKY:?payload.pin: missing phonesky_member}"; : "${PHONESKY_SHA:?payload.pin: missing phonesky_sha256}"
: "${KBD_URL:?payload.pin: missing keyboard_url}"; : "${KBD_SHA:?payload.pin: missing keyboard_sha256}"
: "${KBD_DEST:?payload.pin: missing keyboard_dest}"
[ "${#MTG11_MEMBERS[@]}" -gt 0 ] || { echo "ERROR: payload.pin lists no mtg11_member" >&2; exit 1; }
: "${ZIP34_URL:?payload-sdk34.pin: missing zip_url}"
[ "${#MEMBERS34[@]}" -gt 0 ] || { echo "ERROR: payload-sdk34.pin lists no member" >&2; exit 1; }

HASH="$(cat "$PKGDIR/build.sh" "$PIN" "$PIN34" | sha256sum | cut -d' ' -f1)"
ARTIFACTS=("${MTG11_MEMBERS[@]/#/$OUT/}" "$OUT/$PHONESKY" "$OUT/$KBD_DEST" "$OUT34/$KBD_DEST")
for row in "${MEMBERS34[@]}"; do
  read -r m sha dest <<<"$row"
  [[ -n "$m" && "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: payload-sdk34.pin: bad member row: $row" >&2; exit 1; }
  ARTIFACTS+=("$OUT34/${dest:-$m}")
done

all_present() {
  local f
  for f in "${ARTIFACTS[@]}"; do [ -s "$f" ] || return 1; done
}

if [ "$(cat "$MARKER" 2>/dev/null)" = "$HASH" ] && all_present; then
  echo "[novadeck] android-gapps: cached (inputs unchanged)" >&2
  exit 0
fi

# fetch URL SHA256 DEST: download once into the cache, verify every time.
fetch() {
  local url="$1" sha="$2" dest="$3"
  if [ -s "$dest" ] && echo "$sha  $dest" | sha256sum -c --quiet - 2>/dev/null; then
    return 0
  fi
  rm -f "$dest" "$dest.part"
  echo "[novadeck] android-gapps: fetching ${url##*/}" >&2
  curl -fL --retry 3 -o "$dest.part" "$url"
  echo "$sha  $dest.part" | sha256sum -c --quiet - \
    || { echo "ERROR: android-gapps: sha256 mismatch for ${url##*/}" >&2; rm -f "$dest.part"; exit 1; }
  mv "$dest.part" "$dest"
}

rm -rf "$OUT" "$OUT34" "$MARKER"
mkdir -p "$CACHE" "$OUT" "$OUT34"

fetch "$MTG11_URL" "$MTG11_SHA" "$CACHE/mtg11.zip"
for m in "${MTG11_MEMBERS[@]}"; do
  mkdir -p "$OUT/$(dirname "$m")"
  unzip -p "$CACHE/mtg11.zip" "$m" >"$OUT/$m"
  [ -s "$OUT/$m" ] || { echo "ERROR: android-gapps: $m is not in the MindTheGapps 11 zip" >&2; exit 1; }
done

# Members of a remote zip by HTTP range: zipfile seeks to the central directory and reads just the
# members asked for, so the 430 MB MindTheGapps 14 zip is never downloaded whole. Each lands in
# CACHE/<zip name>/<member> and is verified by its own sha256 there, every run.
#   range_members URL "MEMBER SHA256" ...
range_members() {
  local url="$1" dir="$CACHE/${1##*/}" want=() row m sha
  shift
  for row; do
    read -r m sha _ <<<"$row"
    [ -s "$dir/$m" ] && echo "$sha  $dir/$m" | sha256sum -c --quiet - 2>/dev/null || want+=("$m")
  done
  if [ "${#want[@]}" -gt 0 ]; then
    echo "[novadeck] android-gapps: reading ${#want[@]} member(s) out of ${url##*/} (HTTP range)" >&2
    python3 - "$url" "$dir" "${want[@]}" <<'PY'
import io, os, sys, urllib.request, zipfile
url, out, members = sys.argv[1], sys.argv[2], sys.argv[3:]

class Remote(io.RawIOBase):
    def __init__(self, u):
        r = urllib.request.urlopen(urllib.request.Request(u, method="HEAD"))
        self.url, self.size, self.pos = r.geturl(), int(r.headers["Content-Length"]), 0
    def seekable(self): return True
    def readable(self): return True
    def tell(self): return self.pos
    def seek(self, off, whence=0):
        self.pos = off if whence == 0 else self.pos + off if whence == 1 else self.size + off
        return self.pos
    def readinto(self, b):
        if self.pos >= self.size:
            return 0
        end = min(self.size, self.pos + len(b)) - 1
        req = urllib.request.Request(self.url, headers={"Range": f"bytes={self.pos}-{end}"})
        d = urllib.request.urlopen(req).read()
        b[:len(d)] = d
        self.pos += len(d)
        return len(d)

z = zipfile.ZipFile(io.BufferedReader(Remote(url), buffer_size=1 << 20))
for m in members:
    p = os.path.join(out, m)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p + ".part", "wb") as f:
        f.write(z.read(m))
    os.replace(p + ".part", p)
PY
  fi
  for row; do
    read -r m sha _ <<<"$row"
    echo "$sha  $dir/$m" | sha256sum -c --quiet - \
      || { echo "ERROR: android-gapps: sha256 mismatch for $m out of ${url##*/}" >&2; rm -f "$dir/$m"; exit 1; }
  done
}

# The Play Store for the SDK-30 set comes out of the MindTheGapps 14 zip too (see payload.pin).
range_members "$MTG14_URL" "$PHONESKY $PHONESKY_SHA"
install -Dm0644 "$CACHE/${MTG14_URL##*/}/$PHONESKY" "$OUT/$PHONESKY"

fetch "$KBD_URL" "$KBD_SHA" "$CACHE/keyboard.apk"
install -Dm0644 "$CACHE/keyboard.apk" "$OUT/$KBD_DEST"

# The SDK-34 set: every member out of payload-sdk34.pin's zip, each to its DEST.
range_members "$ZIP34_URL" "${MEMBERS34[@]}"
for row in "${MEMBERS34[@]}"; do
  read -r m sha dest <<<"$row"
  install -Dm0644 "$CACHE/${ZIP34_URL##*/}/$m" "$OUT34/${dest:-$m}"
done
install -Dm0644 "$CACHE/keyboard.apk" "$OUT34/$KBD_DEST"

all_present || { echo "ERROR: android-gapps: payload incomplete after fetch" >&2; exit 1; }
printf '%s\n' "$HASH" >"$MARKER"
echo "[novadeck] android-gapps: ready -> $OUT ($(du -sh "$OUT" | cut -f1)), $OUT34 ($(du -sh "$OUT34" | cut -f1))" >&2
