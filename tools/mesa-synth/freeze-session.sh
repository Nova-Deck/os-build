#!/bin/sh
# freeze-session.sh <command...>: run a command with the deck's login scope frozen (gamescope, Steam,
# its CEF helpers, any game), then thaw it, also on failure, Ctrl-C or a dropped SSH. The same cgroup
# novadeck-suspend freezes for its fake suspend. mesasynth uses the render node, so it needs none of
# them; freezing them takes Steam's screensaver and UI work out of the timings.
set -eu
CGS=$(ls -d /sys/fs/cgroup/user.slice/user-1000.slice/session-*.scope 2>/dev/null)
[ -n "$CGS" ] || { echo "freeze-session: no session scope" >&2; exit 2; }
thaw() { for cg in $CGS; do echo 0 > "$cg/cgroup.freeze"; done; echo "freeze-session: thawed"; }
trap thaw EXIT INT TERM HUP
for cg in $CGS; do echo 1 > "$cg/cgroup.freeze"; done
sleep 2
for cg in $CGS; do echo "freeze-session: $(basename "$cg") frozen=$(grep frozen "$cg/cgroup.events")"; done
"$@"
