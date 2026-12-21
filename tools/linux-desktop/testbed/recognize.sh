#!/bin/bash
# Run only inside the disposable Omarchy testbed image.
set -euo pipefail
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d)
pipewire >&2 &
audio=$!
wireplumber >&2 &
policy=$!
trap 'kill "$policy" "$audio" 2>/dev/null || true' EXIT
for _ in {1..60}; do
  if pw-dump 2>/dev/null | jq -e 'any(.[]; .info.props["node.name"] == "mouthtype_virtual_mic")' >/dev/null; then
    exec_python=$(dirname "$0")/recognize.py
    python3 "$exec_python"
    exit
  fi
  sleep .2
done
echo 'Virtual microphone unavailable' >&2
exit 1
