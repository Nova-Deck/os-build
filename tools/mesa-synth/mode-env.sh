#!/bin/sh
# mode-env.sh %command%: a Steam launch-option wrapper. Exports the KEY=VALUE lines of
# /tmp/mesasynth-mode.env (if any) and runs the game, so an A/B can switch the driver environment
# from SSH between launches without touching Steam's launch options. Set once as the game's launch
# options:  /tmp/mode-env.sh %command%
if [ -r /tmp/mesasynth-mode.env ]; then
    set -a
    . /tmp/mesasynth-mode.env
    set +a
fi
exec "$@"
