#!/bin/bash
# Renders the README and website pictures from this checkout: the real views over made-up sample data in temporary stores, framed
# as Mac windows, light and dark. Nothing is read from your own settings, history or clipboard, and no window goes on screen.
# The full set lands in .build/previews/screenshots; the Home pair also replaces the one in docs/assets, and the website's Home
# pictures in website/public/assets are rewritten.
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
for tool in oxipng cwebp; do
  command -v "$tool" >/dev/null || { echo "render-screenshots: $tool is needed (brew install oxipng webp)" >&2; exit 1; }
done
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
for theme in light dark; do
  [ -f "$out/home-phone-$theme.png" ] || { echo "render-screenshots: $out/home-phone-$theme.png was not rendered" >&2; exit 1; }
  files+=("$out/home-phone-$theme.png")
done
oxipng --quiet -o 4 --strip safe "${files[@]}"
cp "$out/home-light.png" docs/assets/mouthtype-home-light.png
cp "$out/home-dark.png" docs/assets/mouthtype-home-dark.png
# The website is light only. The window at 1x and 2x, the narrow picture for phones at 2x, and a 1x PNG for browsers without WebP.
site=website/public/assets
cwebp -quiet -q 88 -m 6 -sharp_yuv "$out/home-light.png" -o "$site/home-window-2860.webp"
cwebp -quiet -q 90 -m 6 -sharp_yuv -resize 1430 0 "$out/home-light.png" -o "$site/home-window-1430.webp"
cwebp -quiet -q 90 -m 6 -sharp_yuv "$out/home-phone-light.png" -o "$site/home-phone.webp"
sips --resampleWidth 1430 "$out/home-light.png" --out "$site/home-window.png" >/dev/null
oxipng --quiet -o 4 --strip safe "$site/home-window.png"
wc -c "${files[@]}" "$site"/home-window* "$site"/home-phone.webp
