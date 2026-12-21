#!/bin/bash
# Run disposable containers on the NAS test engine. Never touch the resident desktop.
set -euo pipefail
cd "$(dirname "$0")/../../.."
docker_test() { bash "$HOME/scripts/nas-docker.sh" "$@"; }
volume=${MOUTHTYPE_SPEECH_VOLUME:-mouthtype-omarchy-testbed_testbed-data}
docker_test volume inspect "$volume" >/dev/null
tmp=$(mktemp -d)
container=
cleanup() {
  if [[ -n "$container" ]]; then docker_test rm -f "$container" >/dev/null; fi
  rm -f "$tmp"/{gnome,kde}/{transcript,result,capture.wav}
  rmdir "$tmp"/{gnome,kde} "$tmp"
}
trap cleanup EXIT
mkdir "$tmp"/{gnome,kde}
testbed=/tmp/tools/linux-desktop/testbed
run_check() {
  local phase=$1
  shift
  container=$(docker_test create --init --network none "$@")
  local files=(tools/linux-desktop tools/linux-qt tools/linux-engine-proof tools/omarchy-plugin)
  case $phase in
    recognize) files+=(-C "$work" capture.wav) ;;
    deliver) files+=(-C "$work" transcript) ;;
  esac
  tar --no-xattrs --no-mac-metadata --exclude='__pycache__' -cf - "${files[@]}" | docker_test cp - "$container:/tmp"
  if [[ $phase == deliver ]]; then
    tar --no-xattrs --no-mac-metadata -cf - -C "tools/linux-desktop/testbed/$desktop" acceptance.sh | docker_test cp - "$container:/opt/testbed"
  fi
  docker_test start -a "$container" > "$work/result"
  [[ $(docker_test inspect --format '{{.State.ExitCode}}' "$container") == 0 ]]
  case $phase in
    capture) docker_test cp "$container:/tmp/capture.wav" "$work/capture.wav"; chmod 644 "$work/capture.wav" ;;
    recognize) mv "$work/result" "$work/transcript"; chmod 644 "$work/transcript" ;;
    deliver) docker_test cp "$container:$evidence/$desktop-portal.json" "$work/result" ;;
  esac
  docker_test rm "$container" >/dev/null
  container=
}

for desktop in gnome kde; do
  work=$tmp/$desktop
  if [[ $desktop == gnome ]]; then
    image=${GNOME_IMAGE:-ld-a1b-gnome:test}
    user=tester
    evidence=/home/tester/evidence
    entry=/opt/testbed/entrypoint.sh
  else
    image=${KDE_IMAGE:-ld-a3-kde:test}
    user=mouthtype
    evidence=/var/lib/testbed
    entry=/opt/testbed/acceptance.sh
  fi
  echo "Capturing sample.wav on $desktop"
  run_check capture --user "$user" --entrypoint timeout "$image" 45 \
    dbus-run-session -- bash "$testbed/recognize.sh" --capture /tmp/capture.wav
  echo "Transcribing $desktop recording"
  run_check recognize --mount "type=volume,source=$volume,target=/var/lib/testbed,readonly" \
    --entrypoint timeout mouthtype/omarchy-testbed:local 240 python3 "$testbed/recognize.py" --transcribe /tmp/capture.wav
  run_check deliver -e MOUTHTYPE_ACCEPTANCE_TRANSCRIPT_FILE=/tmp/transcript \
    -e MOUTHTYPE_ACCEPTANCE=/tmp/tools/linux-desktop/acceptance.py --entrypoint timeout "$image" 300 "$entry"
  jq -e '.passed == true and .recognized_transcript_delivered == true' "$work/result" >/dev/null
  echo "$desktop verified recognized text in GTK"
done
