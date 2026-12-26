#!/bin/bash
set -euo pipefail
website_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$website_dir/.." && pwd)"
render_dir="$(mktemp -d "${TMPDIR:-/tmp}/mouthtype-assets.XXXXXX")"
trap 'rm -f "$render_dir/render-pills"; rmdir "$render_dir"' EXIT
swiftc -parse-as-library -O \
  "$repo_dir/Sources/MouthtypeMac/OffPool.swift" \
  "$repo_dir/Sources/MouthtypeMac/Audio/LevelMeter.swift" \
  "$repo_dir/Sources/MouthtypeMac/Typography/Typography.swift" \
  "$repo_dir/Sources/MouthtypeMac/Typography/FontRegistry.swift" \
  "$repo_dir/Sources/MouthtypeMac/Typography/TextFontOverrides.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/BarModel.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/BitmapFont.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/ClassicPillLayout.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/ClassicPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/GlassPillPolicy.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/GlassPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/HiFiPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/MatrixPillLayout.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/MatrixPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/MinimalPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/NotchPillLayout.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/NotchPillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillLayout.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillMessage.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillMotion.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillPauseButton.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillPlacement.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillSkin.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/PillTimeline.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/SquirclePalette.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/SquirclePillView.swift" \
  "$repo_dir/Sources/MouthtypeMac/Pill/WarningMark.swift" \
  "$repo_dir/Sources/MouthtypeMac/Card/HiFiCardAssets.swift" \
  "$repo_dir/Sources/MouthtypeMac/Card/CardLayout.swift" \
  "$website_dir/scripts/render-pill-assets.swift" \
  -o "$render_dir/render-pills"
"$render_dir/render-pills" "$repo_dir" "$website_dir/public/assets"
