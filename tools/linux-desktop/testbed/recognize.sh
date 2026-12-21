#!/bin/bash
# Run only inside the disposable speech testbed images.
set -euo pipefail
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d)
here=$(cd "$(dirname "$0")" && pwd)
if [[ ${1:-} == --capture ]]; then
  export XDG_CONFIG_HOME="$XDG_RUNTIME_DIR/config"
  mkdir -p "$XDG_CONFIG_HOME/pipewire/pipewire.conf.d"
  cp "$here/pipewire-virtual-mic.conf" "$XDG_CONFIG_HOME/pipewire/pipewire.conf.d/10-virtual-mic.conf"
fi
pipewire >&2 &
audio=$!
wireplumber >&2 &
policy=$!
trap 'kill "$policy" "$audio" 2>/dev/null || true' EXIT
for _ in {1..60}; do
  if pw-dump 2>/dev/null | python3 -c '
import json, sys
nodes = {node.get("info", {}).get("props", {}).get("node.name") for node in json.load(sys.stdin)}
sys.exit(not {"mouthtype_virtual_mic", "mouthtype_mic_input"} <= nodes)' 2>/dev/null; then
    python3 "$here/recognize.py" "$@"
    exit
  fi
  sleep .2
done
echo 'Virtual microphone unavailable' >&2
exit 1
