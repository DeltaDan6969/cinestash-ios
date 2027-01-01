#!/bin/sh
# Builds the .ipk for LG TVs. Needs Node and LG's tool: npm i -g @webos-tools/cli
set -e
cd "$(dirname "$0")"
OUT="${1:-dist}"
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/app" "$OUT"
cp -R appinfo.json index.html icon.png largeIcon.png splash.png css js img "$STAGE/app/"
# A built-in TMDB key, kept out of git: TMDB_KEY=... ./package.sh
if [ -n "$TMDB_KEY" ]; then
  printf 'CS.defaultTmdbKey = "%s";\n' "$TMDB_KEY" > "$STAGE/app/js/config.js"
elif [ ! -f "$STAGE/app/js/config.js" ]; then
  printf '// No built-in TMDB key.\n' > "$STAGE/app/js/config.js"
fi
# The same for online subtitles (optional): OPENSUBTITLES_KEY=...
if [ -n "$OPENSUBTITLES_KEY" ]; then
  printf 'CS.defaultOpenSubtitlesKey = "%s";\n' "$OPENSUBTITLES_KEY" >> "$STAGE/app/js/config.js"
fi
ares-package "$STAGE/app" services/com.cinestash.tv.service -o "$OUT"
rm -rf "$STAGE"
ls -la "$OUT"
