#!/bin/bash
# Renders the README and website pictures from this checkout: the real views over made-up sample data in temporary stores, framed
# as Mac windows, light and dark. Nothing is read from your own settings, history or clipboard, and no window goes on screen.
# The full set lands in .build/previews/screenshots; the Home pair also replaces the one in docs/assets.
# Usage: scripts/render-screenshots.sh <version>, for example scripts/render-screenshots.sh 1.2.0
set -euo pipefail

version="${1:-}"
case "$version" in
[0-9]*) ;;
*)
  echo "usage: scripts/render-screenshots.sh <version>, the number shown under the sidebar, for example 1.2.0" >&2
  exit 2
  ;;
esac

cd "$(dirname "$0")/.."
command -v oxipng >/dev/null || { echo "render-screenshots: oxipng is needed to compress the pictures (brew install oxipng)" >&2; exit 1; }
out="$PWD/.build/previews/screenshots"
mkdir -p "$out"

MOUTHTYPE_SCREENSHOTS="$out" MOUTHTYPE_SCREENSHOTS_VERSION="$version" scripts/swift-test.sh --filter ScreenshotRenderTests

names=(home stats dictionary transforms style appearance settings setup-speed)
files=()
for name in "${names[@]}"; do
  for theme in light dark; do
    file="$out/$name-$theme.png"
    [ -f "$file" ] || { echo "render-screenshots: $file was not rendered" >&2; exit 1; }
    files+=("$file")
  done
done
oxipng --quiet -o 4 --strip safe "${files[@]}"
cp "$out/home-light.png" docs/assets/mouthtype-home-light.png
cp "$out/home-dark.png" docs/assets/mouthtype-home-dark.png
wc -c "${files[@]}"
