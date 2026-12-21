#!/bin/bash
# Use the isolated NAS engine and prebuilt testbed images. Never touch the resident desktop.
set -euo pipefail
cd "$(dirname "$0")/../../.."
docker_test() { bash "$HOME/scripts/nas-docker.sh" "$@"; }
volume=${MOUTHTYPE_SPEECH_VOLUME:-mouthtype-omarchy-testbed_testbed-data}
docker_test volume inspect "$volume" >/dev/null
tmp=$(mktemp -d)
container=
cleanup() {
  if [[ -n "$container" ]]; then docker_test rm -f "$container" >/dev/null; fi
  rm -f "$tmp/transcript" "$tmp/result"
  rmdir "$tmp"
}
trap cleanup EXIT
run_check() {
  container=$(docker_test create --init --network none "$@")
  local files=(tools/linux-desktop tools/linux-qt tools/linux-engine-proof tools/omarchy-plugin)
  if [[ -f "$tmp/transcript" ]]; then files+=(-C "$tmp" transcript); fi
  tar --no-xattrs --no-mac-metadata --exclude='__pycache__' -cf - "${files[@]}" | docker_test cp - "$container:/tmp"
  if [[ -f "$tmp/transcript" ]]; then
    tar --no-xattrs --no-mac-metadata -cf - -C "tools/linux-desktop/testbed/$desktop" acceptance.sh | docker_test cp - "$container:/opt/testbed"
  fi
  docker_test start -a "$container" > "$tmp/result"
  [[ $(docker_test inspect --format '{{.State.ExitCode}}' "$container") == 0 ]]
  if [[ -f "$tmp/transcript" ]]; then
    docker_test cp "$container:$evidence/$desktop-portal.json" "$tmp/result"
  fi
  docker_test rm "$container" >/dev/null
  container=
}

testbed=/tmp/tools/linux-desktop/testbed
run_check --mount "type=volume,source=$volume,target=/var/lib/testbed,readonly" \
  --entrypoint timeout mouthtype/omarchy-testbed:local 240 dbus-run-session -- bash "$testbed/recognize.sh"
mv "$tmp/result" "$tmp/transcript"
chmod 644 "$tmp/transcript"
echo 'Captured and transcribed sample.wav'
for desktop in kde gnome; do
  echo "Checking $desktop"
  if [[ $desktop == gnome ]]; then
    evidence=/home/tester/evidence
    args=(--entrypoint timeout "${GNOME_IMAGE:-ld-a1b-gnome:test}" 300 /opt/testbed/entrypoint.sh)
  else
    evidence=/var/lib/testbed
    args=(--entrypoint timeout "${KDE_IMAGE:-ld-a3-kde:test}" 300 /opt/testbed/acceptance.sh)
  fi
  run_check -e MOUTHTYPE_ACCEPTANCE_TRANSCRIPT_FILE=/tmp/transcript \
    -e MOUTHTYPE_ACCEPTANCE=/tmp/tools/linux-desktop/acceptance.py "${args[@]}"
  jq -e '.passed == true and .recognized_transcript_delivered == true' "$tmp/result" >/dev/null
  echo "$desktop verified recognized text in GTK"
done
