# rootfs/overlay — the unified rootfs overlay payload

Every SoC-agnostic file that novadeck lays over the base rootfs lives here, in **one tree that
mirrors the target filesystem exactly**. `rootfs/assemble-rootfs.sh` injects it with a single
`cp -a rootfs/overlay/. "$stage/"` (the `overlay-payload` stage). The tree carries final paths, executable
bits (tracked in git), and the systemd presets + `*.target.wants` symlinks that enable each
service — so the assembler generates and `chmod`s nothing. Ownership is normalized to `root:root`
afterwards (the `overlay-ownership` stage).

This directory replaces the former per-subsystem trees (`session/ hw-support/ audio/ fex/usr
steam/usr devices/inputplumber`), which each mirrored `/` separately. There are **no path
collisions** between the merged layers; every file lands at a unique target path.

## Layers (what each backing does, and why)

**Input — `etc/inputplumber/`** (SteamOS layer, part of every build)
InputPlumber's device/profile config: the union of every supported board's config. InputPlumber
matches by hardware, so non-matching configs are inert. It overrides the package's
`/usr/share/inputplumber` defaults ONLY via the `.d` dirs it scans under `/etc` — composite
configs in `devices.d/` and capability maps in `capability_maps.d/`. Do **not** rename them to the
un-suffixed `devices`/`capability_maps` (those apply only under `/usr/share`) or the configs load
from nowhere and no composite device is built. Enabled by a shipped
`usr/lib/systemd/system-preset/60-novadeck.preset` (60 < the stock 99 "disable *") plus a
`multi-user.target.wants/inputplumber.service` symlink.

**Session (layer B) — gamescope-session plumbing**
The boot-to-compositor path: launcher `/usr/bin/novadeck-session` + its `/etc/novadeck/session.conf`,
SDDM autologin wiring, PAM drop-ins, and `default.target -> graphical.target`. The device boots
through SDDM autologin the SteamOS way, giving a REAL active `seat0` logind session (so stock polkit
authorizes Wi-Fi/timezone). `seatd.service` stays enabled — the launcher opens the DRM seat via the
persistent root seatd; SDDM only wraps it in a login session. See `docs/archive/bringup-phase2.md` step 2.
That stack is also what makes `etc/security/limits.d/15-proton-nice.conf` work: `system-login`
carries `pam_limits.so`, which is the only thing that reads a limits drop-in, and the drop-in is the
only thing that lets Proton's per-thread `setpriority()` calls succeed instead of failing `EACCES`.

**HW-support (layer C) — Qualcomm backings for Deck-UI affordances**
The stand-ins for AMD's `jupiter-hw-support`: `novadeck-rest` (userspace "rest mode"/fake-suspend),
the suspend engine (a `systemd-suspend.service` drop-in redirects logind `Suspend()` into
`novadeck-suspend`; `novadeck-powerbuttond` forwards the power key to Steam), Bluetooth, and
`systemd-timesyncd`. All enabled via shipped presets + `*.target.wants` symlinks. No Wi-Fi resume
hook ships (NM re-associates unaided). See `docs/archive/bringup-phase2.md` step 3.

**Audio (layer C) — ALSA UCM2 machine profiles**
`usr/share/alsa/ucm2/Qualcomm/sm8{250,550,650}/<CARD>/` profiles, card-name-matched via relative
symlinks under `conf.d/sm8{250,550,650}/` (preserved by `cp -a`). They `Include` codec snippets that
the base `alsa-ucm-conf` package must provide (SM8550 uses wcd938x, SM8650 wcd939x, SM8250 wcd938x
plus wsa881x or AW88166 for speakers). One snippet is NOT in that package and ships here instead:
`ucm2/codecs/wsa881x/init.conf`, without which the two wsa881x amps expose no stereo `Speakers
Volume` control for the SM8250 profiles to bind to. The SM8250 boards also route through the legacy
q6asm/ADM path rather than AudioReach, and the AYN Thor Lite additionally needs
`usr/share/wireplumber/wireplumber.conf.d/51-ayn-thor-lite.conf` to pin its PCMs to S16LE — the ADM
COPP is a bit-exact passthrough and UCM has no key for the sample format.

DisplayPort audio on SM8250 is its own UCM verb, `ucm2/Qualcomm/sm8250/DisplayPort.conf`, never a
device in HiFi: with no display attached the ADSP refuses the DP port, and one PCM that cannot open
makes PipeWire reject the whole verb it sits in. The Retroid profile enables it; the Pocket Max
profile has it commented out, because probing it undocked delays sound by ~16 s at every boot. The
Pocket Max's `52-pocket-max-dp.conf` (S16LE, fixed periods, no mmap on `hw:PocketMax,3`) is dormant
until that verb returns.

**FEX (layer) — x86 emulation runtime config**
`usr/share/fex-emu/Config.json` + the Proton FEX profiles + `usr/lib/novadeck/game-launch`. The
binaries come from pacman; this tree is config only. Two independent x86 paths: Windows games use
Proton's own bundled WoW64 FEX (no system FEX/rootfs); native x86 Linux ELFs use the `fex-emu`
package + guest rootfs (auto-registered with binfmt_misc). See `docs/FEX_README.md`.

**Steam shell (layer D) — native arm64 Steam plumbing**
`usr/bin/novadeck-steam` (the session launcher target), the OOBE update-check stubs
(`steamos-update`, `steamos-mandatory-update`, `jupiter-biosupdate`,
`jupiter-initial-firmware-update` — SteamUI shells to these past the Wi-Fi/timezone screens), and
`50-novadeck-timezone.rules` (the one polkit grant stock polkit still prompts for). The Steam client
SEED itself is build machinery, not rootfs content — it lives in `build/steam-seed/` and is pre-seeded
into `/home` at image build time (`image/make-sdcard.sh`). See `docs/archive/bringup-phase3.md`.

`usr/bin/steamvr` is the same shape one layer out: Valve's **Lepton** compat tool (Android titles,
Steam app 3029110) asks `steamvr logpath` where to write, and with no answer its log path collapses
to `/lepton-.log` on a read-only root and every diagnostic it has — including the automatic logcat
dump on an early exit — is silently discarded. The stub answers `logpath` and fails every other
verb, because this image has no VR runtime and must not claim one. Lepton's actual runtime is
`podman`, which ships from the pinned snapshot (`PKGS` in `rootfs/customize-base.sh`); see issue #58.

`usr/bin/novadeck-android` is the shared Android container that the Google Play Store and every app
installed from it run in. Play does not fit Lepton's per-title launches, because everything it installs
lives in one `/data`. So one persistent Lepton container runs as the user unit
`usr/lib/systemd/user/novadeck-android.service`. The Play Store and each installed app are Steam
shortcuts (`novadeck-android store` / `run <package>`) that start an activity inside it.
`novadeck-android-setup.service` adds the Play Store shortcut at login. `usr/bin/novadeck-steam-url`
hands `steam://` URLs to the running client (there is no `steamos-add-to-steam` here), and
`usr/lib/novadeck/apk-info` reads an APK's package, label, launcher activity and icon without Android
tools. The Play payload itself is not overlay content: `rootfs/lib-assemble-storage.sh` stages it to
`/usr/share/novadeck-android` from `packages/android-gapps`. The framework fix (the SystemServer
services Lepton strips, which the touch keyboard and Play apps need) cannot be staged: it is an edit
of the exact Lepton image Steam installed. So `novadeck-android` builds it inside the running guest
the first time it meets an image, with tools from `packages/lepton-framework` staged to
`/usr/lib/novadeck/android-framework`, and keeps it in `~/.local/share/novadeck-android/framework/`.
Everything it adds rides in only through that one container, so Valve's own Android titles are untouched.

**System hygiene — identity, memory, and the `/var` shape**
Four files that are not a subsystem but are load-bearing for the immutable A/B model, because on
this image `/etc/passwd` and `/var` are *build products* rather than device state:

- `usr/lib/sysusers.d/01-novadeck-enforce-ids.conf` — pins every system UID/GID that
  `systemd-sysusers` would otherwise allocate by counting down from 999. Adding one package with a
  sysusers entry shifts every id below it, and the RAUC post-install hook copies `/var` wholesale
  across an update, so drifting ids reassign the ownership of persisted state. **This file is also
  read by `rootfs/customize-base.sh`**, which stages it into the target root *before* the pacman
  transaction — the pin only works if it is there when the sysusers hook runs. Its sha is in the
  base reuse key, and `rootfs/guard-rootfs.sh` assertion 8 checks the built tree against it. There
  is no end-of-line comment syntax in sysusers.d; a trailing `#` silently rejects the line.
- `usr/lib/tmpfiles.d/novadeck-var.conf` — declares the `/var` hierarchy in the ROOT. A fresh flash
  gets `/var` from the build; an *updated* slot gets the previous version's `/var`, so a directory a
  new version needs has to be asserted at boot or it will not exist. New `/var` paths go here.
- `usr/lib/systemd/system/earlyoom.service.d/novadeck.conf` — OOM policy: absolute thresholds
  (RAM spans 8–16 GB across supported SKUs, so percentages mean different headroom per unit),
  reports off (the default is one journal line per second, onto an SD card), and the session spine
  protected. Enabled by `60-novadeck-earlyoom.preset` + a `multi-user.target.wants` symlink.
- `usr/lib/systemd/system-preset/60-novadeck-fstrim.preset` + `etc/systemd/system/timers.target.wants/fstrim.timer`
  — the weekly trim of every mounted filesystem that supports it. Without it `/home` (ext4, no
  `discard` mount option) is never trimmed, and the card or UFS slows down as Steam installs and
  removes games. The btrfs root slots discard on their own. It runs from the same root slot on an
  SD card and on an internal install.
- `usr/lib/systemd/system-preset/60-novadeck-coredumpd.preset` + `etc/systemd/system/sysinit.target.wants/systemd-coredumpd.service`
  — crash handling through systemd 262's `systemd-coredumpd`. systemd's own preset covers a fresh
  install; the symlink covers a device that updates. Dump sizes stay bounded by
  `etc/systemd/coredump.conf.d/10-novadeck-coredump-limit.conf`.
- `usr/lib/systemd/zram-generator.conf` — the image's only swap device, `ram/2` compressed in RAM.
  **Coupled to the kernel:** it needs `CONFIG_ZRAM` + the zstd backend, which `kernel/build.sh`
  asserts, because without them there is no `zram0`, no swap, and no error.

**Game-time quiet — keeping background work off a game's CPUs**
- `usr/lib/novadeck/cpu-affinity.conf` + `usr/lib/systemd/system-generators/novadeck-cpu-affinity`
  — `CPUAffinity` by CLASS, resolved per device at every boot from `cpu_capacity`, so a new SoC
  layout needs no edit. `interactive` (the services a game talks to: InputPlumber, Decky's
  `plugin_loader`, `novadeck-steamos-manager`, `novadeck-powerbuttond`) = every CPU outside the
  prime cluster; `background` (`novadeck-powerd`, `-vpower`, `-pairingd`, `-decky-watchdog`,
  `-power-led`) = the little cluster. Today: SM8250 0-6 / 0-3, SM8550 0-6 / 0-2, SM8650 0-6 / 0-1.
  Both always contain cpu0, the one CPU the suspend engine never offlines; uniform cores get no
  drop-in at all. The generator writes `/run/systemd/generator/<unit>.d/50-novadeck-cpus.conf`
  (`systemctl cat <unit>` shows it). Affinity is inherited by a service's whole process tree,
  which is why Decky is not `background`: its plugins start installs and downloads.
  `tests/test-cpu-affinity.sh` drives it against fabricated topologies.
- `etc/systemd/system/{shadow,archlinux-keyring-wkd-sync,man-db}.timer -> /dev/null` — Arch
  maintenance timers with nothing to do on an image OS (users and groups are pinned at build time,
  release images carry no pacman keyring, man-db is not installed), which can otherwise fire in
  the middle of a game. `man-db.timer` is masked ahead of time, in case a dependency pulls man-db in.
