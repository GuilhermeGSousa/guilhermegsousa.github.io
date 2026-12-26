#!/usr/bin/env bash
# Builds a Concerto game for the web and puts it on the site.
#
#   scripts/publish-game.sh <game-dir> [slug]
#
# The build goes to games/<slug>/play/, and _games/<slug>.md is created from a
# template if it doesn't exist yet. Edit that file to describe the game, add a
# thumbnail at games/<slug>/thumbnail.png, then commit and push.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 <game-dir> [slug]" >&2
  exit 1
fi

game_dir=$(cd "$1" && pwd)
slug=${2:-$(basename "$game_dir")}
site_dir=$(cd "$(dirname "$0")/.." && pwd)
dist="$site_dir/games/$slug/play"
page="$site_dir/_games/$slug.md"

if [[ ! "$slug" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo "error: slug '$slug' must be lowercase letters, digits and dashes" >&2
  exit 1
fi

if [[ ! -f "$game_dir/index.html" || ! -f "$game_dir/Trunk.toml" ]]; then
  echo "error: $game_dir has no index.html and Trunk.toml, so it can't build for the web" >&2
  exit 1
fi

echo "Building $game_dir into games/$slug/play/ ..."
# --public-url ./ makes every asset path relative, so the build works from a subfolder.
cargo concerto build "$game_dir" --cook --release \
  --target wasm32-unknown-unknown --public-url ./ --dist "$dist"

# GitHub rejects files over 100 MB, and Pages sites should stay under 1 GB.
too_big=$(find "$dist" -type f -size +95M)
if [[ -n "$too_big" ]]; then
  echo
  echo "warning: these files are near or over GitHub's 100 MB limit and won't push:" >&2
  echo "$too_big" >&2
fi

size=$(du -sh "$dist" | cut -f1)
site_size=$(du -sh --exclude=.git "$site_dir" | cut -f1)

if [[ ! -f "$page" ]]; then
  title=$(basename "$game_dir" | tr '-' ' ' | sed 's/\b\(.\)/\u\1/g')
  cat > "$page" <<EOF
---
title: $title
description: One sentence about the game.
date: $(date +%Y-%m-%d)
thumbnail: /games/$slug/thumbnail.png
download_size: ${size}B
# source: https://github.com/GuilhermeGSousa/$slug
# post: /blog/2026/some-post/
---

## Controls

- <kbd>W</kbd> <kbd>A</kbd> <kbd>S</kbd> <kbd>D</kbd> to move
EOF
  echo
  echo "Created _games/$slug.md. Fill in the description and controls."
else
  echo
  echo "_games/$slug.md already exists; update download_size to ${size}B if it changed."
fi

echo
echo "Build size: $size. Whole site: $site_size (GitHub Pages limit: 1 GB)."
echo "Preview with: bundle exec jekyll serve, then open http://127.0.0.1:4000/games/$slug/"
